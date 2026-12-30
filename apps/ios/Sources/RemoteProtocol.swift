import CryptoKit
import Foundation
import Security

enum RemoteError: LocalizedError {
    case invitation, network, credential, certificate, expired, enrollment, unauthorized, response, http(Int)

    var errorDescription: String? {
        switch self {
        case .invitation: return "配对链接无效，请重新扫描电脑上的二维码。"
        case .network: return "无法连接电脑，请检查电脑是否在线及网络是否可达。"
        case .credential: return "无法生成安全的设备凭据。"
        case .certificate: return "电脑证书已变化。请核对电脑后扫码更新连接。"
        case .expired: return "电脑确认已超时，请重新生成配对码。"
        case .enrollment: return "入网未完成，请检查 Key 是否已使用、过期或需要管理员批准，再重新生成邀请。"
        case .unauthorized: return "设备未授权或授权已被撤销，请重新配对。"
        case .response: return "电脑返回了不兼容的数据。"
        case .http(let code): return "电脑返回 HTTP \(code)，请检查邀请是否有效。"
        }
    }
}

struct PairingInvitation: Equatable {
    let endpoint: URL
    let endpoints: [URL]
    let isMultiRoute: Bool
    let secret: String
    let authKey: String?
    let expiresAt: Double?
    let fingerprint: String?

    init(_ text: String) throws {
        guard text.utf8.count <= 2048,
              let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "weq-remote", components.host == "pair",
              components.user == nil, components.password == nil, components.port == nil,
              components.path.isEmpty, components.fragment == nil,
              let items = components.queryItems,
              let rawEndpoint = items.first(where: { $0.name == "endpoint" })?.value,
              let endpoint = URL(string: rawEndpoint),
              let secret = items.first(where: { $0.name == "invitation" })?.value,
              secret.count == 64, secret.allSatisfy({ "0123456789abcdef".contains($0) })
        else { throw RemoteError.invitation }
        self.endpoint = endpoint
        self.secret = secret
        let version = items.first(where: { $0.name == "v" })?.value
        isMultiRoute = version == "4"
        let grouped = Dictionary(grouping: items, by: \.name)
        guard grouped.allSatisfy({ ($0.key == "endpoint" && version == "4") || $0.value.count == 1 }) else { throw RemoteError.invitation }
        let candidates = items.filter { $0.name == "endpoint" }.compactMap { $0.value.flatMap(URL.init(string:)) }
        guard candidates.count == grouped["endpoint"]?.count else { throw RemoteError.invitation }
        endpoints = candidates
        if version == "4" {
            let hasKey = grouped["authKey"] != nil
            let expected: Set<String> = hasKey ? ["v", "endpoint", "invitation", "fingerprint", "authKey", "expiresAt"] : ["v", "endpoint", "invitation", "fingerprint"]
            guard Set(grouped.keys) == expected, (1...8).contains(candidates.count), Set(candidates).count == candidates.count,
                  candidates.allSatisfy({ Self.isDirectEndpoint($0) || Self.isTailnetEndpoint($0) }),
                  let pin = grouped["fingerprint"]?.first?.value,
                  pin.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil else { throw RemoteError.invitation }
            fingerprint = pin
            if hasKey {
                let now = Date().timeIntervalSince1970 * 1000
                guard candidates.contains(where: Self.isTailnetEndpoint),
                      let key = grouped["authKey"]?.first?.value, Self.validAuthKey(key),
                      let text = grouped["expiresAt"]?.first?.value, text.range(of: "^[0-9]{13}$", options: .regularExpression) != nil,
                      let expiry = Double(text), expiry > now - 600_000,
                      expiry <= now + 900_000 else { throw RemoteError.invitation }
                authKey = key; expiresAt = expiry
            } else { authKey = nil; expiresAt = nil }
        } else if version == "3", Set(items.map(\.name)) == Set(["v", "endpoint", "invitation", "fingerprint"]),
           Self.isDirectEndpoint(endpoint), let pin = items.first(where: { $0.name == "fingerprint" })?.value,
           pin.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil {
            fingerprint = pin; authKey = nil; expiresAt = nil
        } else if version == "1", Self.isTailnetEndpoint(endpoint), Set(items.map(\.name)) == Set(["v", "endpoint", "invitation"]) {
            authKey = nil; expiresAt = nil; fingerprint = nil
        } else if version == "2", Set(items.map(\.name)) == Set(["v", "endpoint", "invitation", "authKey", "expiresAt"]),
                  Self.isTailnetEndpoint(endpoint),
                  let key = items.first(where: { $0.name == "authKey" })?.value, Self.validAuthKey(key),
                  let expiryText = items.first(where: { $0.name == "expiresAt" })?.value,
                  expiryText.range(of: "^[0-9]{13}$", options: .regularExpression) != nil,
                  let expiry = Double(expiryText),
                  expiry > Date().timeIntervalSince1970 * 1000 - 600_000,
                  expiry <= Date().timeIntervalSince1970 * 1000 + 900_000 {
            authKey = key; expiresAt = expiry; fingerprint = nil
        } else { throw RemoteError.invitation }
    }

    static func validAuthKey(_ key: String) -> Bool {
        key.range(of: "\\Atskey-auth-[A-Za-z0-9_-]{20,200}\\z", options: .regularExpression) != nil
    }

