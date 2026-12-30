import Combine
import Foundation
import UIKit
import Network

struct RemoteHomeFailure {
    enum Kind {
        case pairing, connection, verification, authorization, webLoad, webStartup, webTimeout

        var title: String {
            switch self {
            case .pairing: "配对未完成"
            case .connection: "暂时连不上电脑"
            case .verification: "无法验证电脑连接"
            case .authorization: "电脑未授权这台手机"
            case .webLoad: "WeQ 页面加载失败"
            case .webStartup: "WeQ 界面启动失败"
            case .webTimeout: "WeQ 页面加载超时"
            }
        }

        var retriesWeb: Bool { self == .webLoad || self == .webStartup || self == .webTimeout }
    }

    let kind: Kind
    let detail: String
}

@MainActor
final class RemoteModel: ObservableObject {
    @Published var invitationText = ""
    @Published private(set) var busy = false
    @Published private(set) var code: String?
    @Published private(set) var computerAddress: String?
    @Published private(set) var connected = false
    @Published private(set) var paired = false
    @Published private(set) var message = "未配对"
    @Published private(set) var latency: Int?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var failure: RemoteHomeFailure?
    var error: String? { failure?.detail }
    @Published private(set) var webSession: RemoteWebSession?
    @Published private(set) var webReady = false
    @Published private(set) var webMenuReady = false
    @Published private(set) var webThemeMode: String?
    private var loadingOverlayDelay: Task<Void, Never>?
    private var pendingMenuReady = false
    private var reloadingWebRelease = false
    @Published private(set) var openingCachedWeb = false
    @Published private(set) var webLoadingStage = WebDownloadProgress.loadingMessage
    @Published private(set) var webDownload: WebDownloadProgress?
    @Published private(set) var webDevelopmentProgress: WebDevelopmentProgress?
    @Published private(set) var unversionedComputerWeb = false
    @Published private(set) var rememberedComputer = false
    @Published private(set) var savedComputers = SavedComputers()
    @Published private(set) var addingComputer = false
    var selectedComputer: SavedConnection? { savedComputers.selected }
    @Published private(set) var hasCachedWeb = false
    @Published private(set) var autoConnectOnLaunch = UserDefaults.standard.object(forKey: "autoConnectOnLaunch") as? Bool ?? true
    @Published private(set) var syncComputerThemeAccent = UserDefaults.standard.object(forKey: "syncComputerThemeAccent") as? Bool ?? true
    @Published private(set) var localThemeAccent = RemoteThemeAccent.preset(UserDefaults.standard.string(forKey: "localThemeAccent"))
    @Published private(set) var pageZoomPercent = RemotePageZoom.clamped(UserDefaults.standard.object(forKey: "pageZoomPercent") as? Int ?? RemotePageZoom.defaultPercent)
    @Published private(set) var computerThemeAccent: String?
    var themeAccent: String { syncComputerThemeAccent ? (computerThemeAccent ?? localThemeAccent) : localThemeAccent }
    private var webThemeAccent: String { syncComputerThemeAccent ? "" : localThemeAccent }
    @Published private(set) var health = ConnectionHealth()
    @Published private(set) var checkingUpdates = false
    @Published private(set) var updateMessage = "尚未检查"
    @Published private(set) var releaseURL: URL?
    @Published private(set) var updateDownloads: [UpdateMirror] = []
    @Published private(set) var includePrerelease = UserDefaults.standard.bool(forKey: "checkPrerelease")
    @Published var showingDetails = false
    @Published var showingRoutes = false
    @Published var showingZoomBar = false
    let network: EmbeddedNetwork
    private var api: RemoteAPI?
    private var credential: DeviceCredential?
    private var polling: Task<Void, Never>?
    private var submittingPairing = false
    private var pendingClaim: PairClaim?
    private var pairingSuspended = false
    var pairingInProgress: Bool { submittingPairing || pendingClaim != nil }
    private var revision = 0
    private var fingerprint: String?
    private var endpoints: [URL]?
    private var routeFingerprint: String?
    private var allowsEmbedded = false
    private var reconnectPaused = false
    private var probingSessions: [UUID: URLSession] = [:]
    private var healthMonitorID: UUID?
    private var healthDeadline: Task<Void, Never>?
    private var eventCheck: Task<Void, Never>?
    private var eventCheckID: UUID?
    private var lastEventCheck: TimeInterval?
    private var healthEpoch = 0
    private var connectionRecovery = 0
    private var foregroundRevision = 0
    private var foregroundPending = false
    private var networkCostMonitorID: UUID?
    private var credentialsReadable = true
    @Published private(set) var credentialsError: CredentialLoadError?
    enum RouteProbeState: Equatable {
        case checking, reachable(requestMs: Int, connectMs: Int?), inactive(String), failed(String)
    }
    struct RouteRefreshNotice: Equatable {
        enum Kind: Equatable { case progress, success, warning }
        let kind: Kind
        let message: String
        let offersReconnect: Bool

        init(_ message: String, kind: Kind = .success, offersReconnect: Bool = false) {
            self.kind = kind
            self.message = message
            self.offersReconnect = offersReconnect
        }
    }
    @Published private(set) var routeProbes: [URL: RouteProbeState] = [:]
    @Published private(set) var probingRoutes = false
    private var probeGeneration = 0
    @Published private(set) var switchingRoute = false
    @Published private(set) var routeSwitchError: String?
    @Published private(set) var routeRefreshNotice: RouteRefreshNotice?
    @Published private(set) var localNetworkPermissionDenied = false
    @Published private(set) var discoveringLan = false
    var activeEndpoint: URL? { api?.endpoint }
    var preferredEndpoint: URL? { selectedComputer?.validPreferredEndpoint }
    var reportedEndpoints: [URL] { selectedComputer?.reportedEndpoints ?? [] }
    var manualEndpoints: [URL] { selectedComputer?.validManualEndpoints ?? [] }
    var availableEndpoints: [URL] {
        guard let selected = selectedComputer else { return [] }
        var list = selected.availableEndpoints
        if let preferred = selected.validPreferredEndpoint, !list.contains(preferred) { list.append(preferred) }
        return list
    }

    func showPairingError(_ detail: String) {
        failure = .init(kind: .pairing, detail: detail)
    }

    func showVerificationError(_ detail: String) {
        failure = .init(kind: .verification, detail: detail)
    }

    func monitorConnectionHealth() async {
        let costID = UUID()
        networkCostMonitorID = costID
        let monitor = NWPathMonitor()
        let updates = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { [weak self] path in
            let cost = RemoteNetworkCost(available: path.status == .satisfied, constrained: path.isConstrained, metered: path.isExpensive)
            Task { @MainActor [weak self] in
                guard let self, self.networkCostMonitorID == costID else { return }
                guard self.network.networkCost != cost else { return }
                self.network.networkCost = cost
                self.webSession?.updateNetworkCost(cost)
            }
            updates.continuation.yield(path.status == .satisfied)
        }
        monitor.start(queue: DispatchQueue(label: "io.github.weqdevs.remote.connection"))
        defer {
            if networkCostMonitorID == costID { networkCostMonitorID = nil }
            monitor.cancel()
            updates.continuation.finish()
        }
        await monitorConnectionHealth(paths: updates.stream)
    }

    func monitorConnectionHealth(paths: AsyncStream<Bool>) async {
        let id = UUID()
        healthEpoch += 1
        healthMonitorID = id
        _ = ensureCredentialsLoaded()
        health.resume()
        scheduleConnectionWarning()
        if webReady { await network.ensureLocalServices() }
        if webReady { requestConnectionCheck(immediately: true) }
        defer {
            if healthMonitorID == id {
                healthMonitorID = nil
                healthDeadline?.cancel()
                healthDeadline = nil
                eventCheck?.cancel()
                eventCheck = nil
                eventCheckID = nil
                health.suspend()
            }
        }
        for await available in paths {
            guard !Task.isCancelled, healthMonitorID == id else { return }
            let changed = health.networkAvailable != available
            health.networkChanged(available: available)
            publishConnectionHealth()
            scheduleConnectionWarning()
            if changed { requestConnectionCheck(immediately: true) }
        }
    }

