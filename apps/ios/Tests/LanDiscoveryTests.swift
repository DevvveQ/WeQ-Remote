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
}