    static func isDirectEndpoint(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.path.isEmpty,
              url.query == nil, url.fragment == nil, let port = url.port, (1...65535).contains(port),
              let host = url.host else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ part in
            guard let value = Int(part) else { return false }; return (0...255).contains(value) && String(value) == part
        }), let a = Int(parts[0]), let b = Int(parts[1]) else { return false }
        return a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 100 && (64...127).contains(b))
    }

    static func isTailnetEndpoint(_ url: URL) -> Bool {
        guard url.scheme == "http", url.user == nil, url.password == nil,
              url.path.isEmpty, url.query == nil, url.fragment == nil,
              let port = url.port, (1...65535).contains(port), let host = url.host else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ part in
            guard let number = Int(part) else { return false }
            return String(number) == part
        }),
              let a = Int(parts[0]), let b = Int(parts[1]), let c = Int(parts[2]), let d = Int(parts[3]) else { return false }
        return a == 100 && (64...127).contains(b) && (0...255).contains(c) && (0...255).contains(d)
    }

    enum ManualEndpointError: LocalizedError, Equatable {
        case empty
        case unsupportedScheme
        case invalidFormat
        case missingOrInvalidPort
        case disallowedHost
        case missingFingerprint
        case httpRequiresTailnet
        case embeddedNotAllowed

        var errorDescription: String? {
            switch self {
            case .empty:
                return "请输入电脑地址，例如 192.168.1.8:7691"
            case .unsupportedScheme:
                return "仅支持 https:// 或 http:// 地址"
            case .invalidFormat:
                return "地址格式无效，请仅填写协议、IP 和端口"
            case .missingOrInvalidPort:
                return "请填写有效端口（1–65535），例如 192.168.1.8:7691"
            case .disallowedHost:
                return "仅支持局域网私有 IPv4 或 Tailscale 地址（100.64.0.0/10）"
            case .missingFingerprint:
                return "当前配对缺少证书指纹，无法添加 HTTPS 地址，请先更新连接资料"
            case .httpRequiresTailnet:
                return "HTTP 仅支持内嵌 Tailscale 地址（100.64.0.0/10），局域网请使用 https://"
            case .embeddedNotAllowed:
                return "当前配对未启用内嵌 Tailscale，请使用 https:// 地址"
            }
        }
    }

    static func normalizeManualEndpoint(_ raw: String, hasFingerprint: Bool, allowsEmbedded: Bool) -> Result<URL, ManualEndpointError> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        guard text.utf8.count <= 256, !text.contains(where: \.isWhitespace) else {
            return .failure(.invalidFormat)
        }
        let candidate: String
        if let range = text.range(of: "://") {
            let scheme = text[..<range.lowerBound].lowercased()
            guard scheme == "https" || scheme == "http" else { return .failure(.unsupportedScheme) }
            candidate = scheme + "://" + text[range.upperBound...]
        } else {
            let defaultScheme = (hasFingerprint || !allowsEmbedded) ? "https" : "http"
            candidate = defaultScheme + "://" + text
        }
        var cleaned = candidate
        if let schemeEnd = cleaned.range(of: "://")?.upperBound {
            let afterScheme = cleaned[schemeEnd...]
            if !afterScheme.contains("?"), !afterScheme.contains("#"),
               let firstSlash = afterScheme.firstIndex(of: "/") {
                let tail = afterScheme[firstSlash...]
                if tail.allSatisfy({ $0 == "/" }) {
                    cleaned = String(cleaned[..<firstSlash])
                }
            }
        }
        // 在构造 URLComponents 前检查显式端口，避免非法端口号直接返回 nil 导致误报格式错误。
        if let schemeRange = cleaned.range(of: "://") {
            let authority = String(cleaned[schemeRange.upperBound...])
            if authority.contains("/") || authority.contains("?") || authority.contains("#") || authority.contains("@") {
                return .failure(.invalidFormat)
            }
            let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return .failure(.missingOrInvalidPort) }
            guard let port = Int(pieces[1]), (1...65535).contains(port), String(port) == pieces[1] else {
                return .failure(.missingOrInvalidPort)
            }
        }
        guard let components = URLComponents(string: cleaned),
              let scheme = components.scheme?.lowercased(),
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil,
              let host = components.host, !host.isEmpty,
              let port = components.port, (1...65535).contains(port),
              let url = URL(string: "\(scheme)://\(host):\(port)") else {
            return .failure(.invalidFormat)
        }
        if scheme == "https" {
            guard isDirectEndpoint(url) else { return .failure(.disallowedHost) }
            guard hasFingerprint else { return .failure(.missingFingerprint) }
            return .success(url)
        } else if scheme == "http" {
            guard isTailnetEndpoint(url) else { return .failure(.httpRequiresTailnet) }
            guard allowsEmbedded else { return .failure(.embeddedNotAllowed) }
            return .success(url)
        }
        return .failure(.unsupportedScheme)
    }
}

struct DeviceCredential {
    let token: String
    var hash: String { SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined() }

    init() throws {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw RemoteError.credential }
        token = bytes.map { String(format: "%02x", $0) }.joined()
    }

    init(token: String) throws {
        guard token.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil else { throw RemoteError.credential }
        self.token = token
    }
}

