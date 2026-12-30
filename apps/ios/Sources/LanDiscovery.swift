import CryptoKit
import Foundation

/// 局域网 mDNS / DNS-SD 服务发现的纯协议匹配与私网地址过滤。
/// 与电脑端 WeQ 及 Android 客户端共用相同的服务类型、TXT 标识派生与地址白名单。
enum LanDiscovery {
    static let serviceType = "_weq-remote._tcp"
    static let protocolVersion = "1"
    static let defaultTimeout: TimeInterval = 3.0

    static func discoveryID(for fingerprint: String) -> String? {
        let normalized = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.range(of: "\\A[a-f0-9]{64}\\z", options: .regularExpression) != nil else {
            return nil
        }
        let digest = SHA256.hash(data: Data("weq-remote-mdns:\(normalized)".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func matchesRecord(expectedID: String, txtRecord: [String: String]) -> Bool {
        guard !expectedID.isEmpty else { return false }
        var version: String?
        var id: String?
        for (key, value) in txtRecord {
            switch key.lowercased() {
            case "v": version = value.trimmingCharacters(in: .whitespacesAndNewlines)
            case "id": id = value.trimmingCharacters(in: .whitespacesAndNewlines)
            default: break
            }
        }
        return version == protocolVersion && id?.lowercased() == expectedID.lowercased()
    }

    /// 仅接受 RFC 1918 私网 IPv4 与有效端口，排除环回、CGNAT、公网与 IPv6。
    static func normalizeDiscoveredEndpoint(host: String, port: UInt16) -> URL? {
        guard port >= 1 else { return nil }
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard let value = Int(part), String(value) == part, (0...255).contains(value) else {
                return nil
            }
            octets.append(value)
        }
        let isPrivate = octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
        guard isPrivate else { return nil }
        return URL(string: "https://\(trimmed):\(port)")
    }

    static func filterNewCandidates(_ discovered: [URL], excluding existing: [URL]) -> [URL] {
        var seen = Set(existing)
        var result: [URL] = []
        for url in discovered where seen.insert(url).inserted {
            result.append(url)
        }
        return result
    }
}
