import Combine
import Foundation
import TailscaleKit
import CryptoKit
import WebKit
import Network

private struct SilentLogger: LogSink {
    var logFileHandle: Int32? { -1 }
    func log(_ message: String) {}
}

private struct TailnetStatus: Decodable {
    let BackendState: String
    let AuthURL: String?
    let TailscaleIPs: [String]?

    var loginURL: URL? {
        guard let AuthURL, let url = URL(string: AuthURL), url.scheme == "https",
              url.host == "login.tailscale.com", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return nil }
        return url
    }
}

@MainActor
final class EmbeddedNetwork: ObservableObject {
    var networkCost = RemoteNetworkCost.unknown
    var dataSaverMode = "auto"
    var dataSaverEnabled: Bool { dataSaverMode == "always" || (dataSaverMode != "never" && networkCost.restricted) }
    @Published private(set) var enabled = false
    @Published private(set) var connected = false
    @Published private(set) var message = "未启动"
    @Published private(set) var loginURL: URL?
    @Published private(set) var address: String?
    private var node: TailscaleNode?
    private var revision = 0
    private var apiBase: URL?
    private var starting: Task<Void, Never>?
    private var startupWaiters: [UUID: AsyncThrowingStream<URL, Error>.Continuation] = [:]
    private var closing: Task<Void, Never>?
    private var readyWaiters = 0
    private var statusEpoch = 0
    private var idleStatusSync: Task<Void, Never>?
    private let controlURL: String
    private var enrollmentKey: String?
    private(set) var stateName: String?
    let webDataStore = RemoteWebDataStore()

    static var legacyEnrollmentState: String? {
        guard let saved = UserDefaults.standard.string(forKey: "enrollmentState"),
              saved.range(of: "\\AWeQRemoteNetwork-Enrolled-[a-f0-9]{64}\\z", options: .regularExpression) != nil else { return nil }
        return saved
    }

    init(controlURL: String? = nil) {
        self.controlURL = controlURL ?? Self.integrationControl ?? kDefaultControlURL
    }

    func useEnrollmentState(_ state: String?) {
        guard controlURL == kDefaultControlURL, stateName != state else { return }
        beginStop()
        stateName = state
    }

    func hasRunningNode(for state: String?) -> Bool {
        connected && apiBase != nil && stateName == state
    }

    func hasNodeOrStartup(for state: String?) -> Bool {
        stateName == state && (node != nil || starting != nil)
    }

    /// 刷新已存在内嵌节点的当前状态，不启动新节点；若节点已在运行且本机环回入口存活，直接返回其 API 基址。
    func refreshRunningAPI(for state: String?) async -> URL? {
        guard stateName == state else { return nil }
        idleStatusSync?.cancel()
        idleStatusSync = nil
        let generation = revision
        let epoch = statusEpoch
        guard let activeNode = node, let currentBase = apiBase else { return nil }
        if let data = try? await activeNode.statusJSON(),
           let status = try? JSONDecoder().decode(TailnetStatus.self, from: data) {
            guard generation == revision, node === activeNode else { return nil }
            if epoch == statusEpoch {
                apply(status: status, activelyConnecting: readyWaiters > 0 || starting != nil)
            }
        } else if generation == revision, node === activeNode, epoch == statusEpoch,
                  readyWaiters == 0, starting == nil, !connected, message == "正在连接" {
            statusEpoch += 1
            message = "内嵌网络未就绪"
        }
        guard generation == revision, hasRunningNode(for: state) else { return nil }
        guard await ensureEmbeddedAPI(for: generation) else { return nil }
        guard generation == revision, node === activeNode, hasRunningNode(for: state), apiBase == currentBase else { return nil }
        return currentBase
    }