enum RemoteRouteKind: String, Equatable {
    case lan = "局域网"
    case systemTailscale = "系统 Tailscale"
    case embeddedTailscale = "内嵌 Tailscale"

    static func classify(_ url: URL) -> Self {
        if url.scheme == "http" { return .embeddedTailscale }
        if let host = url.host, host.hasPrefix("100.") {
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 4, let second = Int(parts[1]), (64...127).contains(second) {
                return .systemTailscale
            }
        }
        return .lan
    }
}

func routeProbeErrorMessage(_ error: Error) -> String {
    if case RemoteError.certificate = error { return "证书不匹配" }
    if case RemoteError.unauthorized = error { return "未授权" }
    if case RemoteError.response = error { return "响应不兼容" }
    if case RemoteError.http(let code) = error { return "HTTP \(code)" }
    if let url = error as? URLError, url.code == .timedOut { return "超时" }
    return "不可达"
}

enum RemoteTransportConfiguration {
    /// 局域网、系统 Tailscale（TUN 路由）与本机环回接口均禁用系统或 VPN 下发的 HTTP 代理，
    /// 避免在 Shadowrocket 等代理下把私网或环回请求送入 HTTP 代理导致超时或不可达。
    static func direct(requestTimeout: TimeInterval = 12, resourceTimeout: TimeInterval = 15) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        return configuration
    }
}

struct EmbeddedNetworkStatusPresentation: Equatable {
    let connected: Bool
    let message: String
}

/// 将内嵌 Tailscale 的 BackendState 映射为界面展示。
/// 当节点留在内存但已无活跃连接等待者（例如先前的并发选路已被取消）且后端尚未就绪时，
/// 不继续停留为「正在连接」，而是如实展示「内嵌网络未就绪」。
func embeddedNetworkStatusPresentation(backendState: String, activelyConnecting: Bool) -> EmbeddedNetworkStatusPresentation {
    switch backendState {
    case "Running":
        return .init(connected: true, message: "已连接")
    case "NeedsLogin":
        return .init(connected: false, message: "等待网络登录")
    case "NeedsMachineAuth":
        return .init(connected: false, message: "等待网络管理员批准")
    case "Starting", "NoState":
        return .init(connected: false, message: activelyConnecting ? "正在连接" : "内嵌网络未就绪")
    case "Stopped", "InUseOtherUser":
        return .init(connected: false, message: "内嵌网络未就绪")
    default:
        return .init(connected: false, message: "网络连接失败，请重试")
    }
}

enum EmbeddedProbeFallback: Equatable {
    case inactive(String)
    case failed(String)
}

func embeddedRouteProbeFallback(message: String, hasNodeOrStartupForState: Bool) -> EmbeddedProbeFallback {
    if !hasNodeOrStartupForState {
        return .inactive("内嵌网络未启动")
    }
    if message == "网络连接失败，请重试" {
        return .failed(message)
    }
    if message == "未启动" {
        return .inactive("内嵌网络未启动")
    }
    if message == "已连接" {
        return .inactive("内嵌网络未就绪")
    }
    return .inactive(message)
}

struct SavedConnection: Codable, Identifiable {
    static let maxManualEndpoints = 8

    let endpoint: URL
    let token: String
    let fingerprint: String?
    let endpoints: [URL]?
    let routeFingerprint: String?
    let allowsEmbedded: Bool?
    let enrollmentState: String?
    var name: String?
    var preferredEndpoint: URL?
    var manualEndpoints: [URL]?
    var id: String { token }
    var label: String { name ?? address }
    var address: String { endpoint.host.map { host in endpoint.port.map { "\(host):\($0)" } ?? host } ?? endpoint.absoluteString }
    var hasFingerprint: Bool { (routeFingerprint ?? fingerprint) != nil }
    var canUseEmbedded: Bool {
        allowsEmbedded ?? (endpoints ?? [endpoint]).contains(where: PairingInvitation.isTailnetEndpoint)
    }
    var reportedEndpoints: [URL] {
        var result: [URL] = []
        for candidate in (endpoints ?? [endpoint]) where canUseEmbedded || candidate.scheme == "https" {
            if !result.contains(candidate) { result.append(candidate) }
        }
        return result
    }
    var validManualEndpoints: [URL] {
        let reported = Set(reportedEndpoints)
        var result: [URL] = []
        for candidate in (manualEndpoints ?? []) {
            let allowed = (PairingInvitation.isDirectEndpoint(candidate) && hasFingerprint)
                || (PairingInvitation.isTailnetEndpoint(candidate) && canUseEmbedded)
            if allowed && !reported.contains(candidate) && !result.contains(candidate) {
                result.append(candidate)
                if result.count == Self.maxManualEndpoints { break }
            }
        }
        return result
    }
    var availableEndpoints: [URL] {
        reportedEndpoints + validManualEndpoints
    }
    var validPreferredEndpoint: URL? {
        guard let preferredEndpoint else { return nil }
        if PairingInvitation.isDirectEndpoint(preferredEndpoint) && hasFingerprint { return preferredEndpoint }
        if PairingInvitation.isTailnetEndpoint(preferredEndpoint) && canUseEmbedded { return preferredEndpoint }
        return nil
    }
    var connectionTargets: [URL] {
        if let preferred = validPreferredEndpoint { return [preferred] }
        return availableEndpoints
    }