    private func scheduleConnectionWarning() {
        healthDeadline?.cancel()
        healthDeadline = nil
        guard let id = healthMonitorID, webReady, let deadline = health.nextDeadline else { return }
        healthDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, deadline - ProcessInfo.processInfo.systemUptime))) } catch { return }
            guard let self, self.healthMonitorID == id, self.webReady else { return }
            self.health.evaluate()
            self.publishConnectionHealth()
            self.scheduleConnectionWarning()
        }
    }

    private func requestConnectionCheck(immediately: Bool = false) {
        guard healthMonitorID != nil, eventCheck == nil, !reconnectPaused else { return }
        let id = UUID()
        eventCheckID = id
        eventCheck = Task { [weak self] in
            defer {
                if self?.eventCheckID == id {
                    self?.eventCheck = nil
                    self?.eventCheckID = nil
                }
            }
            if !immediately, let last = self?.lastEventCheck {
                let delay = max(0, last + 5 - ProcessInfo.processInfo.systemUptime)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            while let self, self.busy {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled, let self, self.healthMonitorID != nil else { return }
            self.lastEventCheck = ProcessInfo.processInfo.systemUptime
            await self.reconnect()
            while !Task.isCancelled, self.webReady, self.health.failedChecks > 0, self.healthMonitorID != nil, !self.reconnectPaused {
                do { try await Task.sleep(for: .seconds(self.health.checkInterval)) } catch { return }
                await self.reconnect()
            }
        }
    }

    private func connectionFailed() {
        guard webReady, healthMonitorID != nil else { return }
        health.failed()
        scheduleConnectionWarning()
    }

    private func publishConnectionHealth() {
        guard webReady else { return }
        webSession?.updateConnectionHealth(
            warning: health.warning,
            recovery: connectionRecovery,
            foreground: foregroundRevision,
            pinned: preferredEndpoint != nil
        )
    }

    var connectionCheckInterval: TimeInterval { health.checkInterval }

    var canReloadFailedWeb: Bool { failure?.kind.retriesWeb == true && webSession != nil }
    var isConnecting: Bool { busy || code != nil || (webSession != nil && !webReady && !canReloadFailedWeb) }

    var appVersion: String {
        Bundle.main.infoDictionary?["WeQReleaseVersion"] as? String
            ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
    }
    var versionInfo: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "未知"
        return "WeQ Remote \(appVersion) (\(build)) / \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }
    private var deviceInfo: RemoteDeviceInfo {
        var system = utsname()
        uname(&system)
        let identifier = withUnsafeBytes(of: &system.machine) { bytes in
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
        }
        return RemoteDeviceInfo(platform: "ios", model: identifier ?? UIDevice.current.model,
            osVersion: UIDevice.current.systemVersion, appVersion: appVersion,
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "未知")
    }
    var connectionRoute: String {
        guard let api else { return "未选择" }
        return RemoteRouteKind.classify(api.endpoint).rawValue
    }
    var tailscaleStatus: String {
        if api?.endpoint.scheme == "https" {
            return network.enabled ? "\(network.message)（未用于当前入口）" : "未使用（系统网络）"
        }
        return network.message
    }
    var connectionDetails: String {
        let checked = health.checkedAt?.formatted(date: .omitted, time: .standard) ?? "尚未验证"
        let latency = health.latency.map { "\($0) ms" } ?? "—"
        let mode: String
        if let preferred = preferredEndpoint {
            let missing = selectedComputer?.availableEndpoints.contains(preferred) == false ? "（电脑当前未上报）" : ""
            mode = "已固定：\(preferred.absoluteString)\(missing)"
        } else {
            mode = "自动（并发探测）"
        }
        let webReleaseNote = unversionedComputerWeb ? "\n页面版本：开发版或旧版（无离线包，首次加载较多）" : ""
        return "连接：\(api == nil ? "未连接" : health.status)\n电脑：\(api?.endpoint.absoluteString ?? selectedComputer?.label ?? "未选择")\n连接方式：\(connectionRoute)\n选路模式：\(mode)\nTailscale：\(tailscaleStatus)\n最近成功：\(checked)\n请求耗时：\(latency)\(webReleaseNote)\n\(versionInfo)"
    }

    func retryLoadCredentials() {
        _ = ensureCredentialsLoaded(allowResetOnCorruption: false)
    }

    func resetCorruptedCredentials() {
        guard credentialsError == .corrupted else { return }
        disconnect()
        SavedComputers.delete()
        savedComputers = SavedComputers()
        credentialsReadable = true
        credentialsError = nil
        rememberedComputer = false
        failure = nil
        updateCachedWebAvailability()
    }

    func clearRouteRefreshNotice() {
        routeRefreshNotice = nil
    }

    private func probeSingleRoute(_ url: URL, token: String, pin: String?, enrollment: String?) async -> (state: RouteProbeState, routes: RemoteConnectionRoutes?) {
        let embeddedBase: URL?
        if url.scheme == "http" {
            guard PairingInvitation.isTailnetEndpoint(url) else {
                return (.failed(routeProbeErrorMessage(RemoteError.invitation)), nil)
            }
            guard let base = await network.refreshRunningAPI(for: enrollment) else {
                switch embeddedRouteProbeFallback(
                    message: network.message,
                    hasNodeOrStartupForState: network.hasNodeOrStartup(for: enrollment)
                ) {
                case .failed(let reason): return (.failed(reason), nil)
                case .inactive(let reason): return (.inactive(reason), nil)
                }
            }
            embeddedBase = base
        } else {
            embeddedBase = nil
        }
        do {
            // 首拍含冷建连与握手（8s 上限），次拍复用同一连接测热请求 RTT（4s 上限）。
            // 对内嵌地址直接复用已就绪的环回基址，不经 readyAPI，确保探测绝不启动新节点。
            let probeAPI: RemoteAPI
            if let embeddedBase {
                let configuration = EmbeddedNetwork.configuration()
                configuration.timeoutIntervalForResource = 12
                let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
                probeAPI = RemoteAPI(endpoint: url, session: session, deviceInfo: deviceInfo, embeddedAPI: embeddedBase)
            } else {
                probeAPI = try await connectionAPI(endpoint: url, fingerprint: pin, timeout: 12)
            }
            defer { probeAPI.session.invalidateAndCancel() }
            let connectStart = ContinuousClock.now
            let value: ComputerStatus = try await probeAPI.request("v1/status", token: token, timeout: 8)
            try value.validate()
            var latestRoutes = value.connectionRoutes
            let connectMs = elapsedMillis(ContinuousClock.now - connectStart)
            let warmStart = ContinuousClock.now
            if let warm: ComputerStatus = try? await probeAPI.request("v1/status", token: token, timeout: 4),
               (try? warm.validate()) != nil {
                if let warmRoutes = warm.connectionRoutes { latestRoutes = warmRoutes }
                return (.reachable(requestMs: elapsedMillis(ContinuousClock.now - warmStart), connectMs: connectMs), latestRoutes)
            }
            return (.reachable(requestMs: connectMs, connectMs: nil), latestRoutes)
        } catch {
            return (.failed(routeProbeErrorMessage(error)), nil)
        }
    }

    func probeRoute(_ url: URL) async {
        guard let saved = selectedComputer, availableEndpoints.contains(url) else { return }
        let savedID = saved.id
        let currentGen = probeGeneration
        routeProbes[url] = .checking
        let result = await probeSingleRoute(url, token: saved.token, pin: saved.routeFingerprint ?? saved.fingerprint, enrollment: saved.enrollmentState)
        guard probeGeneration == currentGen, selectedComputer?.id == savedID else { return }
        if let catalog = result.routes, refreshConnectionRoutes(catalog, active: url, token: saved.token) {
            routeRefreshNotice = RouteRefreshNotice("已从电脑同步最新地址列表", offersReconnect: preferredEndpoint == nil && !connected)
        }
        if availableEndpoints.contains(url) {
            routeProbes[url] = result.state
        }
    }

    func probeAllRoutes() async {
        guard let saved = selectedComputer, !probingRoutes, !switchingRoute, !pairingInProgress else { return }
        let list = availableEndpoints
        guard !list.isEmpty else { return }
        probeGeneration += 1
        let currentGen = probeGeneration
        probingRoutes = true
        localNetworkPermissionDenied = false
        routeRefreshNotice = nil
        routeSwitchError = nil
        routeProbes = Dictionary(uniqueKeysWithValues: list.map { ($0, .checking) })
        let token = saved.token
        let pin = saved.routeFingerprint ?? saved.fingerprint
        let enrollment = saved.enrollmentState
        let manualSet = Set(saved.validManualEndpoints)
        let allowsEmbed = saved.canUseEmbedded

        let discoveryTask: Task<LanDiscoveryResult, Never>? = (!testMode && pin != nil)
            ? Task { await LanDiscoveryBrowser.discover(fingerprint: pin!, timeout: LanDiscovery.defaultTimeout) }
            : nil
        defer {
            discoveryTask?.cancel()
            if probeGeneration == currentGen && selectedComputer?.id == saved.id {
                probingRoutes = false
            }
        }

        let initialResults = await withTaskGroup(of: (URL, RouteProbeState, RemoteConnectionRoutes?).self, returning: [(URL, RouteProbeState, RemoteConnectionRoutes?)].self) { group in
            for url in list {
                group.addTask { @MainActor in
                    let outcome = await self.probeSingleRoute(url, token: token, pin: pin, enrollment: enrollment)
                    return (url, outcome.state, outcome.routes)
                }
            }
            var collected: [(URL, RouteProbeState, RemoteConnectionRoutes?)] = []
            for await item in group {
                collected.append(item)
                if probeGeneration == currentGen && selectedComputer?.id == saved.id && availableEndpoints.contains(item.0) {
                    routeProbes[item.0] = item.1
                }
            }
            return collected
        }

        guard probeGeneration == currentGen, selectedComputer?.id == saved.id else { return }

        var mergedStates: [URL: RouteProbeState] = [:]
        var bestCatalog: RemoteConnectionRoutes?
        var bestSource: URL?
        for (url, state, routes) in initialResults {
            mergedStates[url] = state
            if case .reachable = state, bestCatalog == nil, let routes {
                bestCatalog = routes
                bestSource = url
            }
        }

        let discovery = await discoveryTask?.value ?? .empty
        guard probeGeneration == currentGen, selectedComputer?.id == saved.id else { return }
        localNetworkPermissionDenied = discovery.permissionDenied

        let discoveredNew = LanDiscovery.filterNewCandidates(discovery.urls, excluding: list)
        let discoveredNewSet = Set(discoveredNew)
        var extraCandidates = discoveredNew
        if let bestCatalog, let bestSource,
           let preview = bestCatalog.updatedEndpoints(
            active: bestSource,
            knownPin: pin,
            allowsEmbedded: allowsEmbed,
            preserveActiveInReported: !manualSet.contains(bestSource)
           ) {
            for candidate in preview where !list.contains(candidate) && !extraCandidates.contains(candidate) {
                extraCandidates.append(candidate)
            }
        }

        var discoveredVerified = false
        if !extraCandidates.isEmpty {
            routeRefreshNotice = RouteRefreshNotice(
                discoveredNew.isEmpty ? "已获取电脑新地址，正在验证…" : "发现局域网新地址，正在验证…",
                kind: .progress
            )
            let extraResults = await withTaskGroup(of: (URL, RouteProbeState, RemoteConnectionRoutes?).self, returning: [(URL, RouteProbeState, RemoteConnectionRoutes?)].self) { group in
                for url in extraCandidates {
                    group.addTask { @MainActor in
                        let outcome = await self.probeSingleRoute(url, token: token, pin: pin, enrollment: enrollment)
                        return (url, outcome.state, outcome.routes)
                    }
                }
                var collected: [(URL, RouteProbeState, RemoteConnectionRoutes?)] = []
                for await item in group {
                    collected.append(item)
                    if probeGeneration == currentGen && selectedComputer?.id == saved.id && availableEndpoints.contains(item.0) {
                        routeProbes[item.0] = item.1
                    }
                }
                return collected
            }
            for (url, state, routes) in extraResults {
                mergedStates[url] = state
                if case .reachable = state {
                    if discoveredNewSet.contains(url) { discoveredVerified = true }
                    if let routes, bestCatalog == nil || discoveredNewSet.contains(url) {
                        bestCatalog = routes
                        bestSource = url
                    }
                }
            }
        }

        if probeGeneration == currentGen && selectedComputer?.id == saved.id {
            var catalogChanged = false
            if let bestCatalog, let bestSource {
                catalogChanged = refreshConnectionRoutes(bestCatalog, active: bestSource, token: token)
            }
            let currentSet = Set(availableEndpoints)
            var merged = routeProbes.filter { currentSet.contains($0.key) }
            for (url, state) in mergedStates where currentSet.contains(url) {
                merged[url] = state
            }
            routeProbes = merged
            let anyReachable = merged.values.contains {
                if case .reachable = $0 { return true }
                return false
            }
            let offersAutoReconnect = preferredEndpoint == nil && (!connected || discoveredVerified)
            if discoveredVerified && catalogChanged {
                routeRefreshNotice = RouteRefreshNotice("已在局域网发现电脑新地址并同步列表", offersReconnect: offersAutoReconnect)
            } else if discoveredVerified {
                routeRefreshNotice = RouteRefreshNotice("已在局域网发现并验证电脑地址", offersReconnect: offersAutoReconnect)
            } else if catalogChanged {
                routeRefreshNotice = RouteRefreshNotice("已从电脑同步最新地址列表", offersReconnect: preferredEndpoint == nil && !connected && anyReachable)
            } else if !anyReachable {
                if localNetworkPermissionDenied {
                    routeRefreshNotice = nil
                } else {
                    routeRefreshNotice = RouteRefreshNotice("未探测到可用地址，请确认电脑上的 WeQ 在线且与手机在同一局域网，或手动添加地址。", kind: .warning)
                }
            } else if preferredEndpoint == nil && !connected {
                routeRefreshNotice = RouteRefreshNotice("已探测到可用地址", offersReconnect: true)
            } else {
                routeRefreshNotice = nil
            }
        }
    }

    private func discoverAndSelectConnection(
        for saved: SavedConnection,
        excluding tried: [URL],
        timeout: TimeInterval? = nil
    ) async throws -> RemoteSelection? {
        guard !testMode, saved.validPreferredEndpoint == nil,
              let pin = saved.routeFingerprint ?? saved.fingerprint else {
            return nil
        }
        let showDiscoveryStage = !webReady
        if showDiscoveryStage {
            discoveringLan = true
            message = "正在局域网查找电脑…"
            computerAddress = nil
        }
        defer {
            if showDiscoveryStage {
                discoveringLan = false
            }
        }
        let discovery = await LanDiscoveryBrowser.discover(fingerprint: pin, timeout: LanDiscovery.defaultTimeout)
        localNetworkPermissionDenied = discovery.permissionDenied
        let fresh = LanDiscovery.filterNewCandidates(discovery.urls, excluding: tried)
        guard !fresh.isEmpty else { return nil }
        do {
            return try await selectConnection(fresh, pin: pin, probe: .status, token: saved.token, timeout: timeout)
        } catch {
            // 伪造或过期的局域网广播产生可重试错误（含证书不匹配）时退回原错误，仅透传 401/不兼容/取消。
            if remoteRouteCanRetry(error) { return nil }
            throw error
        }
    }

    func addManualEndpoint(_ raw: String) -> String? {
        guard !pairingInProgress, !switchingRoute, !probingRoutes, let saved = selectedComputer else {
            return "当前状态暂时无法添加地址。"
        }
        let url: URL
        switch PairingInvitation.normalizeManualEndpoint(raw, hasFingerprint: saved.hasFingerprint, allowsEmbedded: saved.canUseEmbedded) {
        case .success(let normalized):
            url = normalized
        case .failure(let error):
            return error.localizedDescription
        }
        if saved.availableEndpoints.contains(url) {
            return "该地址已在列表中。"
        }
        if saved.validManualEndpoints.count >= SavedConnection.maxManualEndpoints {
            return "最多添加 \(SavedConnection.maxManualEndpoints) 个手动地址。"
        }
        guard let updated = saved.addingManualEndpoint(url) else {
            return "地址无法添加到当前电脑。"
        }
        do {
            try saveComputer(updated)
            routeSwitchError = nil
            routeRefreshNotice = nil
            endpoints = updated.availableEndpoints
            if routeFingerprint == nil {
                routeFingerprint = updated.routeFingerprint ?? updated.fingerprint
            }
        } catch {
            return "无法保存手动地址。"
        }
        Task { await probeRoute(url) }
        return nil
    }

    func removeManualEndpoint(_ url: URL) async {
        guard !pairingInProgress, !switchingRoute, !probingRoutes, let saved = selectedComputer else { return }
        guard saved.validManualEndpoints.contains(url) else { return }
        let wasPreferred = saved.preferredEndpoint == url
        let wasActiveInAuto = !wasPreferred && saved.validPreferredEndpoint == nil && activeEndpoint == url && webSession != nil
        let updated = saved.removingManualEndpoint(url)
        do {
            try saveComputer(updated)
            routeSwitchError = nil
            routeRefreshNotice = nil
            endpoints = updated.availableEndpoints
            routeProbes.removeValue(forKey: url)
        } catch {
            routeSwitchError = "无法移除手动地址。"
            return
        }
        if wasPreferred || wasActiveInAuto {
            await selectRoutePreference(nil, resetPreviousOnFailure: true)
        }
    }

    func selectRoutePreference(_ target: URL?, resetPreviousOnFailure: Bool = false) async {
        guard !pairingInProgress, !switchingRoute, var saved = selectedComputer else { return }
        if let target, !((PairingInvitation.isDirectEndpoint(target) && saved.hasFingerprint) || (PairingInvitation.isTailnetEndpoint(target) && saved.canUseEmbedded)) {
            routeSwitchError = "目标地址无效或当前配对不允许该连接方式。"
            return
        }
        let hadPinned = saved.validPreferredEndpoint != nil
        saved.preferredEndpoint = target
        do {
            try saveComputer(saved)
            routeSwitchError = nil
            routeRefreshNotice = nil
            publishConnectionHealth()
        } catch {
            routeSwitchError = "无法保存连接方式偏好。"
            return
        }
        guard webSession != nil else {
            showingDetails = false
            showingRoutes = false
            await connectFromHome()
            return
        }
        let targets = saved.connectionTargets
        let pin = saved.routeFingerprint ?? saved.fingerprint
        let generation = revision
        switchingRoute = true
        defer { switchingRoute = false }
        do {
            let selection: RemoteSelection
            do {
                selection = try await selectConnection(targets, pin: pin, probe: .status, token: saved.token, timeout: 12)
            } catch {
                if target == nil, remoteRouteCanRetry(error),
                   let discovered = try await discoverAndSelectConnection(for: saved, excluding: targets, timeout: 12) {
                    selection = discovered
                } else {
                    throw error
                }
            }
            var adopted = false
            defer { if !adopted { selection.api.session.invalidateAndCancel() } }
            guard generation == revision, selectedComputer?.id == saved.id else { return }
            let activePin = selection.api.endpoint.scheme == "https" ? pin : nil
            if !testMode {
                try await network.attachWeb(endpoint: selection.api.endpoint, token: saved.token, fingerprint: activePin, release: selection.status?.webRelease ?? "")
            }
            guard generation == revision, selectedComputer?.id == saved.id else { return }
            api?.session.invalidateAndCancel()
            api = selection.api
            adopted = true
            credential = try? DeviceCredential(token: saved.token)
            allowsEmbedded = saved.canUseEmbedded
            routeFingerprint = pin
            endpoints = saved.availableEndpoints
            fingerprint = activePin
            computerAddress = selection.api.endpoint.host
            paired = true
            connected = true
            reconnectPaused = false
            routeSwitchError = nil
            routeRefreshNotice = nil
            failure = nil
            latency = selection.latencyMillis
            checkedAt = Date()
            unversionedComputerWeb = selection.status?.webRelease == nil
            acceptThemeAccent(selection.status)
            refreshConnectionRoutes(selection.status?.connectionRoutes, active: selection.api.endpoint, token: saved.token)
            health.succeeded(at: Date(), latency: selection.latencyMillis)
            publishConnectionHealth()
            scheduleConnectionWarning()
        } catch {
            guard generation == revision, selectedComputer?.id == saved.id else { return }
            if target != nil || hadPinned || resetPreviousOnFailure {
                api?.session.invalidateAndCancel()
                api = nil
            }
            connected = false
            if let target {
                let missing = selectedComputer?.availableEndpoints.contains(target) == false
                routeSwitchError = missing
                    ? "已固定的地址 \(target.absoluteString) 已不在电脑当前地址列表中，可切回自动选路或选择其他地址。"
                    : "已固定连接 \(target.absoluteString)，但当前无法访问。可切回自动选路或选择其他地址。"
            } else {
                routeSwitchError = error.localizedDescription
            }
            health.checkFailed()
            publishConnectionHealth()
            scheduleConnectionWarning()
        }
    }

    func checkUpdates() async {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        releaseURL = nil
        updateDownloads = []
        defer { checkingUpdates = false }
        do {
            guard let current = ReleaseVersion(appVersion) else { throw RemoteError.response }
            guard let url = Bundle.main.url(forResource: "update-mirrors", withExtension: "json") else { throw RemoteError.response }
            let prefixes = try JSONDecoder().decode([String].self, from: Data(contentsOf: url))
            updateMessage = "正在读取发布版本…"
            let release = try await UpdateMirrors.release(includePrerelease: includePrerelease)
            let sampled = !network.dataSaverEnabled
            updateMessage = sampled ? "测速中（\(prefixes.count) 个源）" : "正在检查下载源（\(prefixes.count) 个）"
            let ranked = try await UpdateMirrors.resolve(prefixes: prefixes, release: release, sample: sampled)
            guard let best = ranked.first else { throw RemoteError.response }
            let version = best.manifest.version
            releaseURL = URL(string: "https://github.com/DevvveQ/WeQ-Remote/releases/tag/v\(version.text)")
            if version > current { updateDownloads = ranked }
            let result = version > current ? "发现新版本 v\(version.text)\n当前 v\(appVersion) → v\(version.text)" : version == current ? "已是最新版本\n当前 v\(appVersion)" : "当前 v\(appVersion)，最新发布为 v\(version.text)"
            updateMessage = "\(result)\n已自动选择加速站 \(best.label)\(sampled ? "（已测速）" : "（省流量，未下载测速）")"
            if version > current { updateMessage += "\n下载为未签名 IPA，需签名后安装。" }
        } catch { updateMessage = "检查更新失败，无法读取发布版本或连接加速站，请检查网络后重试。" }
    }

    func setPrerelease(_ enabled: Bool) {
        guard !checkingUpdates else { return }
        UserDefaults.standard.set(enabled, forKey: "checkPrerelease")
        includePrerelease = enabled
        updateMessage = "尚未检查"
        updateDownloads = []
        releaseURL = nil
    }

    func resumeReconnect() { reconnectPaused = false }

    func setAutoConnectOnLaunch(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "autoConnectOnLaunch")
        autoConnectOnLaunch = enabled
    }

    func setSyncComputerThemeAccent(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "syncComputerThemeAccent")
        syncComputerThemeAccent = enabled
        webSession?.updateThemeAccent(webThemeAccent)
    }

    func setLocalThemeAccent(_ value: String) {
        guard !syncComputerThemeAccent || computerThemeAccent == nil else { return }
        localThemeAccent = RemoteThemeAccent.preset(value)
        UserDefaults.standard.set(localThemeAccent, forKey: "localThemeAccent")
        webSession?.updateThemeAccent(webThemeAccent)
    }

    func setPageZoomPercent(_ value: Int, persist: Bool = true) {
        let clamped = RemotePageZoom.clamped(value)
        if pageZoomPercent != clamped {
            pageZoomPercent = clamped
        }
        if persist {
            UserDefaults.standard.set(clamped, forKey: "pageZoomPercent")
        }
        webSession?.updatePageZoomPercent(clamped)
    }

    private func acceptThemeAccent(_ status: ComputerStatus?) {
        if computerThemeAccent != status?.themeAccent { computerThemeAccent = status?.themeAccent }
    }

    private func updateCachedWebAvailability() {
        hasCachedWeb = selectedComputer.map { network.hasCachedWeb(token: $0.token) } == true
    }

    private func persistComputers(_ updated: SavedComputers) throws {
        guard ensureCredentialsLoaded() else { throw RemoteError.credential }
        try updated.persist()
        savedComputers = updated
        rememberedComputer = updated.selected != nil
        updateCachedWebAvailability()
    }

    private func ensureCredentialsLoaded(allowResetOnCorruption: Bool = false) -> Bool {
        if credentialsReadable { return true }
        switch SavedComputers.loadStatus(legacyEnrollmentState: EmbeddedNetwork.legacyEnrollmentState) {
        case .success(let catalog):
            savedComputers = catalog
            credentialsReadable = true
            credentialsError = nil
            rememberedComputer = selectedComputer != nil
            network.useEnrollmentState(selectedComputer?.enrollmentState)
            updateCachedWebAvailability()
            return true
        case .failure(let error):
            credentialsError = error
            if allowResetOnCorruption && error == .corrupted {
                savedComputers = SavedComputers()
                credentialsReadable = true
                credentialsError = nil
                rememberedComputer = false
                updateCachedWebAvailability()
                return true
            }
            return false
        }
    }

    private func saveComputer(_ computer: SavedConnection, select: Bool = false) throws {
        var updated = savedComputers
        updated.save(computer, select: select)
        try persistComputers(updated)
    }

    func beginAddingComputer() {
        guard !pairingInProgress else { return }
        disconnect()
        addingComputer = true
    }

    func cancelAddingComputer() {
        disconnect()
        addingComputer = false
        network.beginStop()
        network.useEnrollmentState(selectedComputer?.enrollmentState)
    }

    private func selectComputer(_ id: String) throws {
        guard savedComputers.computers.contains(where: { $0.id == id }) else { throw RemoteError.credential }
        var updated = savedComputers
        updated.select(id)
        try persistComputers(updated)
        disconnect()
        addingComputer = false
        network.useEnrollmentState(selectedComputer?.enrollmentState)
    }

    func switchComputer(_ id: String) async {
        guard id != savedComputers.selectedID, !pairingInProgress else { return }
        do { try selectComputer(id) }
        catch { showConnectionFailure(error); return }
        resumeReconnect()
        await reconnect(manually: true)
    }

    func renameComputer(_ id: String, to text: String) throws {
        guard var computer = savedComputers.computers.first(where: { $0.id == id }) else { return }
        let name = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        computer.name = name.isEmpty ? nil : name
        try saveComputer(computer)
    }

    func connectFromHome() async {
        disconnect()
        resumeReconnect()
        await reconnect(manually: true)
    }

    func openCachedWeb() async {
        guard !isConnecting, hasCachedWeb else { return }
        disconnect()
        let generation = revision
        busy = true
        defer { if generation == revision { busy = false } }
        do {
            guard let saved = selectedComputer, let session = try await network.webSession(token: saved.token, themeAccent: webThemeAccent, pageZoomPercent: pageZoomPercent) else {
                throw RemoteError.response
            }
            guard generation == revision, !Task.isCancelled else {
                session.close()
                if generation == revision { network.closeWeb() }
                return
            }
            adoptWebSession(session, cached: true)
        } catch {
            guard generation == revision, !Task.isCancelled else { return }
            updateCachedWebAvailability()
            failure = .init(kind: .webLoad, detail: "无法打开本机缓存界面。")
        }
    }

    func suspend() {
        healthEpoch += 1
        if webReady && !reconnectPaused { foregroundPending = true }
        healthDeadline?.cancel()
        healthDeadline = nil
        health.suspend()
        pairingSuspended = true
        if pendingClaim != nil {
            polling?.cancel()
            polling = nil
        }
        // 已配对的网页与节点留在内存；前台恢复只验证，不重建页面。
        guard webSession == nil, !pairingInProgress else { return }
        let wasPaused = reconnectPaused
        let previousFailure = failure
        disconnect()
        if let previousFailure, previousFailure.kind.retriesWeb || previousFailure.kind == .authorization {
            failure = previousFailure
        }
        if !wasPaused { resumeReconnect() }
    }

    func resumePairing() {
        pairingSuspended = false
        startApprovalPolling()
    }

    func preparePairing() {
        guard !reconnectPaused else { return }
        reconnectPaused = true
        if polling == nil, webSession == nil {
            revision += 1
            api?.session.invalidateAndCancel()
            api = nil
            credential = nil
            busy = false
        }
    }

    func reconnect(manually: Bool = false) async {
        guard !reconnectPaused, !addingComputer, !busy, polling == nil else { return }
        guard manually || failure?.kind.retriesWeb != true else { return }
        if !webReady { failure = nil; checkedAt = nil }
        if api != nil { await refresh(); return }
        let generation = revision
        busy = true
        defer { if generation == revision { busy = false } }
        do {
            guard ensureCredentialsLoaded() else { throw RemoteError.credential }
            guard let saved = selectedComputer else {
                rememberedComputer = false
                return
            }
            rememberedComputer = true
            network.useEnrollmentState(saved.enrollmentState)
            message = "正在连接电脑"
            let targets = saved.connectionTargets
            let selection: RemoteSelection
            do {
                selection = try await selectConnection(targets, pin: saved.routeFingerprint ?? saved.fingerprint, probe: restoreProbe(for: targets), token: saved.token)
            } catch {
                if saved.validPreferredEndpoint == nil, remoteRouteCanRetry(error),
                   let discovered = try await discoverAndSelectConnection(for: saved, excluding: targets) {
                    selection = discovered
                } else {
                    throw error
                }
            }
            guard generation == revision else { selection.api.session.invalidateAndCancel(); return }
            endpoints = saved.availableEndpoints; routeFingerprint = saved.routeFingerprint ?? saved.fingerprint
            allowsEmbedded = saved.canUseEmbedded
            fingerprint = selection.api.endpoint.scheme == "https" ? saved.routeFingerprint ?? saved.fingerprint : nil
            api = selection.api
            credential = try DeviceCredential(token: saved.token)
            computerAddress = selection.api.endpoint.host
            paired = true
            await refresh(verified: selection)
            if generation == revision, !connected { api?.session.invalidateAndCancel(); api = nil }
        } catch {
            if generation == revision, !Task.isCancelled {
                if case RemoteError.unauthorized = error { fail(error) }
                else {
                    api?.session.invalidateAndCancel(); api = nil
                    connectionFailed()
                    if failure?.kind.retriesWeb != true { showConnectionFailure(error) }
                }
            }
        }
    }

    private func connectionAPI(endpoint: URL, fingerprint: String?, timeout: TimeInterval?) async throws -> RemoteAPI {
        let configuration = EmbeddedNetwork.configuration()
        if let timeout { configuration.timeoutIntervalForResource = timeout }
        if endpoint.scheme == "https" {
            guard let fingerprint else { throw RemoteError.credential }
            let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(endpoint: endpoint, fingerprint: fingerprint), delegateQueue: nil)
            return RemoteAPI(endpoint: endpoint, session: session, deviceInfo: deviceInfo)
        }
        guard PairingInvitation.isTailnetEndpoint(endpoint) else { throw RemoteError.invitation }
        let base = try await network.readyAPI(timeout: timeout ?? 45)
        let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        return RemoteAPI(endpoint: endpoint, session: session, deviceInfo: deviceInfo, embeddedAPI: base)
    }

    private func selectConnection(_ endpoints: [URL], pin: String?, probe: RemoteProbe, token: String? = nil, timeout: TimeInterval? = nil) async throws -> RemoteSelection {
        let generation = revision
        let (_, selected) = try await selectRemoteRoute(endpoints, discard: { $0.api.session.invalidateAndCancel() }) { endpoint in
            try Task.checkCancellation()
            guard generation == self.revision else { throw CancellationError() }
            let api = try await self.connectionAPI(endpoint: endpoint, fingerprint: pin, timeout: timeout)
            let session = api.session
            let probeID = UUID()
            self.probingSessions[probeID] = session
            defer { self.probingSessions.removeValue(forKey: probeID) }
            do {
                try Task.checkCancellation()
                guard generation == self.revision else { throw CancellationError() }
                var status: ComputerStatus?
                var latencyMillis: Int?
                switch probe {
                case .status where token != nil:
                    // 已配对设备的一读既用于选路也用于本次连接，不再重复请求。
                    let start = ContinuousClock.now
                    let value: ComputerStatus = try await api.request("v1/status", token: token, timeout: timeout ?? 12)
                    try value.validate()
                    latencyMillis = elapsedMillis(ContinuousClock.now - start)
                    status = value
                case .hello, .status:
                    // 未批准的设备不能读状态，只用 hello 确认路径可达。
                    let hello: RemoteHello = try await api.request("v1/hello", timeout: 3)
                    try hello.validate()
                case .none:
                    break
                }
                try Task.checkCancellation()
                guard generation == self.revision else { throw CancellationError() }
                return RemoteSelection(api: api, status: status, latencyMillis: latencyMillis)
            } catch { session.invalidateAndCancel(); throw error }
        }
        return selected
    }

    func adoptWebSession(_ session: RemoteWebSession, cached: Bool = false) {
        session.updateThemeAccent(webThemeAccent)
        session.updatePageZoomPercent(pageZoomPercent)
        session.onNetworkPreference = { [weak self] mode in self?.network.dataSaverMode = mode }
        loadingOverlayDelay?.cancel()
        loadingOverlayDelay = nil
        pendingMenuReady = false
        openingCachedWeb = cached
        webReady = false
        webMenuReady = false
        webThemeMode = nil
        showingZoomBar = false
        reloadingWebRelease = false
        webLoadingStage = WebDownloadProgress.loadingMessage
        webDownload = nil
        webDevelopmentProgress = nil
        session.onDownload = { [weak self, weak session] progress in
            guard let self, self.webSession === session else { return }
            self.webDownload = progress
        }
        session.onDevelopmentProgress = { [weak self, weak session] progress in
            guard let self, self.webSession === session,
                  progress.completed > (self.webDevelopmentProgress?.completed ?? -1) else { return }
            self.webDevelopmentProgress = progress
        }
        session.onProgress = { [weak self, weak session] stage in
            guard let self, self.webSession === session, self.webLoadingStage != stage else { return }
            self.webLoadingStage = stage
        }
        session.onReady = { [weak self, weak session] in
            guard let self, self.webSession === session else { return }
            let hadPendingDelay = self.loadingOverlayDelay != nil
            self.loadingOverlayDelay?.cancel()
            self.loadingOverlayDelay = nil
            if hadPendingDelay {
                self.webMenuReady = self.pendingMenuReady
            }
            self.webReady = true
            self.openingCachedWeb = false
            self.health.resume()
            if self.failure != nil && !self.connected { self.health.failed() }
            self.scheduleConnectionWarning()
            self.publishConnectionHealth()
            self.webDownload = nil
            self.webDevelopmentProgress = nil
            self.failure = nil
        }
        session.onFailure = { [weak self, weak session] error in
            guard let self, self.webSession === session else { return }
            if (error as? URLError)?.code == .cancelled { return }
            let pendingReload = self.loadingOverlayDelay != nil
            self.loadingOverlayDelay?.cancel()
            self.loadingOverlayDelay = nil
            self.pendingMenuReady = false
            if self.webReady && !pendingReload {
                self.connectionFailed()
                self.requestConnectionCheck()
            } else { self.failWebLoad(error) }
        }
        session.onConnectionFailure = { [weak self, weak session] in
            guard let self, self.webSession === session, self.webReady else { return }
            self.foregroundPending = true
            self.connectionFailed()
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.network.ensureLocalServices()
                self.requestConnectionCheck()
            }
        }
        session.onLoading = { [weak self, weak session] in
            guard let self, self.webSession === session else { return }
            self.foregroundPending = false
            self.foregroundRevision = 0
            self.webDownload = nil
            self.webDevelopmentProgress = nil
            self.failure = nil
            self.pendingMenuReady = false
            let keepDelay = self.webReady || self.loadingOverlayDelay != nil
            self.loadingOverlayDelay?.cancel()
            self.loadingOverlayDelay = nil
            if keepDelay {
                // 同源切号/快速重载先保留当前页面 250ms，避免瞬间闪出连接首页和双菜单；
                // 新页面的菜单就绪态单独记在 pendingMenuReady，超时或 onReady 时再统一落盘。
                self.loadingOverlayDelay = Task { @MainActor [weak self, weak session] in
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard !Task.isCancelled, let self, self.webSession === session else { return }
                    self.loadingOverlayDelay = nil
                    self.webReady = false
                    self.showingZoomBar = false
                    self.webMenuReady = self.pendingMenuReady
                }
            } else {
                self.webReady = false
                self.showingZoomBar = false
                self.webMenuReady = false
            }
        }
        session.onMenu = { [weak self] in
            self?.showingZoomBar = false
            self?.showingDetails = true
        }
        session.onReloadRelease = { [weak self, weak session] in
            guard let self, let session, self.webSession === session, !self.reloadingWebRelease else { return }
            self.reloadingWebRelease = true
            let generation = self.revision
            Task { @MainActor [weak self, weak session] in
                guard let self, let session else { return }
                let ok = await self.network.reloadWeb()
                guard self.webSession === session else { return }
                self.reloadingWebRelease = false
                guard generation == self.revision else { return }
                if ok {
                    self.webLoadingStage = WebDownloadProgress.loadingMessage
                    session.reloadStartup()
                } else {
                    session.reloadReleaseFailed()
                }
            }
        }
        session.onMenuReady = { [weak self, weak session] ready in
            guard let self, self.webSession === session else { return }
            self.pendingMenuReady = ready
            if self.loadingOverlayDelay == nil, self.webMenuReady != ready {
                self.webMenuReady = ready
            }
        }
        session.onThemeMode = { [weak self, weak session] mode in
            guard let self, self.webSession === session, self.webThemeMode != mode else { return }
            self.webThemeMode = mode
        }
        webSession = session
    }

    func reloadFailedWeb() {
        guard canReloadFailedWeb else { return }
        webLoadingStage = WebDownloadProgress.loadingMessage
        webSession?.reload()
    }

    private func failWebLoad(_ error: Error) {
        showingZoomBar = false
        let recovery = checkedAt != nil
            ? "本次已连到电脑，无需重新扫码。"
            : "可使用已保存的配对重试，无需重新扫码。"
        switch error as? RemoteWebStartupError {
        case .reported(let detail)?:
            // 旧网页用文案区分资源与渲染异常；有具体诊断的其他消息仍原样显示。
            switch detail {
            case "WeQ 界面资源加载失败，自动重试一次后仍未成功，请检查电脑与网络后重试。":
                failure = .init(kind: .webLoad, detail: "网页资源自动重试后仍未加载完成。")
            case "WeQ 界面启动异常，请重新连接。", nil:
                failure = .init(kind: .webStartup, detail: recovery)
            default:
                failure = .init(kind: .webStartup, detail: detail ?? recovery)
            }
        case .timeout?:
            failure = .init(kind: .webTimeout, detail: "最后进度：\(webLoadingStage)。\(recovery)")
        default:
            failure = .init(kind: .webLoad, detail: recovery)
        }
        loadingOverlayDelay?.cancel()
        loadingOverlayDelay = nil
        pendingMenuReady = false
        webDownload = nil
        webDevelopmentProgress = nil
        webReady = false
        webMenuReady = false
        reloadingWebRelease = false
        openingCachedWeb = false
        connected = false
        updateCachedWebAvailability()
        message = failure?.kind.title ?? "网页加载失败"
    }

    @discardableResult
    func forget(id: String? = nil) -> Bool {
        guard let saved = selectedComputer, id == nil || saved.id == id else { return false }
        var updated = savedComputers
        updated.removeSelected()
        disconnect()
        do { try persistComputers(updated) }
        catch {
            showConnectionFailure(error)
            return false
        }
        network.clearWebCache(for: saved)
        if let state = saved.enrollmentState, !updated.computers.contains(where: { $0.enrollmentState == state }) {
            network.removeEnrollmentState(state)
        }
        network.beginStop()
        network.useEnrollmentState(selectedComputer?.enrollmentState)
        return true
    }

    init(network: EmbeddedNetwork) {
        self.network = network
        switch SavedComputers.loadStatus(legacyEnrollmentState: EmbeddedNetwork.legacyEnrollmentState) {
        case .success(let catalog):
            savedComputers = catalog
        case .failure(let error):
            credentialsReadable = false
            credentialsError = error
        }
        rememberedComputer = selectedComputer != nil
        network.useEnrollmentState(selectedComputer?.enrollmentState)
        reconnectPaused = !autoConnectOnLaunch
        updateCachedWebAvailability()
    }

    // 仅模拟器 Debug 构建接受回环测试配置；真机/Release 无系统网络绕行入口。
    private var testEndpoint: URL? {
        #if DEBUG && targetEnvironment(simulator)
        guard ProcessInfo.processInfo.arguments.contains("--remote-integration-test"),
              let value = ProcessInfo.processInfo.environment["WEQ_REMOTE_TEST_ENDPOINT"],
              let url = URL(string: value), url.scheme == "http", url.host == "127.0.0.1",
              url.port != nil, url.path.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        return url
        #else
        return nil
        #endif
    }

    var testMode: Bool { testEndpoint != nil }

    func pair(updating: Bool = false) async {
        guard !pairingInProgress else { return }
        guard ensureCredentialsLoaded(allowResetOnCorruption: !updating) else { showConnectionFailure(RemoteError.credential); return }
        let text = invitationText
        let invitation: PairingInvitation
        do {
            invitation = try PairingInvitation(text)
            let match = updating ? selectedComputer : savedComputers.matching(invitation)
            if let match {
                if match.id != savedComputers.selectedID {
                    try selectComputer(match.id)
                }
                addingComputer = false
                invitationText = text
                await updateConnection()
                return
            }
            if updating { return }
        } catch {
            failure = .init(kind: .pairing, detail: error.localizedDescription)
            return
        }
        if rememberedComputer {
            disconnect()
            addingComputer = true
        }
        preparePairing()
        guard !busy, polling == nil else { return }
        failure = nil
        busy = true
        submittingPairing = true
        let generation = revision
        defer { if generation == revision { submittingPairing = false; busy = false } }
        do {
            invitationText = ""
            network.useEnrollmentState(selectedComputer?.enrollmentState)
            if invitation.fingerprint != nil && !invitation.isMultiRoute { await network.stop() }
            if let authKey = invitation.authKey {
                guard !testMode, let expiresAt = invitation.expiresAt else { throw RemoteError.enrollment }
                invitationText = ""
                message = "正在入网"
                try await network.enroll(authKey: authKey, expiresAt: expiresAt)
                guard generation == revision else { throw CancellationError() }
            }
            let selection: RemoteSelection
            if let testEndpoint { selection = RemoteSelection(api: RemoteAPI(endpoint: testEndpoint, session: URLSession(configuration: EmbeddedNetwork.configuration(), delegate: NoRedirectDelegate(), delegateQueue: nil), deviceInfo: deviceInfo), status: nil, latencyMillis: nil) }
            else { selection = try await selectConnection(invitation.endpoints, pin: invitation.fingerprint, probe: invitation.isMultiRoute ? .hello : .none) }
            let newAPI = selection.api
            let session = newAPI.session
            let token = try DeviceCredential()
            let claim: PairClaim
            let requestedAt = Date().timeIntervalSince1970 * 1000
            do {
                claim = try await newAPI.request("v1/pair", method: "POST", body: [
                    "invitation": invitation.secret, "name": "WeQ Remote iOS", "tokenHash": token.hash, "scope": "web:access",
                ])
            } catch { session.invalidateAndCancel(); throw error }
            guard generation == revision, !Task.isCancelled else { session.invalidateAndCancel(); return }
            guard claim.code.count == 6, claim.code.allSatisfy(\.isNumber),
                  claim.expiresAt.isFinite, claim.expiresAt > 0 else {
                session.invalidateAndCancel()
                throw RemoteError.response
            }
            // 双端时钟可能存在偏差；本地轮询时限按本机时钟钳制在合理区间，真实过期由电脑端裁定。
            let localExpiry = min(max(claim.expiresAt, requestedAt + 30_000), requestedAt + 180_000)
            let boundedClaim = PairClaim(id: claim.id, code: claim.code, expiresAt: localExpiry)
            api?.session.invalidateAndCancel()
            api = newAPI
            credential = token
            fingerprint = newAPI.endpoint.scheme == "https" ? invitation.fingerprint : nil
            endpoints = invitation.isMultiRoute ? invitation.endpoints : nil
            routeFingerprint = invitation.isMultiRoute ? invitation.fingerprint : nil
            allowsEmbedded = invitation.endpoints.contains(where: PairingInvitation.isTailnetEndpoint)
            computerAddress = newAPI.endpoint.host
            invitationText = ""
            code = boundedClaim.code
            connected = false
            latency = nil
            checkedAt = nil
            message = "等待电脑确认"
            pendingClaim = boundedClaim
            startApprovalPolling()
        } catch is CancellationError {} catch {
            if generation == revision {
                network.useEnrollmentState(selectedComputer?.enrollmentState)
                failure = .init(kind: .pairing, detail: error.localizedDescription)
            }
        }
    }

    private func updateConnection() async {
        guard polling == nil else { return }
        let text = invitationText
        disconnect()
        busy = true
        message = "正在更新连接"
        let generation = revision
        defer { if generation == revision { busy = false } }
        do {
            guard let saved = selectedComputer else { throw RemoteError.credential }
            network.useEnrollmentState(saved.enrollmentState)
            let invitation = try PairingInvitation(text)
            // 更新连接时明确应用新 Key，即使随后局域网入口先响应也保留新入网身份。
            if let key = invitation.authKey, let expiry = invitation.expiresAt {
                try await network.enroll(authKey: key, expiresAt: expiry)
            }
            guard generation == revision else { throw CancellationError() }
            let selection = try await selectConnection(invitation.endpoints, pin: invitation.fingerprint,
                                                     probe: .status, token: saved.token)
            var adopted = false
            defer { if !adopted { selection.api.session.invalidateAndCancel() } }
            guard generation == revision else { throw CancellationError() }
            let updated = try saved.updatingRoutes(from: invitation, selected: selection.api.endpoint, enrollmentState: network.stateName)
            try saveComputer(updated)
            api = selection.api
            adopted = true
            credential = try DeviceCredential(token: updated.token)
            endpoints = updated.availableEndpoints
            routeFingerprint = updated.routeFingerprint ?? updated.fingerprint
            allowsEmbedded = updated.canUseEmbedded
            fingerprint = updated.fingerprint
            computerAddress = updated.endpoint.host
            paired = true
            reconnectPaused = false
            await refresh(verified: selection)
        } catch is CancellationError {} catch {
            if generation == revision {
                network.useEnrollmentState(selectedComputer?.enrollmentState)
                if case RemoteError.unauthorized = error {
                    failure = .init(kind: .verification, detail: "新入口未接受现有授权，原连接已保留。")
                } else { showConnectionFailure(error) }
            }
        }
    }

    private func startApprovalPolling() {
        guard !pairingSuspended, polling == nil, let claim = pendingClaim else { return }
        let generation = revision
        polling = Task { [weak self] in await self?.waitForApproval(claim, generation: generation) }
    }

    private func waitForApproval(_ claim: PairClaim, generation: Int) async {
        defer { if generation == revision, !Task.isCancelled { polling = nil } }
        do {
            _ = try await waitForRemoteApproval(claim, recover: {
                guard generation == self.revision, !Task.isCancelled else { throw CancellationError() }
                guard let endpoints = self.endpoints else { return }
                // 未批准的设备不能请求 status；仅用 hello 找到可达路径。
                let replacement = try await self.selectConnection(endpoints, pin: self.routeFingerprint, probe: .hello)
                guard generation == self.revision, !Task.isCancelled else { replacement.api.session.invalidateAndCancel(); throw CancellationError() }
                self.api?.session.invalidateAndCancel()
                self.api = replacement.api
                self.fingerprint = replacement.api.endpoint.scheme == "https" ? self.routeFingerprint : nil
                self.computerAddress = replacement.api.endpoint.host
            }, read: {
                guard generation == self.revision, let api = self.api, let credential = self.credential else { throw CancellationError() }
                return try await api.request("v1/pair/\(claim.id.uuidString.lowercased())", token: credential.token, timeout: 3)
            })
            guard generation == revision, !Task.isCancelled, let api, let credential else { return }
            if !testMode && (EmbeddedNetwork.integrationControl == nil || ProcessInfo.processInfo.arguments.contains("--remote-keep-credential")) {
                try saveComputer(SavedConnection(endpoint: api.endpoint, token: credential.token, fingerprint: fingerprint,
                    endpoints: endpoints, routeFingerprint: routeFingerprint, allowsEmbedded: allowsEmbedded,
                    enrollmentState: network.stateName), select: true)
            }
            paired = true
            rememberedComputer = !testMode
            addingComputer = false
            reconnectPaused = false
            pendingClaim = nil
            code = nil
            await refresh()
        } catch is CancellationError {} catch {
            if generation == revision, !Task.isCancelled {
                disconnect()
                network.useEnrollmentState(selectedComputer?.enrollmentState)
                failure = .init(kind: .pairing, detail: error.localizedDescription)
            }
        }
    }

    func refresh() async {
        guard !busy else { return }
        await refresh(verified: nil)
    }

    private func prepareWeb(api: RemoteAPI, token: String, pin: String?, status: ComputerStatus?, generation: Int) async throws {
        guard !testMode, failure?.kind.retriesWeb != true else { return }
        let release = status?.webRelease ?? ""
        if webSession != nil {
            // A route failure must not discard a locally usable document.
            try await network.attachWeb(endpoint: api.endpoint, token: token, fingerprint: pin, release: release)
            return
        }
        do {
            if let session = try await network.webSession(token: token, endpoint: api.endpoint, fingerprint: pin,
                release: release, accountEntry: status?.webAccountEntry == true, themeAccent: webThemeAccent,
                pageZoomPercent: pageZoomPercent) {
                guard generation == revision, !Task.isCancelled else {
                    session.close()
                    if generation == revision { network.closeWeb() }
                    throw CancellationError()
                }
                adoptWebSession(session)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw RemoteWebStartupError.load(error) }
    }

    @discardableResult
    private func refreshConnectionRoutes(_ catalog: RemoteConnectionRoutes?, active: URL, token: String) -> Bool {
        guard let current = selectedComputer, current.token == token, !testMode,
              EmbeddedNetwork.integrationControl == nil || ProcessInfo.processInfo.arguments.contains("--remote-keep-credential"),
              let catalog else { return false }
        let activeIsManual = current.validManualEndpoints.contains(active)
        let knownPin = routeFingerprint ?? fingerprint ?? current.routeFingerprint ?? current.fingerprint
        let canEmbed = current.canUseEmbedded
        guard let routes = catalog.updatedEndpoints(
            active: active,
            knownPin: knownPin,
            allowsEmbedded: canEmbed,
            preserveActiveInReported: !activeIsManual
        ) else { return false }
        let keptManual = current.validManualEndpoints.filter { !routes.contains($0) }
        let nextManual: [URL]? = keptManual.isEmpty ? nil : keptManual
        let primaryEndpoint = routes.contains(active) ? active : (routes.first ?? active)
        let catalogChanged = current.reportedEndpoints != routes || current.routeFingerprint != catalog.fingerprint
        guard catalogChanged || current.manualEndpoints != nextManual || current.endpoint != primaryEndpoint else {
            endpoints = current.availableEndpoints
            return false
        }
        let updated = SavedConnection(endpoint: primaryEndpoint, token: token,
                                      fingerprint: primaryEndpoint.scheme == "https" ? catalog.fingerprint : nil,
                                      endpoints: routes, routeFingerprint: catalog.fingerprint, allowsEmbedded: canEmbed,
                                      enrollmentState: current.enrollmentState, name: current.name,
                                      preferredEndpoint: current.preferredEndpoint,
                                      manualEndpoints: nextManual)
        do { try saveComputer(updated) } catch { return false }
        endpoints = updated.availableEndpoints
        routeFingerprint = catalog.fingerprint
        return catalogChanged
    }

    // verified 为选路阶段已完成的鉴权状态读取；同一条入口直接沿用，避免连接时重复核验。
    private func refresh(verified: RemoteSelection?) async {
        if webReady, verified == nil { await refreshLiveConnection(); return }
        guard let api, let credential else { return }
        let generation = revision
        busy = true
        defer { if generation == revision { busy = false } }
        do {
            let requestMillis: Int
            let status: ComputerStatus
            if let verified, verified.api.endpoint == api.endpoint, let value = verified.status, let probed = verified.latencyMillis {
                status = value
                requestMillis = probed
            } else {
                let start = ContinuousClock.now
                let value: ComputerStatus = try await api.request("v1/status", token: credential.token)
                try value.validate()
                status = value
                requestMillis = elapsedMillis(ContinuousClock.now - start)
            }
            guard generation == revision, !Task.isCancelled else { return }
            checkedAt = Date()
            unversionedComputerWeb = status.webRelease == nil
            acceptThemeAccent(status)
            refreshConnectionRoutes(status.connectionRoutes, active: api.endpoint, token: credential.token)
            try await prepareWeb(api: api, token: credential.token, pin: fingerprint, status: status, generation: generation)
            guard generation == revision, failure?.kind.retriesWeb != true else { return }
            latency = requestMillis
            health.succeeded(at: Date(), latency: requestMillis)
            scheduleConnectionWarning()
            connected = true
            code = nil
            message = "电脑在线"
            failure = nil
        } catch is CancellationError {} catch {
            if generation == revision, !Task.isCancelled {
                connectionFailed()
                let routeError = (error as? RemoteWebStartupError)?.loadCause ?? error
                if let endpoints, let currentSaved = selectedComputer, currentSaved.validPreferredEndpoint == nil, remoteRouteCanRetry(routeError) {
                    do {
                        let replacement: RemoteSelection
                        if endpoints.allSatisfy({ $0 == api.endpoint }) {
                            // 单入口刚刚已经失败，跳过对同一地址的重复 12s 探测，直接尝试局域网 mDNS 发现。
                            guard let discovered = try await discoverAndSelectConnection(for: currentSaved, excluding: endpoints) else {
                                throw error
                            }
                            replacement = discovered
                        } else {
                            do {
                                replacement = try await selectConnection(endpoints, pin: routeFingerprint, probe: .status, token: credential.token)
                            } catch {
                                if remoteRouteCanRetry(error),
                                   let discovered = try await discoverAndSelectConnection(for: currentSaved, excluding: endpoints) {
                                    replacement = discovered
                                } else {
                                    throw error
                                }
                            }
                        }
                        var adopted = false
                        defer { if !adopted { replacement.api.session.invalidateAndCancel() } }
                        guard generation == revision else { replacement.api.session.invalidateAndCancel(); return }
                        let pin = replacement.api.endpoint.scheme == "https" ? routeFingerprint : nil
                        checkedAt = Date()
                        unversionedComputerWeb = replacement.status?.webRelease == nil
                        acceptThemeAccent(replacement.status)
                        try await prepareWeb(api: replacement.api, token: credential.token, pin: pin, status: replacement.status, generation: generation)
                        guard generation == revision, failure?.kind.retriesWeb != true else { return }
                        api.session.invalidateAndCancel(); self.api = replacement.api
                        adopted = true
                        fingerprint = pin; computerAddress = replacement.api.endpoint.host
                        refreshConnectionRoutes(replacement.status?.connectionRoutes, active: replacement.api.endpoint, token: credential.token)
                        latency = replacement.latencyMillis; connected = true; message = "电脑在线"; failure = nil
                        health.succeeded(at: Date(), latency: replacement.latencyMillis)
                        scheduleConnectionWarning()
                        return
                    } catch { if generation == revision, !Task.isCancelled { fail(error) } }
                } else { fail(error) }
            }
        }
    }

    private func refreshLiveConnection() async {
        guard let api, let credential, !busy else { return }
        let generation = revision
        let timeout = health.requestTimeout
        let epoch = healthEpoch
        let recover = health.failedChecks > 0
        health.beginCheck()
        scheduleConnectionWarning()
        busy = true
        defer { if generation == revision { busy = false } }
        do {
            if !testMode, recover || foregroundPending { await network.ensureLocalServices() }
            let pinned = selectedComputer?.validPreferredEndpoint
            let selection: RemoteSelection
            do {
                selection = try await withRemoteTimeout(timeout, discard: { (selection: RemoteSelection) in
                    if selection.api.session !== api.session { selection.api.session.invalidateAndCancel() }
                }) { [self] in
                    if recover {
                        let candidates = pinned.map { [$0] } ?? (endpoints ?? [api.endpoint])
                        return try await selectConnection(candidates, pin: routeFingerprint ?? fingerprint, probe: .status, token: credential.token, timeout: timeout)
                    }
                    let start = ContinuousClock.now
                    let value: ComputerStatus = try await api.request("v1/status", token: credential.token, timeout: timeout)
                    try value.validate()
                    return RemoteSelection(api: api, status: value, latencyMillis: elapsedMillis(ContinuousClock.now - start))
                }
            } catch {
                // 旧候选（如黑洞 IP）耗尽原超时后，为自动选路额外提供独立的短窗口 mDNS 找回预算。
                if recover, pinned == nil, let currentSaved = selectedComputer, remoteRouteCanRetry(error),
                   generation == revision, epoch == healthEpoch, !Task.isCancelled,
                   let discovered = try await withRemoteTimeout(max(timeout, 8), discard: { (selection: RemoteSelection?) in
                       selection?.api.session.invalidateAndCancel()
                   }, operation: { [self] in
                       try await discoverAndSelectConnection(for: currentSaved, excluding: endpoints ?? [api.endpoint], timeout: 5)
                   }) {
                    selection = discovered
                } else {
                    throw error
                }
            }
            var adopted = selection.api.session === api.session
            defer { if !adopted { selection.api.session.invalidateAndCancel() } }
            guard generation == revision, epoch == healthEpoch, !Task.isCancelled else {
                if selection.api.session !== api.session { selection.api.session.invalidateAndCancel() }
                return
            }
            let pin = selection.api.endpoint.scheme == "https" ? routeFingerprint ?? fingerprint : nil
            if !testMode {
                try await network.attachWeb(endpoint: selection.api.endpoint, token: credential.token, fingerprint: pin, release: selection.status?.webRelease ?? "")
            }
            guard generation == revision, epoch == healthEpoch, !Task.isCancelled else { return }
            acceptThemeAccent(selection.status)
            refreshConnectionRoutes(selection.status?.connectionRoutes, active: selection.api.endpoint, token: credential.token)
            if selection.api.session !== api.session {
                api.session.invalidateAndCancel()
                self.api = selection.api
                adopted = true
                fingerprint = pin
                computerAddress = selection.api.endpoint.host
            }
            latency = selection.latencyMillis
            checkedAt = Date()
            unversionedComputerWeb = selection.status?.webRelease == nil
            if health.warning != nil { connectionRecovery += 1 }
            if foregroundPending {
                foregroundPending = false
                foregroundRevision += 1
            }
            health.succeeded(at: Date(), latency: latency)
            publishConnectionHealth()
            scheduleConnectionWarning()
            connected = true
            message = "电脑在线"
            failure = nil
        } catch {
            guard generation == revision, epoch == healthEpoch, !Task.isCancelled else { return }
            if case RemoteError.unauthorized = error { fail(error); return }
            health.checkFailed()
            scheduleConnectionWarning()
            connected = false
            showConnectionFailure(error)
        }
    }

    private func showConnectionFailure(_ error: Error) {
        if let preferred = selectedComputer?.validPreferredEndpoint, remoteRouteCanRetry(error) {
            let missing = selectedComputer?.availableEndpoints.contains(preferred) == false
            let detail = missing
                ? "已固定的地址 \(preferred.absoluteString) 已不在电脑当前地址列表中，可切回自动选路或选择其他地址。"
                : "已固定连接 \(preferred.absoluteString)，但当前无法访问。可切回自动选路或选择其他地址。"
            failure = .init(kind: .connection, detail: detail)
        } else if case RemoteError.http(let code) = error {
            failure = .init(kind: .verification, detail: "电脑返回 HTTP \(code)。")
        } else if case RemoteError.certificate = error {
            failure = .init(kind: .verification, detail: error.localizedDescription)
        } else if remoteRouteCanRetry(error) {
            let detail = localNetworkPermissionDenied
                ? "未开启本地网络权限，无法在局域网自动发现或连接电脑。请在系统设置中允许 WeQ Remote 访问本地网络。"
                : "请确认电脑上的 WeQ 正在运行，且手机能访问电脑。"
            failure = .init(kind: .connection, detail: detail)
        } else {
            failure = .init(kind: .verification, detail: error.localizedDescription)
        }
    }

    private func fail(_ error: Error) {
        connectionFailed()
        connected = false
        if case RemoteError.unauthorized = error {
            if let selectedComputer, credential == nil || credential?.token == selectedComputer.token {
                guard forget() else { return }
            } else { disconnect() }
            failure = .init(kind: .authorization, detail: error.localizedDescription)
        } else if error is RemoteWebStartupError {
            failWebLoad(error)
        } else if failure?.kind.retriesWeb != true {
            showConnectionFailure(error)
        }
        message = failure?.kind.title ?? "连接失败"
    }

    func disconnect() {
        healthEpoch += 1
        acceptThemeAccent(nil)
        network.dataSaverMode = "auto"
        connectionRecovery = 0
        foregroundRevision = 0
        foregroundPending = false
        eventCheck?.cancel()
        eventCheck = nil
        eventCheckID = nil
        lastEventCheck = nil
        healthDeadline?.cancel()
        healthDeadline = nil
        health = ConnectionHealth()
        webDownload = nil
        webDevelopmentProgress = nil
        unversionedComputerWeb = false
        probeGeneration += 1
        routeProbes.removeAll()
        probingRoutes = false
        switchingRoute = false
        routeSwitchError = nil
        routeRefreshNotice = nil
        localNetworkPermissionDenied = false
        discoveringLan = false
        reconnectPaused = true
        for session in probingSessions.values { session.invalidateAndCancel() }
        probingSessions.removeAll()
        loadingOverlayDelay?.cancel()
        loadingOverlayDelay = nil
        pendingMenuReady = false
        webReady = false
        webMenuReady = false
        webThemeMode = nil
        showingZoomBar = false
        reloadingWebRelease = false
        openingCachedWeb = false
        webSession?.close()
        network.closeWeb()
        webSession = nil
        revision += 1
        submittingPairing = false
        pendingClaim = nil
        polling?.cancel()
        polling = nil
        api?.session.invalidateAndCancel()
        api = nil
        credential = nil
        endpoints = nil
        routeFingerprint = nil
        allowsEmbedded = false
        fingerprint = nil
        connected = false
        paired = false
        busy = false
        code = nil
        latency = nil
        checkedAt = nil
        computerAddress = nil
        message = "未配对"
        failure = nil
        invitationText = ""
        updateCachedWebAvailability()
    }
}
