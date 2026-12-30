import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import WeQRemote

final class RemoteProtocolTests: XCTestCase {
    func testQqImageRequestOnlyAcceptsPublicAvatarsAndChatThumbnails() {
        let thumb = "https://multimedia.nt.qq.com.cn/download?appid=1406&fileid=fixture&spec=198&rkey=fixture"
        XCTAssertNotNil(RemoteWebPolicy.qqImage(thumb))
        XCTAssertNotNil(RemoteWebPolicy.qqImage("https://thirdqq.qlogo.cn/g?b=sdk&s=100&nk=123"))
        XCTAssertNotNil(RemoteWebPolicy.qqImage("https://p.qlogo.cn/gh/123/123/100"))
        for value in [thumb + "&spec=198", thumb + "&cookie=fixture",
                      thumb.replacingOccurrences(of: "spec=198", with: "spec=0"),
                      thumb.replacingOccurrences(of: "qq.com.cn/", with: "qq.com.cn.example/"),
                      thumb.replacingOccurrences(of: "https:", with: "http:"),
                      "https://x@p.qlogo.cn/gh/123/123/100", "https://q.qlogo.cn/g?b=qq&s=100&ek=123"] {
            XCTAssertNil(RemoteWebPolicy.qqImage(value))
        }
    }

    func testQqImageRequestAcceptsOnlyKnownPublicDressImageRoutes() {
        let host = "https://tianquan.gtimg.cn"
        XCTAssertNotNil(RemoteWebPolicy.qqImage(host + "/card/item/123/new1.jpg"))
        XCTAssertNotNil(RemoteWebPolicy.qqImage(host + "/faceAddon/item/b845ebfaa6ee06ca/newPreview2.png"))
        for path in ["/card/item/0/new1.png", "/card/item/123/new1.mp4", "/card/item/123/new1.png?token=fixture",
                     "/card/item/123/new1.svg", "/faceAddon/item/123/other.zip", "/screen/item/123/new1.png"] {
            XCTAssertNil(RemoteWebPolicy.qqImage(host + path))
        }
    }