    init(endpoint: URL, token: String, fingerprint: String?, endpoints: [URL]? = nil,
         routeFingerprint: String? = nil, allowsEmbedded: Bool? = nil, enrollmentState: String? = nil,
         name: String? = nil, preferredEndpoint: URL? = nil, manualEndpoints: [URL]? = nil) {
        self.endpoint = endpoint; self.token = token; self.fingerprint = fingerprint
        self.endpoints = endpoints; self.routeFingerprint = routeFingerprint
        self.allowsEmbedded = allowsEmbedded
        self.enrollmentState = enrollmentState
        self.name = name
        self.preferredEndpoint = preferredEndpoint
        self.manualEndpoints = manualEndpoints?.isEmpty == true ? nil : manualEndpoints
    }

    func updatingRoutes(from invitation: PairingInvitation, selected endpoint: URL, enrollmentState: String? = nil) throws -> SavedConnection {
        guard invitation.endpoints.contains(endpoint) else { throw RemoteError.invitation }
        let newHasFingerprint = invitation.fingerprint != nil
        let newAllowsEmbedded = invitation.endpoints.contains(where: PairingInvitation.isTailnetEndpoint)
        let keptManual = (manualEndpoints ?? []).filter { candidate in
            !invitation.endpoints.contains(candidate) && (
                (PairingInvitation.isDirectEndpoint(candidate) && newHasFingerprint)
                || (PairingInvitation.isTailnetEndpoint(candidate) && newAllowsEmbedded)
            )
        }
        let keptPreferred = preferredEndpoint.flatMap { (invitation.endpoints.contains($0) || keptManual.contains($0)) ? $0 : nil }
        let updated = SavedConnection(endpoint: endpoint, token: token,
                                      fingerprint: endpoint.scheme == "https" ? invitation.fingerprint : nil,
                                      endpoints: invitation.isMultiRoute ? invitation.endpoints : nil,
                                      routeFingerprint: invitation.isMultiRoute ? invitation.fingerprint : nil,
                                      enrollmentState: enrollmentState, name: name, preferredEndpoint: keptPreferred,
                                      manualEndpoints: keptManual.isEmpty ? nil : keptManual)
        try updated.validate()
        return updated
    }

    func addingManualEndpoint(_ url: URL) -> SavedConnection? {
        guard !availableEndpoints.contains(url) else { return nil }
        let existing = validManualEndpoints
        guard existing.count < Self.maxManualEndpoints else { return nil }
        let allowed = (PairingInvitation.isDirectEndpoint(url) && hasFingerprint)
            || (PairingInvitation.isTailnetEndpoint(url) && canUseEmbedded)
        guard allowed else { return nil }
        var copy = self
        copy.manualEndpoints = existing + [url]
        return copy
    }

    func removingManualEndpoint(_ url: URL) -> SavedConnection {
        var copy = self
        let remaining = (manualEndpoints ?? []).filter { $0 != url }
        copy.manualEndpoints = remaining.isEmpty ? nil : remaining
        if copy.preferredEndpoint == url {
            copy.preferredEndpoint = nil
        }
        return copy
    }

    func validate() throws {
        _ = try DeviceCredential(token: token)
        guard fingerprint == nil ? PairingInvitation.isTailnetEndpoint(endpoint) :
                PairingInvitation.isDirectEndpoint(endpoint) && fingerprint?.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil else { throw RemoteError.credential }
        if let endpoints {
            guard (1...8).contains(endpoints.count), Set(endpoints).count == endpoints.count, endpoints.contains(endpoint),
                  endpoints.allSatisfy({ PairingInvitation.isDirectEndpoint($0) || PairingInvitation.isTailnetEndpoint($0) }),
                  routeFingerprint?.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil,
                  fingerprint == (endpoint.scheme == "https" ? routeFingerprint : nil) else { throw RemoteError.credential }
        } else if routeFingerprint != nil { throw RemoteError.credential }
        if let manualEndpoints {
            guard manualEndpoints.count <= Self.maxManualEndpoints, Set(manualEndpoints).count == manualEndpoints.count,
                  manualEndpoints.allSatisfy({ (PairingInvitation.isDirectEndpoint($0) && hasFingerprint) || (PairingInvitation.isTailnetEndpoint($0) && canUseEmbedded) }) else {
                throw RemoteError.credential
            }
        }
        if let preferredEndpoint,
           !((PairingInvitation.isDirectEndpoint(preferredEndpoint) && hasFingerprint) || (PairingInvitation.isTailnetEndpoint(preferredEndpoint) && canUseEmbedded)) {
            throw RemoteError.credential
        }
        if let enrollmentState, enrollmentState.range(of: "\\AWeQRemoteNetwork-Enrolled-[a-f0-9]{64}\\z", options: .regularExpression) == nil {
            throw RemoteError.credential
        }
    }
}

enum CredentialLoadError: Error, Equatable {
    case temporaryLock, corrupted
}

private struct LossySavedConnection: Decodable {
    let value: SavedConnection?

    init(from decoder: Decoder) {
        value = try? SavedConnection(from: decoder)
    }
}

private struct RawSavedComputers: Decodable {
    let computers: [LossySavedConnection]
    let selectedID: String?
}