    func removeEnrollmentState(_ state: String) {
        guard state != stateName,
              state.range(of: "\\AWeQRemoteNetwork-Enrolled-[a-f0-9]{64}\\z", options: .regularExpression) != nil else { return }
        let pendingClose = closing
        Task.detached(priority: .utility) {
            await pendingClose?.value
            guard let directory = try? FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: false)
                .appendingPathComponent(state, isDirectory: true) else { return }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    static var integrationControl: String? {
        #if DEBUG && targetEnvironment(simulator)
        guard ProcessInfo.processInfo.arguments.contains("--remote-ts-integration-test"),
              let value = ProcessInfo.processInfo.environment["WEQ_REMOTE_TEST_CONTROL"],
              let url = URL(string: value), url.scheme == "http", url.host == "127.0.0.1",
              url.port != nil, url.path.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        return value
        #else
        return nil
        #endif
    }

    func start() async {
        _ = try? await readyAPI()
    }

    static func enrollmentStateName(_ key: String) -> String {
        "WeQRemoteNetwork-Enrolled-" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // 新 Key 按身份存储，只有成功入网后才将它用于下次连接。
    func enroll(authKey: String, expiresAt: Double) async throws {
        guard Self.integrationControl == nil, PairingInvitation.validAuthKey(authKey),
              expiresAt > Date().timeIntervalSince1970 * 1000 - 600_000 else { throw RemoteError.enrollment }
        await stop()
        try Task.checkCancellation()
        let previousStateName = stateName
        stateName = Self.enrollmentStateName(authKey)
        enrollmentKey = authKey
        let generation = revision
        do {
            let timeLeft = expiresAt / 1000 - Date().timeIntervalSince1970
            let timeout = max(15, min(45, timeLeft))
            _ = try await readyAPI(timeout: timeout)
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
        } catch {
            if generation == revision {
                beginStop()
                stateName = previousStateName
            }
            if error is CancellationError { throw error }
            throw RemoteError.enrollment
        }
    }

    // 调用方可取消等待。实际启动由节点管理，供后续连接继续使用。
    private func openAPI() async throws -> URL {
        try Task.checkCancellation()
        if let apiBase { return apiBase }
        let id = UUID()
        let (events, continuation) = AsyncThrowingStream<URL, Error>.makeStream()
        startupWaiters[id] = continuation
        defer { startupWaiters.removeValue(forKey: id) }
        if starting == nil { startNode() }
        var iterator = events.makeAsyncIterator()
        guard let base = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return base
    }

    private func startNode() {
        idleStatusSync?.cancel()
        idleStatusSync = nil
        statusEpoch += 1
        let generation = revision
        let pendingClose = closing
        let control = controlURL
        let authKey = enrollmentKey
        enrollmentKey = nil
        let directoryName = stateName ?? (control == kDefaultControlURL ? "WeQRemoteNetwork" : "WeQRemoteNetwork-Integration")
        enabled = true
        message = "正在连接"
        starting = Task {
            await pendingClose?.value
            guard generation == revision else { return }
            closing = nil
            do {
                let created = try await Task.detached(priority: .utility) {
                    var directory = try FileManager.default.url(for: .applicationSupportDirectory,
                        in: .userDomainMask, appropriateFor: nil, create: true)
                        .appendingPathComponent(directoryName, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try directory.setResourceValues(values)
                    return try TailscaleNode(config: Configuration(hostName: "weq-remote-ios", path: directory.path,
                        authKey: authKey, controlURL: control, ephemeral: false), logger: SilentLogger())
                }.value
                let handle = await created.tailscale ?? 0
                guard generation == revision else { try? await created.close(); return }
                guard let raw = WeQEmbeddedAPI(handle) else {
                    try? await created.close()
                    throw RemoteError.network
                }
                defer { free(raw) }
                guard let base = URL(string: String(cString: raw)) else {
                    WeQCloseEmbeddedAPI(handle)
                    try? await created.close()
                    throw RemoteError.network
                }
                node = created
                apiBase = base
                finishStartup(.success(base), generation: generation)
            } catch {
                finishStartup(.failure(error), generation: generation)
            }
        }
    }

    private func finishStartup(_ result: Result<URL, Error>, generation: Int) {
        guard generation == revision else { return }
        starting = nil
        if case .failure = result { message = "网络连接失败，请重试" }
        let hadWaiters = !startupWaiters.isEmpty
        for waiter in startupWaiters.values {
            switch result {
            case .success(let base): waiter.yield(base); waiter.finish()
            case .failure(let error): waiter.finish(throwing: error)
            }
        }
        startupWaiters.removeAll()
        if case .success = result, !hadWaiters, readyWaiters == 0, !connected {
            scheduleIdleStatusSync(for: generation)
        }
    }

    private func apply(status: TailnetStatus, activelyConnecting: Bool) {
        statusEpoch += 1
        let presentation = embeddedNetworkStatusPresentation(
            backendState: status.BackendState,
            activelyConnecting: activelyConnecting
        )
        connected = presentation.connected
        loginURL = status.loginURL
        address = connected ? status.TailscaleIPs?.first : nil
        message = presentation.message
    }

    private func ensureEmbeddedAPI(for generation: Int) async -> Bool {
        guard generation == revision, let activeNode = node else { return false }
        let handle = await activeNode.tailscale ?? 0
        guard generation == revision, node === activeNode, handle != 0 else { return false }
        let alive = await Task.detached(priority: .userInitiated) {
            WeQEnsureEmbeddedAPI(handle) == 1
        }.value
        guard alive, generation == revision, node === activeNode else { return false }
        return true
    }

    private func scheduleIdleStatusSync(for generation: Int) {
        idleStatusSync?.cancel()
        let epoch = statusEpoch
        idleStatusSync = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, generation == self.revision, epoch == self.statusEpoch,
                  self.readyWaiters == 0, !self.connected else { return }
            guard self.starting == nil else { return }
            guard let activeNode = self.node else {
                if self.message == "正在连接" {
                    self.statusEpoch += 1
                    self.message = "未启动"
                }
                return
            }
            if let data = try? await activeNode.statusJSON(),
               let status = try? JSONDecoder().decode(TailnetStatus.self, from: data) {
                guard !Task.isCancelled, generation == self.revision, epoch == self.statusEpoch,
                      self.node === activeNode, self.readyWaiters == 0, self.starting == nil, !self.connected else { return }
                self.apply(status: status, activelyConnecting: false)
            } else if !Task.isCancelled, generation == self.revision, epoch == self.statusEpoch,
                      self.node === activeNode, self.readyWaiters == 0, self.starting == nil, !self.connected,
                      self.message == "正在连接" {
                self.statusEpoch += 1
                self.message = "内嵌网络未就绪"
            }
        }
    }

    func readyAPI(timeout: TimeInterval = 45) async throws -> URL {
        try Task.checkCancellation()
        idleStatusSync?.cancel()
        idleStatusSync = nil
        let generation = revision
        readyWaiters += 1
        if !connected && starting == nil && (message == "未启动" || message == "内嵌网络未就绪" || message == "网络连接失败，请重试") {
            statusEpoch += 1
            message = "正在连接"
        }
        var cancelled = false
        defer {
            if generation == revision {
                readyWaiters = max(0, readyWaiters - 1)
                if cancelled && readyWaiters == 0 && !connected {
                    scheduleIdleStatusSync(for: generation)
                }
            }
        }
        do {
            return try await withRemoteTimeout(timeout) {
                let base = try await self.openAPI()
                try Task.checkCancellation()
                guard generation == self.revision else { throw CancellationError() }
                // 后台恢复后 iOS 可能回收环回监听；先确保本地接口可用再读状态与转发。
                guard await self.ensureEmbeddedAPI(for: generation) else { throw RemoteError.network }
                try Task.checkCancellation()
                guard generation == self.revision else { throw CancellationError() }
                let configuration = Self.configuration()
                configuration.timeoutIntervalForRequest = timeout
                configuration.timeoutIntervalForResource = timeout
                let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                let (data, response) = try await session.data(from: base.appendingPathComponent("status"))
                try Task.checkCancellation()
                guard generation == self.revision else { throw CancellationError() }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw RemoteError.network }
                let status = try JSONDecoder().decode(TailnetStatus.self, from: data)
                let stillConnecting = self.readyWaiters > 1 || self.starting != nil
                self.apply(status: status, activelyConnecting: stillConnecting)
                if status.BackendState == "Running" {
                    return base
                }
                throw RemoteError.enrollment
            }
        } catch {
            if Task.isCancelled || generation != revision {
                cancelled = true
                throw CancellationError()
            }
            if case RemoteError.enrollment = error { throw error }
            statusEpoch += 1
            connected = false
            message = "网络连接失败，请重试"
            throw RemoteError.network
        }
    }

    private var gateway: Int32 = 0
    private var webGeneration = 0
    private var gatewayToken: String?
    private var webRoute: URL?

    private static var codeCache: URL { URL.cachesDirectory.appendingPathComponent("WeQWebCode") }
    private static var webOrigins: URL { URL.applicationSupportDirectory.appendingPathComponent("WeQWebOrigins") }

    func hasCachedWeb(token: String) -> Bool {
        WeQHasCachedWebRelease(Self.codeCache.path, token) != 0
    }

    private func localGateway(token: String, localSecret: String) throws -> Int32 {
        var storage = Self.webOrigins
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try storage.setResourceValues(values)
        let handle = WeQOpenGateway(token, localSecret, Self.codeCache.path, storage.path)
        guard handle != 0 else { throw RemoteError.network }
        return handle
    }

    private func attachGateway(_ handle: Int32, endpoint: URL, fingerprint: String?, release: String, startup: Bool = false) async throws {
        let generation = revision
        let nodeHandle = fingerprint == nil ? await node?.tailscale ?? 0 : 0
        guard generation == revision, !Task.isCancelled,
              fingerprint != nil ? PairingInvitation.isDirectEndpoint(endpoint) :
                PairingInvitation.isTailnetEndpoint(endpoint),
              WeQAttachGateway(handle, nodeHandle, endpoint.absoluteString, fingerprint ?? "", release, startup ? 1 : 0) == 1
        else { throw RemoteError.network }
    }

    private var webRouteRevision = 0
    private var ensuringLocalServices: Task<Void, Never>?

    @discardableResult
    func ensureWebGateway() async -> Bool {
        let handle = gateway
        guard handle != 0 else { return true }
        return await Task.detached(priority: .userInitiated) {
            WeQEnsureGateway(handle) == 1
        }.value
    }

    func reloadWeb() async -> Bool {
        let handle = gateway
        guard handle != 0 else { return false }
        return await Task.detached(priority: .userInitiated) {
            WeQReloadGateway(handle) == 1
        }.value
    }

    func ensureLocalServices() async {
        if let active = ensuringLocalServices {
            await active.value
            return
        }
        let handle = gateway
        let nodeHandle = await node?.tailscale ?? 0
        guard handle != 0 || nodeHandle != 0 else { return }
        let task = Task.detached(priority: .userInitiated) {
            if nodeHandle != 0 { _ = WeQEnsureEmbeddedAPI(nodeHandle) }
            if handle != 0 { _ = WeQEnsureGateway(handle) }
        }
        ensuringLocalServices = task
        await task.value
        ensuringLocalServices = nil
    }

    func attachWeb(endpoint: URL, token: String, fingerprint: String?, release: String = "") async throws {
        let handle = gateway
        guard handle != 0, gatewayToken == token else { throw RemoteError.credential }
        guard webRoute != endpoint || webRouteRevision != revision else {
            WeQSetGatewayRelease(handle, release)
            return
        }
        try await attachGateway(handle, endpoint: endpoint, fingerprint: fingerprint, release: release)
        guard await ensureWebGateway() else { throw RemoteError.network }
        guard gateway == handle else { throw CancellationError() }
        webRoute = endpoint
        webRouteRevision = revision
    }

    func webSession(token: String, endpoint: URL? = nil, fingerprint: String? = nil, release: String = "", accountEntry: Bool = false, themeAccent: String = "", pageZoomPercent: Int = RemotePageZoom.defaultPercent) async throws -> RemoteWebSession? {
        let generation = revision
        let currentWebGeneration = webGeneration
        let localSecret = try DeviceCredential().token
        let handle = try localGateway(token: token, localSecret: localSecret)
        var adopted = false
        defer { if !adopted { WeQCloseGateway(handle) } }
        if let endpoint {
            try await attachGateway(handle, endpoint: endpoint, fingerprint: fingerprint, release: release, startup: true)
        } else if WeQGatewayHasRelease(handle) == 0 { return nil }

        guard let raw = WeQGatewayOrigin(handle) else { throw RemoteError.network }
        defer { free(raw) }
        guard let origin = URL(string: String(cString: raw)) else { throw RemoteError.network }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = webDataStore.dataStore(endpoint: origin, token: token, fingerprint: nil)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let cookieValue = "weq_remote_local=\(localSecret); HttpOnly; SameSite=Strict; Path=/"
        guard let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": cookieValue], for: origin).first else {
            throw RemoteError.credential
        }
        await configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        guard generation == revision, currentWebGeneration == webGeneration, !Task.isCancelled else { throw CancellationError() }
        closeWeb()
        gateway = handle
        gatewayToken = token
        webRoute = endpoint
        webRouteRevision = revision
        adopted = true
        let startupURL = endpoint != nil && accountEntry ? origin.appending(path: "_weq/connect") : origin
        let session = RemoteWebSession(configuration: configuration, endpoint: origin, startupURL: startupURL,
            networkCost: networkCost, businessCache: webDataStore.businessCache(token: token), imageGateway: handle,
            localCache: RemoteLocalCache(origin: origin, cookie: cookie), themeAccent: themeAccent,
            pageZoomPercent: pageZoomPercent)
        session.view.load(URLRequest(url: startupURL))
        return session
    }