    func testDeviceInfoTravelsOnExistingRequestsWithoutChangingBody() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeviceInfoURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let info = RemoteDeviceInfo(platform: "ios", model: "iPhone17,1", osVersion: "26.1", appVersion: "1.0.0b3", appBuild: "11")
        let api = RemoteAPI(endpoint: URL(string: "https://192.168.1.8:7691")!, session: session, deviceInfo: info)
        let status: ComputerStatus = try await api.request("v1/status", token: String(repeating: "a", count: 64))
        try status.validate()
        let request = try XCTUnwrap(DeviceInfoURLProtocol.captured)
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + String(repeating: "a", count: 64))
        let encoded = try XCTUnwrap(request.value(forHTTPHeaderField: "X-WeQ-Device"))
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: String])
        XCTAssertEqual(decoded, ["platform": "ios", "model": "iPhone17,1", "osVersion": "26.1", "appVersion": "1.0.0b3", "appBuild": "11"])
    }
    func testWebResourcesAreBoundToExactOriginIncludingBlobURLs() {
        let endpoint = URL(string: "https://192.168.1.8:7691")!
        for value in ["https://192.168.1.8:7691/_download/id", "blob:https://192.168.1.8:7691/id"] {
            XCTAssertTrue(RemoteWebPolicy.resource(URL(string: value)!, endpoint: endpoint))
        }
        for value in ["http://192.168.1.8:7691/file", "https://192.168.1.8:7692/file", "https://secret@192.168.1.8:7691/file", "blob:https://192.168.1.8:76910/id", "data:text/html,test", "file:///private/file"] {
            XCTAssertFalse(RemoteWebPolicy.resource(URL(string: value)!, endpoint: endpoint))
        }
        XCTAssertTrue(RemoteWebPolicy.sameOrigin(URL(string: "https://example.com:443/path")!, endpoint: URL(string: "https://example.com")!))
    }

    func testInlineDocumentCanOnlyLoadInASubframeFromTheWeQMainPage() {
        let endpoint = URL(string: "http://127.0.0.1:7691")!
        let workspace = endpoint.appendingPathComponent("workspace")
        let inline = URL(string: "about:srcdoc")!
        XCTAssertTrue(RemoteWebPolicy.inlineDocument(inline, endpoint: endpoint, mainFrameSource: workspace, targetsSubframe: true))
        XCTAssertFalse(RemoteWebPolicy.inlineDocument(inline, endpoint: endpoint, mainFrameSource: workspace, targetsSubframe: false))
        XCTAssertFalse(RemoteWebPolicy.inlineDocument(inline, endpoint: endpoint, mainFrameSource: nil, targetsSubframe: true))
        XCTAssertFalse(RemoteWebPolicy.inlineDocument(inline, endpoint: endpoint, mainFrameSource: URL(string: "http://127.0.0.1:7692"), targetsSubframe: true))
        for value in ["about:blank", "about:srcdoc?other", "data:text/html,test", "https://example.com/mail"] {
            XCTAssertFalse(RemoteWebPolicy.inlineDocument(URL(string: value)!, endpoint: endpoint, mainFrameSource: workspace, targetsSubframe: true))
        }
    }

    func testExternalWebLinksDoNotAllowExecutableSchemesOrCredentials() {
        for value in ["https://example.com", "mailto:test@example.com", "mqqapi://example"] {
            XCTAssertTrue(RemoteWebPolicy.external(URL(string: value)!))
        }
        for value in ["javascript:alert(1)", "data:text/html,test", "file:///private/file", "https://secret@example.com", "intent://host"] {
            XCTAssertFalse(RemoteWebPolicy.external(URL(string: value)!))
        }
    }
    private func link(endpoint: String = "http://100.64.0.10:7691", extra: String = "") -> String {
        "weq-remote://pair?v=1&endpoint=\(endpoint.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)&invitation=\(String(repeating: "a", count: 64))\(extra)"
    }

    func testAcceptsDesktopInvitation() throws {
        let invitation = try PairingInvitation(link())
        XCTAssertEqual(invitation.endpoint.host, "100.64.0.10")
        XCTAssertEqual(invitation.secret.count, 64)
    }

    func testSavedConnectionKeepsRequestURLAfterRelaunch() throws {
        for origin in ["http://100.64.0.10:7691", "https://192.168.1.8:7691"] {
            let saved = SavedConnection(endpoint: URL(string: origin)!, token: String(repeating: "a", count: 64), fingerprint: origin.hasPrefix("https") ? String(repeating: "f", count: 64) : nil)
            let restored = try JSONDecoder().decode(SavedConnection.self, from: JSONEncoder().encode(saved))
            XCTAssertEqual(restored.endpoint.absoluteString, origin)
            XCTAssertEqual(restored.endpoint.appendingPathComponent("v1/status").absoluteString, origin + "/v1/status")
            XCTAssertEqual(restored.fingerprint, saved.fingerprint)
            XCTAssertEqual(try DeviceCredential(token: restored.token).hash, try DeviceCredential(token: saved.token).hash)
        }
    }

    func testDirectInvitationPinsPrivateEndpoint() throws {
        let pin = String(repeating: "f", count: 64)
        let direct = link(endpoint: "https://192.168.1.8:7691").replacingOccurrences(of: "v=1", with: "v=3") + "&fingerprint=\(pin)"
        XCTAssertEqual(try PairingInvitation(direct).fingerprint, pin)
        for host in ["10.0.0.2", "172.16.1.2", "100.64.0.9"] {
            XCTAssertNoThrow(try PairingInvitation(direct.replacingOccurrences(of: "192.168.1.8", with: host)))
        }
        for invalid in [direct.replacingOccurrences(of: "https:", with: "http:"), direct.replacingOccurrences(of: pin, with: "bad"), direct.replacingOccurrences(of: "192.168.1.8", with: "8.8.8.8"), direct.replacingOccurrences(of: "192.168.1.8", with: "127.0.0.1"), direct + "&fingerprint=\(pin)"] { XCTAssertThrowsError(try PairingInvitation(invalid)) }
    }

    func testEnrollmentInvitation() throws {
        let key = "tskey-auth-" + String(repeating: "k", count: 40)
        let expiry = String(Int(Date().timeIntervalSince1970 * 1000) + 120000)
        let bootstrap = link().replacingOccurrences(of: "v=1", with: "v=2") + "&authKey=\(key)&expiresAt=\(expiry)"
        let invitation = try PairingInvitation(bootstrap)
        XCTAssertEqual(invitation.authKey, key)
        XCTAssertEqual(invitation.expiresAt, Double(expiry))
        for invalid in [bootstrap.replacingOccurrences(of: key, with: "tskey-api-invalid"),
                        bootstrap.replacingOccurrences(of: "v=2", with: "v=1"),
                        bootstrap + "&authKey=\(key)",
                        bootstrap.replacingOccurrences(of: expiry, with: "1000000000000"),
                        bootstrap.replacingOccurrences(of: expiry, with: "9999999999999"),
                        bootstrap.replacingOccurrences(of: "&authKey=\(key)", with: "&control=https://evil.invalid"),
                        bootstrap.replacingOccurrences(of: key, with: key + "%0A")] {
            XCTAssertThrowsError(try PairingInvitation(invalid))
        }
    }

    func testMultiRouteInvitation() throws {
        let pin = String(repeating: "f", count: 64)
        let multi = link(endpoint: "https://192.168.1.8:7691").replacingOccurrences(of: "v=1", with: "v=4") + "&fingerprint=\(pin)&endpoint=http://100.64.0.10:7691&endpoint=https://100.64.0.10:7692"
        XCTAssertEqual(try PairingInvitation(multi).endpoints.map(\.host), ["192.168.1.8", "100.64.0.10", "100.64.0.10"])
        let keyed = multi + "&authKey=tskey-auth-\(String(repeating: "k", count: 40))&expiresAt=\(Int(Date().timeIntervalSince1970 * 1000) + 120000)"
        XCTAssertNotNil(try PairingInvitation(keyed).authKey)
        for invalid in [multi + "&endpoint=https://192.168.1.8:7691", multi.replacingOccurrences(of: "100.64.0.10", with: "8.8.8.8"), multi.replacingOccurrences(of: "v=4", with: "v=3"), multi + "&unknown=x", multi + "&v=4"] {
            XCTAssertThrowsError(try PairingInvitation(invalid))
        }
    }

    func testSavedRoutesKeepAllEntrancesButNotEnrollmentKey() throws {
        let lan = URL(string: "https://192.168.1.8:7691")!, tailnet = URL(string: "http://100.64.0.10:7691")!
        let pin = String(repeating: "f", count: 64)
        let saved = SavedConnection(endpoint: tailnet, token: String(repeating: "a", count: 64), fingerprint: nil, endpoints: [lan, tailnet], routeFingerprint: pin)
        let restored = try JSONDecoder().decode(SavedConnection.self, from: JSONEncoder().encode(saved))
        try restored.validate()
        XCTAssertEqual(restored.endpoints, [lan, tailnet])
        XCTAssertEqual(restored.routeFingerprint, pin)
        XCTAssertThrowsError(try SavedConnection(endpoint: tailnet, token: saved.token, fingerprint: nil, endpoints: [lan], routeFingerprint: pin).validate())
    }

    func testComputerCatalogMigratesLegacyGrantAndIsolatesChanges() throws {
        let endpoint = URL(string: "https://192.168.1.8:7691")!
        let legacy = SavedConnection(endpoint: endpoint, token: String(repeating: "a", count: 64), fingerprint: String(repeating: "c", count: 64))
        let firstState = "WeQRemoteNetwork-Enrolled-" + String(repeating: "e", count: 64)
        let secondState = "WeQRemoteNetwork-Enrolled-" + String(repeating: "f", count: 64)
        let other = SavedConnection(endpoint: endpoint, token: String(repeating: "b", count: 64), fingerprint: String(repeating: "d", count: 64),
                                    enrollmentState: secondState, name: "另一台电脑")
        var catalog = try SavedComputers.decode(JSONEncoder().encode(legacy), legacyEnrollmentState: firstState)
        XCTAssertEqual(catalog.selected?.token, legacy.token)
        XCTAssertEqual(catalog.selected?.enrollmentState, firstState)
        catalog.save(other, select: true)
        let link = try PairingInvitation("weq-remote://pair?v=3&endpoint=\(endpoint)&invitation=\(other.token)&fingerprint=\(legacy.fingerprint!)")
        XCTAssertEqual(catalog.matching(link)?.token, legacy.token, "相同局域网地址不能覆盖不同授权")
        let tailnet = try PairingInvitation("weq-remote://pair?v=1&endpoint=http://100.64.0.10:7691&invitation=\(other.token)")
        XCTAssertNil(catalog.matching(tailnet))
        let updated = try catalog.matching(link)!.updatingRoutes(from: link, selected: endpoint, enrollmentState: firstState)
        catalog.save(updated, select: false)
        catalog = try SavedComputers.decode(JSONEncoder().encode(catalog), legacyEnrollmentState: nil)
        XCTAssertEqual(catalog.selected?.token, other.token)
        XCTAssertEqual(catalog.selected?.enrollmentState, secondState)
        XCTAssertEqual(catalog.selected?.label, "另一台电脑")
        catalog.select(legacy.id)
        catalog.removeSelected()
        XCTAssertEqual(catalog.computers.map(\.token), [other.token])
        XCTAssertEqual(catalog.selected?.token, other.token)
    }

    func testComputerCatalogToleratesSingleCorruptEntryWithoutLockingOutValidComputers() throws {
        let validToken = String(repeating: "a", count: 64)
        let pin = String(repeating: "f", count: 64)
        let raw = Data("""
        {
          "computers": [
            {"endpoint": "https://192.168.1.8:7691", "token": "\(validToken)", "fingerprint": "\(pin)"},
            {"endpoint": "https://8.8.8.8:7691", "token": "bad-token", "fingerprint": "bad"}
          ],
          "selectedID": "bad-token"
        }
        """.utf8)
        let catalog = try SavedComputers.decode(raw, legacyEnrollmentState: nil)
        XCTAssertEqual(catalog.computers.map(\.token), [validToken])
        XCTAssertEqual(catalog.selected?.token, validToken)
    }

    func testEnrollmentInvitationToleratesModerateClockSkew() throws {
        let key = "tskey-auth-" + String(repeating: "k", count: 40)
        let now = Int(Date().timeIntervalSince1970 * 1000)
        for offset in [-120_000, 300_000] {
            let bootstrap = link().replacingOccurrences(of: "v=1", with: "v=2") + "&authKey=\(key)&expiresAt=\(now + offset)"
            XCTAssertEqual(try PairingInvitation(bootstrap).authKey, key)
        }
    }

    func testBoundedTransferReadsChunksAndStopsAtRangeLimit() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BoundedPayloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        BoundedPayloadURLProtocol.payload = Data(repeating: 0x41, count: 4096)
        let request = URLRequest(url: URL(string: "https://example.invalid/sample")!)
        let (partial, _) = try await BoundedHTTPTransfer.read(session: session, request: request, limit: 1024, range: true)
        XCTAssertEqual(partial.count, 1024)
        do {
            _ = try await BoundedHTTPTransfer.read(session: session, request: request, limit: 1024, range: false)
            XCTFail("oversize payload should fail")
        } catch RemoteError.response {}
    }

    func testRestoreProbeReusesAuthenticatedStatusOnlyForMultipleEntrances() {
        let lan = URL(string: "https://192.168.1.8:7691")!
        let tail = URL(string: "http://100.64.0.10:7691")!
        XCTAssertEqual(restoreProbe(for: nil), .none)
        XCTAssertEqual(restoreProbe(for: [lan]), .none)
        XCTAssertEqual(restoreProbe(for: [lan, tail]), .status)
    }

    func testUpdatingRoutesPreservesApprovedToken() throws {
        let pin = String(repeating: "b", count: 64)
        let saved = SavedConnection(endpoint: URL(string: "https://192.168.1.8:7691")!,
                                    token: String(repeating: "a", count: 64), fingerprint: pin)
        let lan = URL(string: "https://192.168.2.9:7691")!
        let tail = URL(string: "http://100.64.0.20:7691")!
        let text = "weq-remote://pair?v=4&endpoint=\(lan)&endpoint=\(tail)&invitation=\(String(repeating: "c", count: 64))&fingerprint=\(pin)&authKey=tskey-auth-\(String(repeating: "x", count: 24))&expiresAt=\(Int((Date().timeIntervalSince1970 + 120) * 1000))"
        let invitation = try PairingInvitation(text)
        for selected in [lan, tail] {
            let updated = try saved.updatingRoutes(from: invitation, selected: selected)
            XCTAssertEqual(updated.token, saved.token)
            XCTAssertEqual(updated.endpoint, selected)
            XCTAssertEqual(updated.endpoints, [lan, tail])
            XCTAssertEqual(updated.routeFingerprint, pin)
            XCTAssertEqual(updated.fingerprint, selected == lan ? pin : nil)
            let encoded = String(decoding: try JSONEncoder().encode(updated), as: UTF8.self)
            XCTAssertFalse(encoded.contains("tskey-auth"))
            XCTAssertFalse(encoded.contains("authKey"))
        }
        XCTAssertThrowsError(try saved.updatingRoutes(from: invitation, selected: saved.endpoint))
        let legacy = try PairingInvitation("weq-remote://pair?v=1&endpoint=\(tail)&invitation=\(String(repeating: "c", count: 64))")
        let updated = try saved.updatingRoutes(from: legacy, selected: tail)
        XCTAssertEqual(updated.token, saved.token)
        XCTAssertNil(updated.fingerprint)
        XCTAssertNil(updated.endpoints)
        XCTAssertNil(updated.routeFingerprint)
    }

    func testRouteFailoverOnlyRetriesConnectionFailures() async throws {
        let lan = URL(string: "https://192.168.1.8:7691")!, backupLAN = URL(string: "https://192.168.2.8:7691")!
        var visited: [URL] = []
        let (selected, _) = try await selectRemoteRoute([lan, backupLAN]) { endpoint in
            visited.append(endpoint)
            if endpoint == lan { throw URLError(.cannotConnectToHost) }
            return "reachable"
        }
        XCTAssertEqual(visited, [lan, backupLAN]); XCTAssertEqual(selected, backupLAN)
        let rejections: [Error] = [RemoteError.unauthorized, RemoteError.response, CancellationError(), URLError(.serverCertificateUntrusted)]
        for rejection in rejections {
            visited = []
            do { _ = try await selectRemoteRoute([lan, backupLAN]) { endpoint -> String in visited.append(endpoint); throw rejection }; XCTFail("rejection swallowed") }
            catch { XCTAssertEqual(visited, [lan]) }
        }
    }

    @MainActor
    func testConnectionKindsProbeConcurrentlyAndStalePinDoesNotBlockFallback() async throws {
        let lan = URL(string: "https://192.168.1.8:7691")!
        let system = URL(string: "https://100.64.0.10:7692")!
        let embedded = URL(string: "http://100.64.0.10:7691")!
        var started = Set<URL>()
        let (selected, _) = try await withRemoteTimeout(1) {
            try await selectRemoteRoute([lan, system, embedded]) { endpoint in
                started.insert(endpoint)
                while started.count < 3 {
                    try await Task.sleep(for: .milliseconds(5))
                }
                if endpoint == lan { throw RemoteError.certificate }
                if endpoint == embedded { try await Task.sleep(for: .seconds(2)) }
                return "reachable"
            }
        }
        XCTAssertEqual(started, [lan, system, embedded])
        XCTAssertEqual(selected, system)
    }

    func testAuthenticatedRouteCatalogAppliesNewAddressesWithExistingTrust() throws {
        let lan = URL(string: "https://192.168.2.9:7691")!
        let system = URL(string: "https://100.64.0.10:7692")!
        let embedded = URL(string: "http://100.64.0.10:7691")!
        let pin = String(repeating: "f", count: 64)
        let catalog = RemoteConnectionRoutes(endpoints: [lan, embedded], fingerprint: pin)
        XCTAssertEqual(catalog.updatedEndpoints(active: system, knownPin: pin, allowsEmbedded: false), [lan, system])
        XCTAssertEqual(catalog.updatedEndpoints(active: system, knownPin: pin, allowsEmbedded: true), [lan, embedded, system])
        XCTAssertNil(catalog.updatedEndpoints(active: system, knownPin: String(repeating: "0", count: 64), allowsEmbedded: true))
        let unsafe = RemoteConnectionRoutes(endpoints: [URL(string: "https://8.8.8.8:443")!], fingerprint: pin)
        XCTAssertNil(unsafe.updatedEndpoints(active: system, knownPin: pin, allowsEmbedded: true))
    }

    func testFastRouteDoesNotWaitForBlackholedFirstAddress() async throws {
        let slow = URL(string: "https://192.168.1.8:7691")!
        let fast = URL(string: "https://100.64.0.10:7692")!
        let start = ContinuousClock.now
        let (selected, _) = try await selectRemoteRoute([slow, fast]) { endpoint in
            if endpoint == slow {
                try await Task.sleep(for: .seconds(2))
                throw URLError(.timedOut)
            }
            return "reachable"
        }
        XCTAssertEqual(selected, fast)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    func testDirectRouteDoesNotWaitForEmbeddedEnrollment() async throws {
        let embedded = URL(string: "http://100.64.0.10:7691")!
        let direct = URL(string: "https://192.168.1.8:7691")!
        let start = ContinuousClock.now
        let (selected, _) = try await selectRemoteRoute([embedded, direct]) { endpoint in
            if endpoint == embedded { try await Task.sleep(for: .seconds(45)) }
            return "reachable"
        }
        XCTAssertEqual(selected, direct)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    @MainActor
    func testLosingSuccessfulProbeIsDisposed() async throws {
        let first = URL(string: "https://192.168.1.8:7691")!
        let second = URL(string: "https://100.64.0.10:7692")!
        var discarded: [URL] = []
        var firstStarted = false
        let (selected, _) = try await selectRemoteRoute([first, second], discard: { discarded.append($0) }) { endpoint in
            if endpoint == first {
                firstStarted = true
                // 模拟底层 API 完成时恰好遇到取消，仍返回一个已创建的对象。
                try? await Task.sleep(for: .seconds(45))
            } else {
                while !firstStarted { try await Task.sleep(for: .milliseconds(5)) }
            }
            return endpoint
        }
        XCTAssertEqual(selected, second)
        XCTAssertEqual(discarded, [first])
    }

    @MainActor
    func testApprovalTimeoutRecoversWithoutDiscardingClaim() async throws {
        let claim = PairClaim(id: UUID(), code: "123456", expiresAt: 10_000)
        var reads = 0, recoveries = 0
        let approval = try await waitForRemoteApproval(claim, now: { 0 }, pause: {}, recover: {
            recoveries += 1
        }, read: {
            reads += 1
            if reads == 1 { throw URLError(.timedOut) }
            return PairApproval(id: claim.id, approved: true, scope: "web:access")
        })
        XCTAssertTrue(approval.approved)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(recoveries, 1)
    }

    @MainActor
    func testResumedApprovalChecksOnceAfterDeadline() async throws {
        let claim = PairClaim(id: UUID(), code: "123456", expiresAt: 10_000)
        var reads = 0
        let approval = try await waitForRemoteApproval(claim, now: { 11_000 }, pause: {
            XCTFail("already expired; must not start another poll")
        }, recover: {}, read: {
            reads += 1
            return PairApproval(id: claim.id, approved: true, scope: "web:access")
        })
        XCTAssertTrue(approval.approved)
        XCTAssertEqual(reads, 1)

        do {
            _ = try await waitForRemoteApproval(claim, now: { 11_000 }, pause: {
                XCTFail("already expired; must not start another poll")
            }, recover: {}, read: { throw RemoteError.unauthorized })
            XCTFail("expired and unapproved claim accepted")
        } catch RemoteError.expired {}
    }

    @MainActor
    func testApprovalStopsOnExpiryRejectionAndCancellation() async throws {
        let claim = PairClaim(id: UUID(), code: "123456", expiresAt: 2)
        var clock = 0.0, reads = 0
        do {
            _ = try await waitForRemoteApproval(claim, now: { clock }, pause: { clock += 1 }, recover: {}, read: {
                reads += 1
                throw URLError(.timedOut)
            })
            XCTFail("expired claim accepted")
        } catch RemoteError.expired {} catch { XCTFail("unexpected error: \(error)") }
        XCTAssertEqual(reads, 2)
        let failures: [Error] = [RemoteError.unauthorized, RemoteError.response, CancellationError()]
        for failure in failures {
            var recovered = false
            do {
                _ = try await waitForRemoteApproval(claim, now: { 0 }, pause: {}, recover: { recovered = true }, read: { throw failure })
                XCTFail("rejection swallowed")
            } catch { XCTAssertFalse(recovered) }
        }
    }

    @MainActor
    func testApprovalDoesNotAcceptAnotherClaimOrScope() async throws {
        let claim = PairClaim(id: UUID(), code: "123456", expiresAt: 10_000)
        for approval in [PairApproval(id: UUID(), approved: true, scope: "web:access"),
                         PairApproval(id: claim.id, approved: true, scope: "status:read")] {
            do {
                _ = try await waitForRemoteApproval(claim, now: { 0 }, pause: {}, recover: { XCTFail("invalid response triggered recovery") }, read: { approval })
                XCTFail("invalid approval accepted")
            } catch RemoteError.response {} catch { XCTFail("unexpected error: \(error)") }
        }
    }

    func testRejectsNonTailnetDestinations() {
        for endpoint in ["http://127.0.0.1:7691", "http://192.168.1.1:80", "http://100.128.0.1:7691",
                         "http://100.63.0.1:7691", "http://example.com:80", "http://100.64.0.1:7691/path",
                         "http://user@100.64.0.1:7691", "http://100.64.0.1:0", "http://100.64.999.1:7691"] {
            XCTAssertThrowsError(try PairingInvitation(link(endpoint: endpoint)), endpoint)
        }
    }

    func testRejectsDuplicateAndUnknownFields() {
        XCTAssertThrowsError(try PairingInvitation(link(extra: "&v=1")))
        XCTAssertThrowsError(try PairingInvitation(link(extra: "&unknown=1")))
        XCTAssertThrowsError(try PairingInvitation(link().replacingOccurrences(of: "v=1", with: "v=2")))
        XCTAssertThrowsError(try PairingInvitation("https://example.com"))
    }

    func testSecureCredentialMatchesDesktopHashConvention() throws {
        let a = try DeviceCredential(), b = try DeviceCredential()
        XCTAssertEqual(a.token.count, 64)
        XCTAssertEqual(a.hash.count, 64)
        XCTAssertNotEqual(a.token, b.token)
        XCTAssertNotEqual(a.hash, b.hash)
        XCTAssertTrue(a.token.allSatisfy { "0123456789abcdef".contains($0) })
    }

    func testRequiresCompatibleComputerStatus() throws {
        let valid = Data(#"{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true}"#.utf8)
        try JSONDecoder().decode(ComputerStatus.self, from: valid).validate()
        for field in [valid.replacingOccurrences(of: "WeQ Remote", with: "Other"),
                      valid.replacingOccurrences(of: "true", with: "false")] {
            XCTAssertThrowsError(try JSONDecoder().decode(ComputerStatus.self, from: field).validate())
        }
    }

    func testAccountEntryRequiresExplicitBooleanSupport() throws {
        let payload = #"{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true"#
        let cases = [("", false), (#", "webAccountEntry":true"#, true),
                     (#", "webAccountEntry":false"#, false), (#", "webAccountEntry":"true""#, false)]
        for (field, expected) in cases {
            let status = try JSONDecoder().decode(ComputerStatus.self, from: Data((payload + field + "}").utf8))
            try status.validate()
            XCTAssertEqual(status.webAccountEntry, expected)
        }
    }

    func testOptionalThemeAccentDoesNotBreakConnectionValidation() throws {
        let payload = #"{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true"#
        let cases: [(String, String?)] = [
            ("", nil), (#", "themeAccent":"""#, ""), (##", "themeAccent":"#ABC123""##, "#abc123"),
            (#", "themeAccent":123"#, nil), (#", "themeAccent":"invalid""#, nil),
        ]
        for (field, expected) in cases {
            let status = try JSONDecoder().decode(ComputerStatus.self, from: Data((payload + field + "}").utf8))
            try status.validate()
            XCTAssertEqual(status.themeAccent, expected)
        }
    }

    func testRouteClassificationAndStrictPreferredEndpointPin() throws {
        let lan = URL(string: "https://192.168.1.8:7692")!
        let secondLan = URL(string: "https://10.0.0.2:7692")!
        let system = URL(string: "https://100.64.0.10:7692")!
        let embedded = URL(string: "http://100.64.0.10:7691")!
        let pin = String(repeating: "f", count: 64)
        let token = String(repeating: "a", count: 64)
        XCTAssertEqual(RemoteRouteKind.classify(lan), .lan)
        XCTAssertEqual(RemoteRouteKind.classify(secondLan), .lan)
        XCTAssertEqual(RemoteRouteKind.classify(system), .systemTailscale)
        XCTAssertEqual(RemoteRouteKind.classify(embedded), .embeddedTailscale)

        var saved = SavedConnection(endpoint: lan, token: token, fingerprint: pin,
                                    endpoints: [lan, system, embedded], routeFingerprint: pin,
                                    allowsEmbedded: true, preferredEndpoint: system)
        try saved.validate()
        let decoded = try JSONDecoder().decode(SavedConnection.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(decoded.preferredEndpoint, system)
        XCTAssertEqual(decoded.connectionTargets, [system])

        saved.preferredEndpoint = URL(string: "https://192.168.99.9:7692")!
        try saved.validate()
        XCTAssertEqual(saved.connectionTargets, [saved.preferredEndpoint!])

        let directOnly = SavedConnection(endpoint: lan, token: token, fingerprint: pin,
                                         endpoints: [lan, system], routeFingerprint: pin,
                                         allowsEmbedded: false, preferredEndpoint: embedded)
        XCTAssertThrowsError(try directOnly.validate())
        XCTAssertNil(directOnly.validPreferredEndpoint)
        XCTAssertEqual(directOnly.connectionTargets, [lan, system])

        let refreshInvite = try PairingInvitation("weq-remote://pair?v=4&endpoint=\(lan)&endpoint=\(secondLan)&invitation=\(String(repeating: "c", count: 64))&fingerprint=\(pin)")
        let updated = try saved.updatingRoutes(from: refreshInvite, selected: lan)
        XCTAssertNil(updated.preferredEndpoint)

        saved.preferredEndpoint = lan
        let kept = try saved.updatingRoutes(from: refreshInvite, selected: secondLan)
        XCTAssertEqual(kept.preferredEndpoint, lan)

        XCTAssertEqual(routeProbeErrorMessage(RemoteError.certificate), "证书不匹配")
        XCTAssertEqual(routeProbeErrorMessage(RemoteError.unauthorized), "未授权")
        XCTAssertEqual(routeProbeErrorMessage(URLError(.timedOut)), "超时")
        XCTAssertEqual(routeProbeErrorMessage(URLError(.cannotConnectToHost)), "不可达")
    }

    func testDirectTransportConfigurationDisablesSystemHTTPProxy() {
        let config = RemoteTransportConfiguration.direct()
        XCTAssertNotNil(config.connectionProxyDictionary)
        XCTAssertTrue(config.connectionProxyDictionary?.isEmpty == true)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(config.timeoutIntervalForRequest, 12)
        XCTAssertEqual(config.timeoutIntervalForResource, 15)
    }

    func testEmbeddedNetworkStatusPresentationAndProbeFallbackAvoidStuckConnecting() {
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "Running", activelyConnecting: false),
            .init(connected: true, message: "已连接")
        )
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "NeedsLogin", activelyConnecting: false),
            .init(connected: false, message: "等待网络登录")
        )
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "NeedsMachineAuth", activelyConnecting: true),
            .init(connected: false, message: "等待网络管理员批准")
        )
        // 正在连接中且仍处于 Starting/NoState 时如实显示「正在连接」
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "Starting", activelyConnecting: true),
            .init(connected: false, message: "正在连接")
        )
        // 选路取消后已无活跃等待者时，不再长期卡在「正在连接」
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "Starting", activelyConnecting: false),
            .init(connected: false, message: "内嵌网络未就绪")
        )
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "NoState", activelyConnecting: false),
            .init(connected: false, message: "内嵌网络未就绪")
        )
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "Stopped", activelyConnecting: true),
            .init(connected: false, message: "内嵌网络未就绪")
        )
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "InUseOtherUser", activelyConnecting: false),
            .init(connected: false, message: "内嵌网络未就绪")
        )
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "UnexpectedState", activelyConnecting: false),
            .init(connected: false, message: "网络连接失败，请重试")
        )
        XCTAssertEqual(
            embeddedNetworkStatusPresentation(backendState: "UnexpectedState", activelyConnecting: true),
            .init(connected: false, message: "网络连接失败，请重试")
        )

        // 探测回退文案区分未启动、未就绪、等待登录、正在连接与失败
        XCTAssertEqual(
            embeddedRouteProbeFallback(message: "正在连接", hasNodeOrStartupForState: false),
            .inactive("内嵌网络未启动")
        )
        XCTAssertEqual(
            embeddedRouteProbeFallback(message: "网络连接失败，请重试", hasNodeOrStartupForState: false),
            .inactive("内嵌网络未启动")
        )
        XCTAssertEqual(
            embeddedRouteProbeFallback(message: "网络连接失败，请重试", hasNodeOrStartupForState: true),
            .failed("网络连接失败，请重试")
        )
        XCTAssertEqual(
            embeddedRouteProbeFallback(message: "未启动", hasNodeOrStartupForState: true),
            .inactive("内嵌网络未启动")
        )
        XCTAssertEqual(
            embeddedRouteProbeFallback(message: "等待网络登录", hasNodeOrStartupForState: true),
            .inactive("等待网络登录")
        )
        XCTAssertEqual(
            embeddedRouteProbeFallback(message: "内嵌网络未就绪", hasNodeOrStartupForState: true),
            .inactive("内嵌网络未就绪")
        )
        XCTAssertEqual(
            embeddedRouteProbeFallback(message: "正在连接", hasNodeOrStartupForState: true),
            .inactive("正在连接")
        )
        XCTAssertEqual(
            embeddedRouteProbeFallback(message: "已连接", hasNodeOrStartupForState: true),
            .inactive("内嵌网络未就绪")
        )
    }

    func testManualEndpointNormalizationAndSavedConnectionLifecycle() throws {
        // 默认补齐 https://、大小写归一化、尾部斜杠剥离
        XCTAssertEqual(
            PairingInvitation.normalizeManualEndpoint(" 192.168.1.8:7691 ", hasFingerprint: true, allowsEmbedded: true),
            .success(URL(string: "https://192.168.1.8:7691")!)
        )
        XCTAssertEqual(
            PairingInvitation.normalizeManualEndpoint("HTTPS://100.64.0.10:7692/", hasFingerprint: true, allowsEmbedded: false),
            .success(URL(string: "https://100.64.0.10:7692")!)
        )
        XCTAssertEqual(
            PairingInvitation.normalizeManualEndpoint("HTTP://100.64.0.10:7691/", hasFingerprint: false, allowsEmbedded: true),
            .success(URL(string: "http://100.64.0.10:7691")!)
        )
        // 无指纹且允许内嵌时省略协议默认 http://
        XCTAssertEqual(
            PairingInvitation.normalizeManualEndpoint("100.64.0.10:7691", hasFingerprint: false, allowsEmbedded: true),
            .success(URL(string: "http://100.64.0.10:7691")!)
        )

        // 各类非法输入精确报错
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("   ", hasFingerprint: true, allowsEmbedded: true), .failure(.empty))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("ftp://192.168.1.8:7691", hasFingerprint: true, allowsEmbedded: true), .failure(.unsupportedScheme))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("192.168.1.8", hasFingerprint: true, allowsEmbedded: true), .failure(.missingOrInvalidPort))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("192.168.1.8:0", hasFingerprint: true, allowsEmbedded: true), .failure(.missingOrInvalidPort))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("192.168.1.8:70000", hasFingerprint: true, allowsEmbedded: true), .failure(.missingOrInvalidPort))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("https://192.168.1.8:7691/path", hasFingerprint: true, allowsEmbedded: true), .failure(.invalidFormat))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("https://user@192.168.1.8:7691", hasFingerprint: true, allowsEmbedded: true), .failure(.invalidFormat))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("https://8.8.8.8:7691", hasFingerprint: true, allowsEmbedded: true), .failure(.disallowedHost))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("https://127.0.0.1:7691", hasFingerprint: true, allowsEmbedded: true), .failure(.disallowedHost))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("https://192.168.1.8:7691", hasFingerprint: false, allowsEmbedded: true), .failure(.missingFingerprint))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("http://192.168.1.8:7691", hasFingerprint: true, allowsEmbedded: true), .failure(.httpRequiresTailnet))
        XCTAssertEqual(PairingInvitation.normalizeManualEndpoint("http://100.64.0.10:7691", hasFingerprint: true, allowsEmbedded: false), .failure(.embeddedNotAllowed))

        // SavedConnection 手动地址增删、去重、持久化、上限与更新资料保留策略
        let pin = String(repeating: "f", count: 64)
        let token = String(repeating: "a", count: 64)
        let lan = URL(string: "https://192.168.1.8:7691")!
        let manualLan = URL(string: "https://10.0.0.9:7691")!
        let manualEmbedded = URL(string: "http://100.64.0.12:7691")!
        let base = SavedConnection(endpoint: lan, token: token, fingerprint: pin,
                                   endpoints: [lan], routeFingerprint: pin, allowsEmbedded: true)
        XCTAssertNil(base.addingManualEndpoint(lan), "已存在的电脑上报地址不应重复添加")
        let withManual = try XCTUnwrap(base.addingManualEndpoint(manualLan)?.addingManualEndpoint(manualEmbedded))
        try withManual.validate()
        let restored = try JSONDecoder().decode(SavedConnection.self, from: JSONEncoder().encode(withManual))
        XCTAssertEqual(restored.reportedEndpoints, [lan])
        XCTAssertEqual(restored.validManualEndpoints, [manualLan, manualEmbedded])
        XCTAssertEqual(restored.availableEndpoints, [lan, manualLan, manualEmbedded])

        // 固定到手动地址后移除该地址应同时清除 preferredEndpoint
        var pinnedManual = restored
        pinnedManual.preferredEndpoint = manualLan
        try pinnedManual.validate()
        let afterRemove = pinnedManual.removingManualEndpoint(manualLan)
        XCTAssertNil(afterRemove.preferredEndpoint)
        XCTAssertEqual(afterRemove.validManualEndpoints, [manualEmbedded])

        // 更新连接资料：新邀请不含内嵌入口时应裁剪掉手动内嵌地址，保留合法手动 HTTPS 地址
        let directOnlyInvite = try PairingInvitation("weq-remote://pair?v=4&endpoint=https://192.168.2.8:7691&invitation=\(String(repeating: "c", count: 64))&fingerprint=\(pin)")
        var beforeUpdate = restored
        beforeUpdate.preferredEndpoint = manualLan
        let updated = try beforeUpdate.updatingRoutes(from: directOnlyInvite, selected: URL(string: "https://192.168.2.8:7691")!)
        XCTAssertEqual(updated.validManualEndpoints, [manualLan])
        XCTAssertEqual(updated.preferredEndpoint, manualLan)

        // 当活跃入口为手动地址时，电脑上报刷新不应把手动地址吸收进上报目录
        let computerCatalog = RemoteConnectionRoutes(endpoints: [lan], fingerprint: pin)
        XCTAssertEqual(
            computerCatalog.updatedEndpoints(active: manualLan, knownPin: pin, allowsEmbedded: true, preserveActiveInReported: false),
            [lan]
        )

        // 手动地址最多 8 条
        var capped = base
        for i in 1...8 {
            capped = try XCTUnwrap(capped.addingManualEndpoint(URL(string: "https://10.0.0.\(i):7691")!))
        }
        XCTAssertNil(capped.addingManualEndpoint(URL(string: "https://10.0.0.99:7691")!))
    }

    func testQRCodeImageDecoderHandlesValidInvalidMultiAndCorruptImages() throws {
        let pin = String(repeating: "f", count: 64)
        let secret = String(repeating: "a", count: 64)
        let validLink = "weq-remote://pair?v=4&endpoint=https%3A%2F%2F192.168.1.8%3A7691&endpoint=http%3A%2F%2F100.64.0.10%3A7691&invitation=\(secret)&fingerprint=\(pin)"
        let validPNG = try makeQRCodePNG(payloads: [validLink])
        XCTAssertEqual(QRCodeImageDecoder.decodePairingInvitation(from: validPNG), .success(validLink))

        // 同一张截图同时包含无关二维码和有效 WeQ 配对码时，应挑出有效配对码
        let multiPNG = try makeQRCodePNG(payloads: ["https://example.com/other", validLink])
        XCTAssertEqual(QRCodeImageDecoder.decodePairingInvitation(from: multiPNG), .success(validLink))

        // 非 WeQ 二维码
        let nonWeQPNG = try makeQRCodePNG(payloads: ["https://example.com/hello"])
        XCTAssertEqual(QRCodeImageDecoder.decodePairingInvitation(from: nonWeQPNG), .failure(.notWeQInvitation))

        // 损坏的 weq-remote:// 二维码保留协议错误
        let badWeQPNG = try makeQRCodePNG(payloads: ["weq-remote://pair?v=4&endpoint=https%3A%2F%2F8.8.8.8%3A7691&invitation=bad"])
        if case .failure(.invalidInvitation) = QRCodeImageDecoder.decodePairingInvitation(from: badWeQPNG) {
        } else {
            XCTFail("expected invalidInvitation error")
        }

        // 空白无二维码图片与损坏数据
        let blankPNG = try makeQRCodePNG(payloads: [])
        XCTAssertEqual(QRCodeImageDecoder.decodePairingInvitation(from: blankPNG), .failure(.notFound))
        XCTAssertEqual(QRCodeImageDecoder.decodePairingInvitation(from: Data("not-an-image".utf8)), .failure(.unreadableImage))
    }

    private func makeQRCodePNG(payloads: [String]) throws -> Data {
        let context = CIContext()
        let tile = 320
        let padding = 40
        let width = max(1, payloads.count) * tile + (max(1, payloads.count) + 1) * padding
        let height = tile + padding * 2
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let cgContext = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw RemoteError.response
        }
        cgContext.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        cgContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
        cgContext.interpolationQuality = .none
        for (index, text) in payloads.enumerated() {
            guard let filter = CIFilter(name: "CIQRCodeGenerator") else { throw RemoteError.response }
            filter.setValue(Data(text.utf8), forKey: "inputMessage")
            filter.setValue("M", forKey: "inputCorrectionLevel")
            guard let output = filter.outputImage,
                  let qrCG = context.createCGImage(output, from: output.extent) else {
                throw RemoteError.response
            }
            let x = padding + index * (tile + padding)
            cgContext.draw(qrCG, in: CGRect(x: x, y: padding, width: tile, height: tile))
        }
        guard let finalImage = cgContext.makeImage() else { throw RemoteError.response }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw RemoteError.response
        }
        CGImageDestinationAddImage(destination, finalImage, nil)
        guard CGImageDestinationFinalize(destination) else { throw RemoteError.response }
        return data as Data
    }
}

private final class DeviceInfoURLProtocol: URLProtocol {
    static var captured: URLRequest?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.captured = request
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"product":"WeQ Remote","protocol":1,"scope":"status:read","online":true}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private extension Data {
    func replacingOccurrences(of old: String, with new: String) -> Data {
        Data(String(decoding: self, as: UTF8.self).replacingOccurrences(of: old, with: new).utf8)
    }
}

private final class BoundedPayloadURLProtocol: URLProtocol {
    nonisolated(unsafe) static var payload = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for start in stride(from: 0, to: Self.payload.count, by: 512) {
            let end = min(start + 512, Self.payload.count)
            client?.urlProtocol(self, didLoad: Self.payload.subdata(in: start..<end))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