struct SavedComputers: Codable {
    private(set) var computers: [SavedConnection] = []
    private(set) var selectedID: String?
    var selected: SavedConnection? { computers.first { $0.id == selectedID } }

    mutating func save(_ computer: SavedConnection, select: Bool) {
        if let index = computers.firstIndex(where: { $0.id == computer.id }) { computers[index] = computer }
        else { computers.append(computer) }
        if select || selectedID == nil { selectedID = computer.id }
    }

    mutating func select(_ id: String) {
        if computers.contains(where: { $0.id == id }) { selectedID = id }
    }

    mutating func removeSelected() {
        computers.removeAll { $0.id == selectedID }
        selectedID = computers.first?.id
    }

    func matching(_ invitation: PairingInvitation) -> SavedConnection? {
        guard let fingerprint = invitation.fingerprint else { return nil }
        let matches = computers.filter {
            fingerprint == ($0.routeFingerprint ?? $0.fingerprint)
        }
        return matches.first(where: { $0.id == selectedID }) ?? (matches.count == 1 ? matches.first : nil)
    }

    static func decode(_ data: Data, legacyEnrollmentState: String?) throws -> SavedComputers {
        let decoder = JSONDecoder()
        if let raw = try? decoder.decode(RawSavedComputers.self, from: data) {
            var seen = Set<String>()
            var valid: [SavedConnection] = []
            for item in raw.computers {
                guard let computer = item.value, (try? computer.validate()) != nil,
                      seen.insert(computer.id).inserted else { continue }
                valid.append(computer)
            }
            if !raw.computers.isEmpty && valid.isEmpty { throw RemoteError.credential }
            var catalog = Self()
            for computer in valid { catalog.save(computer, select: false) }
            if let selectedID = raw.selectedID, seen.contains(selectedID) {
                catalog.select(selectedID)
            } else {
                catalog.selectedID = valid.first?.id
            }
            return catalog
        }
        let legacy = try decoder.decode(SavedConnection.self, from: data)
        let migrated = SavedConnection(endpoint: legacy.endpoint, token: legacy.token, fingerprint: legacy.fingerprint,
            endpoints: legacy.endpoints, routeFingerprint: legacy.routeFingerprint, allowsEmbedded: legacy.allowsEmbedded,
            enrollmentState: legacyEnrollmentState)
        try migrated.validate()
        var catalog = Self()
        catalog.save(migrated, select: true)
        return catalog
    }

    private static var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "io.github.weqdevs.remote.connection", kSecAttrAccount as String: "computer"] }
    static func load(legacyEnrollmentState: String?) throws -> Self {
        switch loadStatus(legacyEnrollmentState: legacyEnrollmentState) {
        case .success(let catalog): return catalog
        case .failure: throw RemoteError.credential
        }
    }
    static func loadStatus(legacyEnrollmentState: String?) -> Result<Self, CredentialLoadError> {
        var query = query; query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return .success(Self()) }
        if status == errSecInteractionNotAllowed || status == errSecAuthFailed || status == errSecNotAvailable {
            return .failure(.temporaryLock)
        }
        guard status == errSecSuccess, let data = value as? Data else { return .failure(.corrupted) }
        do { return .success(try decode(data, legacyEnrollmentState: legacyEnrollmentState)) }
        catch { return .failure(.corrupted) }
    }
    func persist() throws {
        for computer in computers { try computer.validate() }
        let data = try JSONEncoder().encode(self)
        let status = SecItemUpdate(Self.query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var query = Self.query; query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw RemoteError.credential }
        } else if status != errSecSuccess { throw RemoteError.credential }
    }
    static func delete() {
        SecItemDelete(query as CFDictionary)
    }
}

struct RemoteConnectionRoutes: Decodable {
    let endpoints: [URL]
    let fingerprint: String

    func updatedEndpoints(active: URL, knownPin: String?, allowsEmbedded: Bool, preserveActiveInReported: Bool = true) -> [URL]? {
        guard knownPin == nil || knownPin == fingerprint,
              fingerprint.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil,
              endpoints.count <= 8, Set(endpoints).count == endpoints.count,
              endpoints.allSatisfy({ PairingInvitation.isDirectEndpoint($0) || PairingInvitation.isTailnetEndpoint($0) }),
              PairingInvitation.isDirectEndpoint(active) || PairingInvitation.isTailnetEndpoint(active) else { return nil }
        var routes = endpoints.filter { allowsEmbedded || $0.scheme == "https" }
        if (preserveActiveInReported || routes.isEmpty) && !routes.contains(active) {
            if routes.count == 8 { routes.removeLast() }
            routes.append(active)
        }
        return routes
    }
}

func remoteRouteCanRetry(_ error: Error) -> Bool {
    if case RemoteError.network = error { return true }
    if case RemoteError.enrollment = error { return true }
    if case RemoteError.certificate = error { return true }
    guard let url = error as? URLError else { return false }
    return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
            .dnsLookupFailed, .notConnectedToInternet, .cannotLoadFromNetwork].contains(url.code)
}

// 连接恢复时的探测方式：已配对设备直接读鉴权状态，结果当作本次连接的校验；
// 只有尚未批准的设备才用 hello 找可达路径。单入口无需预探测。
enum RemoteProbe: Equatable { case none, hello, status }

struct RemoteSelection {
    let api: RemoteAPI
    let status: ComputerStatus?
    let latencyMillis: Int?
}

