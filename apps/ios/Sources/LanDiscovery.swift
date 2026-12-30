import CryptoKit
import Foundation

/// 局域网 mDNS 发现结果：携带去重后的私网候选地址与本地网络权限被拒标记。
struct LanDiscoveryResult: Equatable, Sendable {
    let urls: [URL]
    let permissionDenied: Bool

    static let empty = LanDiscoveryResult(urls: [], permissionDenied: false)
    static let denied = LanDiscoveryResult(urls: [], permissionDenied: true)
}

/// 局域网 mDNS / DNS-SD 服务发现的纯协议匹配与私网地址过滤。
/// 与电脑端 WeQ 及 Android 客户端共用相同的服务类型、TXT 标识派生与地址白名单。
enum LanDiscovery {
    static let serviceType = "_weq-remote._tcp"
    static let protocolVersion = "1"
    static let defaultTimeout: TimeInterval = 3.0
    static let maxCandidates = 8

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

    static func filterNewCandidates(_ discovered: [URL], excluding existing: [URL], limit: Int = maxCandidates) -> [URL] {
        guard limit > 0 else { return [] }
        var seen = Set(existing)
        var result: [URL] = []
        result.reserveCapacity(min(discovered.count, limit))
        for url in discovered where seen.insert(url).inserted {
            result.append(url)
            if result.count == limit { break }
        }
        return result
    }

    /// 规范化服务解析所用的网卡索引：优先使用端点自带网卡，否则去重排序结果集合中的网卡，
    /// 均为空时回退到 `anyInterfaceIndex`（`kDNSServiceInterfaceIndexAny`）。
    static func resolveInterfaceIndices(
        endpointInterfaceIndex: UInt32?,
        resultInterfaceIndices: [UInt32],
        anyInterfaceIndex: UInt32 = 0
    ) -> [UInt32] {
        if let endpointInterfaceIndex, endpointInterfaceIndex != anyInterfaceIndex {
            return [endpointInterfaceIndex]
        }
        let unique = Set(resultInterfaceIndices.filter { $0 != anyInterfaceIndex })
        if !unique.isEmpty {
            return unique.sorted()
        }
        return [anyInterfaceIndex]
    }
}