    func closeWeb() {
        webGeneration += 1
        if gateway != 0 { WeQCloseGateway(gateway) }
        gateway = 0
        gatewayToken = nil
        webRoute = nil
    }

    func clearWebCache(for saved: SavedConnection) {
        let token = saved.token
        WeQClearComputerCache(Self.codeCache.path, token)
        webDataStore.clearBusinessCache(token: token)
        if let hash = try? DeviceCredential(token: token).hash,
           let text = try? String(contentsOf: Self.webOrigins.appendingPathComponent(hash + ".port"), encoding: .utf8),
           let origin = URL(string: "http://127.0.0.1:\(text)") {
            _ = webDataStore.dataStore(endpoint: origin, token: token, fingerprint: nil)
            webDataStore.clear()
        }
        for endpoint in saved.endpoints ?? [saved.endpoint] {
            let pin = endpoint.scheme == "https" ? saved.routeFingerprint ?? saved.fingerprint : nil
            _ = webDataStore.dataStore(endpoint: endpoint, token: token, fingerprint: pin)
            webDataStore.clear()
        }
    }

    static func configuration() -> URLSessionConfiguration {
        RemoteTransportConfiguration.direct()
    }

    func stop(waitForClose: Bool = true) async {
        beginStop()
        if waitForClose { await closing?.value }
    }

    func beginStop() {
        revision += 1
        statusEpoch += 1
        readyWaiters = 0
        idleStatusSync?.cancel()
        idleStatusSync = nil
        enrollmentKey = nil
        enabled = false
        connected = false
        loginURL = nil
        address = nil
        message = "未启动"
        let previous = node
        let pendingStart = starting
        node = nil
        apiBase = nil
        starting = nil
        for waiter in startupWaiters.values { waiter.finish(throwing: CancellationError()) }
        startupWaiters.removeAll()
        if previous != nil || pendingStart != nil {
            let previousClose = closing
            closing = Task {
                await previousClose?.value
                await pendingStart?.value
                if let previous {
                    if let handle = await previous.tailscale { WeQCloseEmbeddedAPI(handle) }
                    try? await previous.close()
                }
            }
        }
    }
}