func restoreProbe(for endpoints: [URL]?) -> RemoteProbe {
    (endpoints?.count ?? 0) > 1 ? .status : .none
}

func elapsedMillis(_ duration: Duration) -> Int {
    let parts = duration.components
    return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
}

// 整轮共用墙钟预算，包含入网、错峰及所有备用入口；超时取消探测，不关闭现有网页。
@MainActor
func withRemoteTimeout<T>(_ timeout: TimeInterval, discard: @escaping @MainActor (T) -> Void = { _ in }, operation: @escaping @MainActor () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { @MainActor in try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(timeout))
            throw URLError(.timedOut)
        }
        do {
            let result = try await group.next()!
            group.cancelAll()
            // 超时任务被取消不影响已取得的结果。
            while !group.isEmpty { if let extra = try? await group.next() { discard(extra) } }
            if Task.isCancelled { discard(result); throw CancellationError() }
            return result
        } catch {
            group.cancelAll()
            while !group.isEmpty { if let result = try? await group.next() { discard(result) } }
            throw error
        }
    }
}

// 各种连接方式同时启动；同类 HTTPS 备用地址错峰，内嵌地址共用一个 worker。
@MainActor
func selectRemoteRoute<T>(_ endpoints: [URL], discard: @escaping @MainActor (T) -> Void = { _ in }, connect: @escaping @MainActor (URL) async throws -> T) async throws -> (URL, T) {
    let direct = endpoints.filter { $0.scheme != "http" }
    let lan = direct.filter { $0.host?.hasPrefix("100.") != true }
    let system = direct.filter { $0.host?.hasPrefix("100.") == true }
    var workers = [lan, system].flatMap { routes in
        routes.enumerated().map { (delay: $0.offset * 150, routes: [$0.element]) }
    }
    let embedded = endpoints.filter { $0.scheme == "http" }
    if !embedded.isEmpty { workers.append((0, embedded)) }
    return try await withThrowingTaskGroup(of: Result<(URL, T), Error>.self) { group in
        defer { group.cancelAll() }
        for worker in workers {
            group.addTask { @MainActor in
                var failure: Error = RemoteError.network
                do {
                    if worker.delay > 0 { try await Task.sleep(for: .milliseconds(worker.delay)) }
                    for endpoint in worker.routes {
                        try Task.checkCancellation()
                        do { return .success((endpoint, try await connect(endpoint))) }
                        catch {
                            guard remoteRouteCanRetry(error) else { return .failure(error) }
                            failure = error
                        }
                    }
                    return .failure(failure)
                } catch { return .failure(error) }
            }
        }
        var failure: Error = RemoteError.network
        do {
            while let result = try await group.next() {
                if Task.isCancelled {
                    if case .success(let connection) = result { discard(connection.1) }
                    throw CancellationError()
                }
                switch result {
                case .success(let connection):
                    group.cancelAll()
                    while let pending = try await group.next() {
                        if case .success(let other) = pending { discard(other.1) }
                    }
                    if Task.isCancelled { discard(connection.1); throw CancellationError() }
                    return connection
                case .failure(let error):
                    guard remoteRouteCanRetry(error) else { throw error }
                    if case RemoteError.certificate = failure { continue }
                    failure = error
                }
            }
        } catch {
            group.cancelAll()
            while let pending = try await group.next() {
                if case .success(let other) = pending { discard(other.1) }
            }
            throw error
        }
        throw failure
    }
}

@MainActor
func waitForRemoteApproval(_ claim: PairClaim,
                          now: () -> Double = { Date().timeIntervalSince1970 * 1000 },
                          pause: () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
                          recover: () async throws -> Void,
                          read: () async throws -> PairApproval) async throws -> PairApproval {
    // 回前台可能已超过确认时限，但电脑在时限内保存的批准仍然有效。
    var firstCheck = true
    while firstCheck || now() < claim.expiresAt {
        firstCheck = false
        try Task.checkCancellation()
        do {
            let approval = try await read()
            guard approval.id == claim.id, approval.scope == "web:access" else { throw RemoteError.response }
            if approval.approved { return approval }
        } catch {
            if case RemoteError.unauthorized = error, now() >= claim.expiresAt { throw RemoteError.expired }
            guard remoteRouteCanRetry(error) else { throw error }
            guard now() < claim.expiresAt else { throw RemoteError.expired }
            do { try await recover() }
            catch { guard remoteRouteCanRetry(error) else { throw error } }
        }
        guard now() < claim.expiresAt else { throw RemoteError.expired }
        try await pause()
    }
    throw RemoteError.expired
}

struct RemoteHello: Decodable {
    let product: String
    let `protocol`: Int
    func validate() throws {
        guard product == "WeQ Remote", self.protocol == 1 else { throw RemoteError.response }
    }
}

struct PairClaim: Decodable {
    let id: UUID
    let code: String
    let expiresAt: Double
}

struct PairApproval: Decodable {
    let id: UUID
    let approved: Bool
    let scope: String
}

