import XCTest
@testable import WeQRemote

final class LanDiscoveryTests: XCTestCase {
    func testDiscoveryIDMatchesCanonicalDerivation() {
        let fingerprint = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        guard let id = LanDiscovery.discoveryID(for: fingerprint) else {
            return XCTFail("expected valid discovery id")
        }
        XCTAssertEqual(id.count, 16)
        XCTAssertEqual(LanDiscovery.discoveryID(for: fingerprint.uppercased()), id)
        XCTAssertNil(LanDiscovery.discoveryID(for: "short"))
        XCTAssertNil(LanDiscovery.discoveryID(for: String(repeating: "g", count: 64)))
    }

    func testTXTRecordMatching() {
        let expected = "0123456789abcdef"
        XCTAssertTrue(LanDiscovery.matchesRecord(expectedID: expected, txtRecord: ["v": "1", "id": expected]))
        XCTAssertTrue(LanDiscovery.matchesRecord(expectedID: expected, txtRecord: ["V": "1", "ID": expected.uppercased()]))
        XCTAssertFalse(LanDiscovery.matchesRecord(expectedID: expected, txtRecord: ["v": "2", "id": expected]))
        XCTAssertFalse(LanDiscovery.matchesRecord(expectedID: expected, txtRecord: ["v": "1", "id": "fedcba9876543210"]))
        XCTAssertFalse(LanDiscovery.matchesRecord(expectedID: expected, txtRecord: ["v": "1"]))
    }

    func testNormalizeDiscoveredEndpointRestrictsToRFC1918IPv4() {
        XCTAssertEqual(
            LanDiscovery.normalizeDiscoveredEndpoint(host: "192.168.1.25", port: 7691)?.absoluteString,
            "https://192.168.1.25:7691"
        )
        XCTAssertEqual(
            LanDiscovery.normalizeDiscoveredEndpoint(host: "10.0.0.8", port: 8443)?.absoluteString,
            "https://10.0.0.8:8443"
        )
        XCTAssertEqual(
            LanDiscovery.normalizeDiscoveredEndpoint(host: "172.16.4.2", port: 7691)?.absoluteString,
            "https://172.16.4.2:7691"
        )
        for rejected in ["100.64.0.10", "127.0.0.1", "8.8.8.8", "172.32.0.1", "::1", "weq.local"] {
            XCTAssertNil(LanDiscovery.normalizeDiscoveredEndpoint(host: rejected, port: 7691), "should reject \(rejected)")
        }
        XCTAssertNil(LanDiscovery.normalizeDiscoveredEndpoint(host: "192.168.1.25", port: 0))
    }

    func testFilterNewCandidatesDeduplicatesAndExcludesExisting() {
        let a = URL(string: "https://192.168.1.8:7691")!
        let b = URL(string: "https://192.168.1.9:7691")!
        let c = URL(string: "https://10.0.0.5:7691")!
        XCTAssertEqual(LanDiscovery.filterNewCandidates([a, b, b, c], excluding: [a]), [b, c])
    }

    func testFilterNewCandidatesPreservesOrderAndCapsAtMaxCandidates() {
        let existing = [URL(string: "https://192.168.1.1:7691")!, URL(string: "https://192.168.1.2:7691")!]
        var discovered: [URL] = [existing[0], existing[1]]
        let fresh: [URL] = (10..<22).map { URL(string: "https://192.168.1.\($0):7691")! }
        discovered.append(fresh[0])
        discovered.append(fresh[0]) // duplicate should not consume cap slot
        discovered.append(contentsOf: fresh.dropFirst())

        let filtered = LanDiscovery.filterNewCandidates(discovered, excluding: existing)
        XCTAssertEqual(filtered.count, LanDiscovery.maxCandidates)
        XCTAssertEqual(filtered, Array(fresh.prefix(LanDiscovery.maxCandidates)))
        XCTAssertEqual(LanDiscovery.filterNewCandidates(fresh, excluding: [], limit: 3), Array(fresh.prefix(3)))
        XCTAssertEqual(LanDiscovery.filterNewCandidates(fresh, excluding: [], limit: 0), [])
    }

    func testResolveInterfaceIndicesDeduplicatesSortsAndFallsBack() {
        // Explicit endpoint interface takes precedence.
        XCTAssertEqual(
            LanDiscovery.resolveInterfaceIndices(endpointInterfaceIndex: 7, resultInterfaceIndices: [12, 4]),
            [7]
        )
        // Nil endpoint interface falls back to deduplicated, sorted result interfaces (ignoring 0/any).
        XCTAssertEqual(
            LanDiscovery.resolveInterfaceIndices(endpointInterfaceIndex: nil, resultInterfaceIndices: [12, 0, 5, 12, 3]),
            [3, 5, 12]
        )
        // Endpoint interface 0 (any) also inspects result interfaces.
        XCTAssertEqual(
            LanDiscovery.resolveInterfaceIndices(endpointInterfaceIndex: 0, resultInterfaceIndices: [9, 2]),
            [2, 9]
        )
        // Both empty falls back to anyInterfaceIndex.
        XCTAssertEqual(
            LanDiscovery.resolveInterfaceIndices(endpointInterfaceIndex: nil, resultInterfaceIndices: []),
            [0]
        )
        XCTAssertEqual(
            LanDiscovery.resolveInterfaceIndices(endpointInterfaceIndex: nil, resultInterfaceIndices: [0], anyInterfaceIndex: 0),
            [0]
        )
    }

    func testLanDiscoveryResultConstants() {
        XCTAssertEqual(LanDiscoveryResult.empty, LanDiscoveryResult(urls: [], permissionDenied: false))
        XCTAssertEqual(LanDiscoveryResult.denied, LanDiscoveryResult(urls: [], permissionDenied: true))
    }
}