struct ComputerStatus: Decodable {
    let product: String
    let `protocol`: Int
    let scope: String
    let online: Bool
    let webRelease: String?
    let webAccountEntry: Bool
    let themeAccent: String?
    let connectionRoutes: RemoteConnectionRoutes?

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        product = try fields.decode(String.self, forKey: .product)
        self.protocol = try fields.decode(Int.self, forKey: .protocol)
        scope = try fields.decode(String.self, forKey: .scope)
        online = try fields.decode(Bool.self, forKey: .online)
        webRelease = try fields.decodeIfPresent(String.self, forKey: .webRelease)
        webAccountEntry = (try? fields.decode(Bool.self, forKey: .webAccountEntry)) == true
        let accent = try? fields.decode(String.self, forKey: .themeAccent)
        themeAccent = accent == "" ? "" : RemoteThemeAccent.normalized(accent)
        connectionRoutes = try? fields.decode(RemoteConnectionRoutes.self, forKey: .connectionRoutes)
    }

    private enum CodingKeys: String, CodingKey { case product, `protocol`, scope, online, webRelease, webAccountEntry, themeAccent, connectionRoutes }

    func validate() throws {
        guard product == "WeQ Remote", self.protocol == 1, scope == "status:read", online else { throw RemoteError.response }
    }
}

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let endpoint: URL?
    let fingerprint: String?
    private let trustLock = NSLock()
    private var rejectedTrust = false
    var certificateRejected: Bool { trustLock.withLock { rejectedTrust } }
    init(endpoint: URL? = nil, fingerprint: String? = nil) { self.endpoint = endpoint; self.fingerprint = fingerprint }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard fingerprint != nil else { completionHandler(.performDefaultHandling, nil); return }
        if let credential = pinnedCredential(challenge, endpoint: endpoint, fingerprint: fingerprint) { completionHandler(.useCredential, credential) }
        else {
            trustLock.withLock { rejectedTrust = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum RemoteWebPolicy {
    static func qqImage(_ raw: String) -> URL? {
        guard raw.utf8.count <= 8192, let value = URLComponents(string: raw),
              value.scheme == "https", value.port == nil, value.fragment == nil,
              value.user == nil, value.password == nil, let host = value.host,
              let url = value.url else { return nil }
        let query = value.queryItems ?? []
        func field(_ name: String) -> String? {
            let matches = query.filter { $0.name == name }
            return matches.count == 1 ? matches.first?.value : nil
        }
        if ["thirdqq.qlogo.cn", "q.qlogo.cn", "q1.qlogo.cn", "q2.qlogo.cn"].contains(host),
           value.percentEncodedPath == "/g", query.count == 3,
           ["qq", "sdk"].contains(field("b") ?? ""),
           field("nk")?.range(of: "^[0-9]{1,20}$", options: .regularExpression) != nil,
           field("s")?.range(of: "^[0-9]{1,4}$", options: .regularExpression) != nil { return url }
        if host == "p.qlogo.cn", query.isEmpty,
           value.percentEncodedPath.range(of: "^/gh/[0-9]{1,20}/[0-9]{1,20}/[0-9]{1,4}$", options: .regularExpression) != nil { return url }
        if host == "tianquan.gtimg.cn", value.percentEncodedQuery == nil,
           value.percentEncodedPath.range(of: "^/(?:card|faceAddon)/item/(?!0+/)[0-9a-fA-F]{1,32}/[a-zA-Z0-9_-]+\\.(?:png|apng|jpe?g|gif|webp)$", options: .regularExpression) != nil { return url }
        if host == "multimedia.nt.qq.com.cn", value.percentEncodedPath == "/download", query.count == 4,
           ["1406", "1407"].contains(field("appid") ?? ""), ["198", "720"].contains(field("spec") ?? ""),
           let token = field("fileid"), !token.isEmpty, let rkey = field("rkey"), !rkey.isEmpty { return url }
        return nil
    }

    static func sameOrigin(_ url: URL, endpoint: URL) -> Bool {
        func port(_ value: URL) -> Int { value.port ?? (value.scheme == "https" ? 443 : 80) }
        return url.scheme == endpoint.scheme && url.host == endpoint.host && port(url) == port(endpoint)
            && url.user == nil && url.password == nil
    }
    static func resource(_ url: URL, endpoint: URL) -> Bool {
        if sameOrigin(url, endpoint: endpoint) { return true }
        guard url.scheme == "blob", let nested = URL(string: String(url.absoluteString.dropFirst(5))) else { return false }
        return sameOrigin(nested, endpoint: endpoint)
    }
    static func inlineDocument(_ url: URL, endpoint: URL, mainFrameSource: URL?, targetsSubframe: Bool) -> Bool {
        guard targetsSubframe, url.absoluteString == "about:srcdoc", let mainFrameSource else { return false }
        return sameOrigin(mainFrameSource, endpoint: endpoint)
    }
    static func external(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil,
              ["https", "http", "mailto", "tel", "tencent", "mqqapi"].contains(url.scheme?.lowercased() ?? "") else { return false }
        return !["https", "http"].contains(url.scheme?.lowercased() ?? "") || url.host != nil
    }
}

func pinnedCredential(_ challenge: URLAuthenticationChallenge, endpoint: URL?, fingerprint: String?) -> URLCredential? {
    guard let endpoint, let fingerprint, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
          challenge.protectionSpace.host == endpoint.host, challenge.protectionSpace.port == endpoint.port,
          let trust = challenge.protectionSpace.serverTrust,
          let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let certificate = certificates.first else { return nil }
    let digest = SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
    return digest == fingerprint ? URLCredential(trust: trust) : nil
}

struct RemoteDeviceInfo: Encodable {
    let platform: String
    let model: String
    let osVersion: String
    let appVersion: String
    let appBuild: String

    var header: String? { (try? JSONEncoder().encode(self))?.base64EncodedString() }
}

final class BoundedHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private let range: Bool
    private let taskDelegate: URLSessionTaskDelegate?
    private let validateResponse: (@Sendable (URLResponse) -> Bool)?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var response: URLResponse?
    private var data = Data()

    private init(limit: Int, range: Bool, taskDelegate: URLSessionTaskDelegate?,
                 validateResponse: (@Sendable (URLResponse) -> Bool)?) {
        self.limit = limit
        self.range = range
        self.taskDelegate = taskDelegate
        self.validateResponse = validateResponse
    }

    static func read(session: URLSession, request: URLRequest, limit: Int, range: Bool = false,
                     delegate: URLSessionTaskDelegate? = nil,
                     validateResponse: (@Sendable (URLResponse) -> Bool)? = nil) async throws -> (Data, URLResponse) {
        let transfer = BoundedHTTPTransfer(limit: limit, range: range, taskDelegate: delegate, validateResponse: validateResponse)
        let task = session.dataTask(with: request)
        task.delegate = transfer
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(task: task, continuation: continuation)
            }
        } onCancel: {
            transfer.finish(.failure(CancellationError()), cancel: task)
        }
    }

    private func start(task: URLSessionDataTask, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        let cancelled = lock.withLock { () -> Bool in
            if Task.isCancelled { return true }
            self.continuation = continuation
            return false
        }
        if cancelled {
            continuation.resume(throwing: CancellationError())
            task.cancel()
        } else {
            task.resume()
        }
    }

    private func finish(_ result: Result<(Data, URLResponse), Error>, cancel task: URLSessionTask? = nil) {
        let pending = lock.withLock { () -> CheckedContinuation<(Data, URLResponse), Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        if let task { task.cancel() }
        pending?.resume(with: result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let taskDelegate, let handler = taskDelegate.urlSession(_:task:didReceive:completionHandler:) {
            handler(session, task, challenge, completionHandler)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let taskDelegate, let handler = taskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:) {
            handler(session, task, response, request, completionHandler)
        } else {
            completionHandler(request)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let validateResponse, !validateResponse(response) {
            finish(.failure(RemoteError.response))
            completionHandler(.cancel)
            return
        }
        if !range, response.expectedContentLength > Int64(limit) {
            finish(.failure(RemoteError.response))
            completionHandler(.cancel)
            return
        }
        let active = lock.withLock { () -> Bool in
            guard continuation != nil else { return false }
            self.response = response
            if response.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(response.expectedContentLength), limit))
            }
            return true
        }
        completionHandler(active ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        enum Action { case keep, done(Data, URLResponse), overflow }
        let action = lock.withLock { () -> Action in
            guard continuation != nil else { return .keep }
            if range {
                let remaining = limit - data.count
                if remaining > 0 {
                    data.append(chunk.count <= remaining ? chunk : chunk.prefix(remaining))
                }
                if data.count >= limit, let response {
                    return .done(data, response)
                }
                return .keep
            }
            if data.count + chunk.count > limit {
                return .overflow
            }
            data.append(chunk)
            return .keep
        }
        switch action {
        case .keep: break
        case .done(let bytes, let response): finish(.success((bytes, response)), cancel: dataTask)
        case .overflow: finish(.failure(RemoteError.response), cancel: dataTask)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let snapshot = lock.withLock { (data, response) }
        if let error {
            finish(.failure(error))
        } else if let response = snapshot.1 {
            finish(.success((snapshot.0, response)))
        } else {
            finish(.failure(RemoteError.response))
        }
    }
}

struct RemoteAPI {
    let endpoint: URL
    let session: URLSession
    var deviceInfo: RemoteDeviceInfo? = nil
    var embeddedAPI: URL? = nil

    func request<T: Decodable>(_ path: String, method: String = "GET", token: String? = nil,
                               body: [String: String]? = nil, timeout: TimeInterval = 12) async throws -> T {
        var request = URLRequest(url: (embeddedAPI ?? endpoint).appendingPathComponent(path))
        if embeddedAPI != nil { request.setValue(endpoint.absoluteString, forHTTPHeaderField: "X-WeQ-Tailnet-Endpoint") }
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let header = deviceInfo?.header { request.setValue(header, forHTTPHeaderField: "X-WeQ-Device") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let delegate = session.delegate as? URLSessionTaskDelegate
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await BoundedHTTPTransfer.read(session: session, request: request, limit: 65536, delegate: delegate)
        } catch {
            if !Task.isCancelled, (delegate as? NoRedirectDelegate)?.certificateRejected == true {
                throw RemoteError.certificate
            }
            throw error
        }
        guard let response = response as? HTTPURLResponse else { throw RemoteError.response }
        if embeddedAPI != nil, response.value(forHTTPHeaderField: "X-WeQ-Local-Transport-Error") == "1" {
            throw RemoteError.network
        }
        if response.statusCode == 401 { throw RemoteError.unauthorized }
        guard (200..<300).contains(response.statusCode) else { throw RemoteError.http(response.statusCode) }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
