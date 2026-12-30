import XCTest
import WebKit
import Combine
@testable import WeQRemote

final class WebContainerTests: XCTestCase {
    @MainActor
    func testWindowGeometryBridgeStartsWithTheMainDocument() {
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }
        let script = session.view.configuration.userContentController.userScripts.first {
            $0.source == RemoteWebSession.windowLayoutScript
        }
        XCTAssertEqual(script?.injectionTime, .atDocumentStart)
        XCTAssertEqual(script?.isForMainFrameOnly, true)
        let view = session.view
        session.updateWindowLayout(.init(width: 1024, height: 768,
            topLeft: .init(width: 100, height: 32)))
        session.updateWindowLayout(.init(width: 1024, height: 768))
        XCTAssertTrue(session.view === view)
        XCTAssertEqual(view.scrollView.contentInsetAdjustmentBehavior, .never)
    }
    @MainActor
    func testConnectionWarningDoesNotWaitForAnotherCheckOrReplaceThePage() async throws {
        let model = RemoteModel(network: EmbeddedNetwork())
        model.disconnect() // 不读取保存的电脑或发起真实重连。
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        model.adoptWebSession(session)
        session.receiveStartup("ready", message: nil)
        let paths = AsyncStream<Bool>.makeStream()
        let started = expectation(description: "前台连接监听已启动")
        let observer = model.$health.dropFirst().first().sink { _ in started.fulfill() }
        let monitoring = Task { await model.monitorConnectionHealth(paths: paths.stream) }
        defer { observer.cancel(); monitoring.cancel(); paths.continuation.finish(); model.disconnect() }
        await fulfillment(of: [started], timeout: 2)
        session.onConnectionFailure?()
        try await Task.sleep(for: .milliseconds(10300))
        XCTAssertEqual(model.health.warning, .connection)
        XCTAssertTrue(model.webReady)
        XCTAssertTrue(model.webSession === session)
        monitoring.cancel()
        await monitoring.value
        XCTAssertEqual(model.health.warning, .connection)
        model.disconnect()
        XCTAssertNil(session.onConnectionFailure)
        XCTAssertNil(model.health.warning)
    }

    @MainActor
    func testConnectionFailureBridgeIsInstalledBeforeBusinessRequests() {
        XCTAssertFalse(RemoteWebSession.connectionHealthScript.isEmpty)
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }
        let script = session.view.configuration.userContentController.userScripts.first {
            $0.source == RemoteWebSession.connectionHealthScript
        }
        XCTAssertEqual(script?.injectionTime, .atDocumentStart)
        XCTAssertEqual(script?.isForMainFrameOnly, true)
    }

    @MainActor
    func testDownloadProgressResetsOnReloadAndDoesNotReplaceStartupStage() throws {
        let model = RemoteModel(network: EmbeddedNetwork())
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(), endpoint: URL(string: "https://192.168.1.8:7691")!)
        model.adoptWebSession(session)
        let partial = try XCTUnwrap(WebDownloadProgress(completed: 1, total: 2, loadedBytes: 1000, totalBytes: 10000))
        session.receiveDownload(partial)
        XCTAssertEqual(model.webDownload, partial)
        XCTAssertFalse(model.webReady)
        let complete = try XCTUnwrap(WebDownloadProgress(completed: 2, total: 2, loadedBytes: 10000, totalBytes: 10000))
        session.receiveDownload(complete)
        XCTAssertEqual(model.webLoadingStage, WebDownloadProgress.loadingMessage)
        session.webView(session.view, didCommit: nil)
        XCTAssertEqual(model.webLoadingStage, WebDownloadProgress.loadingMessage)
        session.receiveStartup("loading", message: "正在检查恢复状态")
        session.webView(session.view, didCommit: nil)
        session.receiveDownload(partial)
        session.receiveDownload(complete)
        session.receiveStartup("loading", message: nil)
        XCTAssertEqual(model.webLoadingStage, "正在检查恢复状态")
        session.webView(session.view, didStartProvisionalNavigation: nil)
        XCTAssertNil(model.webDownload)
        session.receiveDownload(partial)
        session.receiveStartup("ready", message: nil)
        XCTAssertNil(model.webDownload)
        session.receiveDownload(partial)
        XCTAssertNil(model.webDownload)
        model.disconnect()
        XCTAssertNil(session.onDownload)
    }

    @MainActor
    func testDevelopmentProgressDoesNotReplaceStageOrCrossNavigation() throws {
        let model = RemoteModel(network: EmbeddedNetwork())
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(), endpoint: URL(string: "https://192.168.1.8:7691")!)
        model.adoptWebSession(session)
        defer { model.disconnect() }
        let progress = try XCTUnwrap(WebDevelopmentProgress(message: ["completed": 700, "downloadedBytes": 2000, "cached": 699, "unknown": 0]))
        session.receiveStartup("loading", message: "正在检查恢复状态")
        session.receiveDevelopmentProgress(progress)
        XCTAssertEqual(model.webDevelopmentProgress, progress)
        XCTAssertEqual(model.webLoadingStage, "正在检查恢复状态")
        session.webView(session.view, didStartProvisionalNavigation: nil)
        XCTAssertNil(model.webDevelopmentProgress)
        session.receiveStartup("ready", message: nil)
        session.receiveDevelopmentProgress(progress)
        XCTAssertNil(model.webDevelopmentProgress)
    }
    @MainActor
    func testWebKeyboardDoesNotAddAFormNavigationToolbar() {
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }
        XCTAssertTrue(session.view is RemoteWebView)
        XCTAssertNil(session.view.inputAccessoryView)
        XCTAssertEqual(session.view.scrollView.contentInsetAdjustmentBehavior, .never)
    }
    @MainActor
    func testStartupProgressStaysHomeUntilTheSurfaceIsReady() {
        let model = RemoteModel(network: EmbeddedNetwork())
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        model.adoptWebSession(session)
        session.receiveStartup("loading", message: "正在绘制 WeQ 界面")
        XCTAssertFalse(model.webReady)
        XCTAssertEqual(model.webLoadingStage, "正在绘制 WeQ 界面")
        session.receiveStartup("ready", message: nil)
        XCTAssertTrue(model.webReady)
        model.disconnect()
        XCTAssertNil(session.onProgress)
    }
    @MainActor
    func testHTMLFinishDoesNotEnterUntilBusinessIsReady() {
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }
        var ready = 0
        session.onReady = { ready += 1 }
        session.webView(session.view, didFinish: nil)
        session.receiveStartup("loading", message: nil)
        XCTAssertEqual(ready, 0)
        session.receiveStartup("ready", message: nil)
        session.receiveStartup("ready", message: nil)
        XCTAssertEqual(ready, 1)
    }
    @MainActor
    func testStartupErrorsStayHomeAndRestoreActionsCanBeShown() {
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }
        var ready = false
        var failure: Error?
        session.onReady = { ready = true }
        session.onFailure = { failure = $0 }
        session.receiveStartup("error", message: "合成恢复超时")
        XCTAssertFalse(ready)
        XCTAssertEqual(failure?.localizedDescription, "合成恢复超时")
        session.webView(session.view, didStartProvisionalNavigation: nil)
        session.receiveStartup("action-required", message: nil)
        XCTAssertTrue(ready)
    }

    @MainActor
    func testFailedCachedWebReloadKeepsSessionWithoutReconnecting() async {
        let model = RemoteModel(network: EmbeddedNetwork())
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "http://127.0.0.1:7691")!)
        model.adoptWebSession(session, cached: true)
        defer { model.disconnect() }
        session.receiveStartup("error", message: "WeQ 界面启动异常，请重新连接。")
        XCTAssertEqual(model.failure?.kind, .webStartup)
        XCTAssertFalse(model.webReady)
        XCTAssertTrue(model.canReloadFailedWeb)
        XCTAssertTrue(model.webSession === session)
        XCTAssertNil(model.checkedAt)

        model.suspend()
        await model.reconnect()
        XCTAssertEqual(model.failure?.kind, .webStartup)
        XCTAssertFalse(model.busy)

        model.reloadFailedWeb()
        XCTAssertNil(model.failure)
        XCTAssertTrue(model.webSession === session)
        XCTAssertNil(model.checkedAt)
    }

    @MainActor
    func testMenuHandoffRejectsAReceiptFromBeforeNavigationAndKeepsTheOpenSheet() {
        let model = RemoteModel(network: EmbeddedNetwork())
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "http://127.0.0.1:7691")!)
        model.adoptWebSession(session, cached: true)
        defer { model.disconnect() }

        session.receiveStartup("action-required", message: nil)
        XCTAssertTrue(model.webReady)
        XCTAssertFalse(model.webMenuReady)
        model.showingDetails = true
        session.receiveMenuReady(revision: 0, ready: true)
        XCTAssertTrue(model.webMenuReady)
        XCTAssertTrue(model.showingDetails)

        session.webView(session.view, didStartProvisionalNavigation: nil)
        session.receiveMenuReady(revision: 0, ready: true)
        XCTAssertFalse(model.webMenuReady)
        session.receiveMenuReady(revision: 1, ready: true)
        XCTAssertTrue(model.webMenuReady)
        session.receiveMenuReady(revision: 1, ready: false)
        XCTAssertFalse(model.webMenuReady)
    }

    @MainActor
    func testReloadKeepsWebViewAndDisconnectReturnsHomeWithoutResuming() async {
        let model = RemoteModel(network: EmbeddedNetwork())
        let remembered = model.rememberedComputer
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        model.adoptWebSession(session)
        session.onReady?()
        XCTAssertTrue(model.webReady)
        session.onLoading?()
        XCTAssertFalse(model.webReady)
        XCTAssertTrue(model.webSession === session)
        session.onReady?()
        model.disconnect()
        XCTAssertFalse(model.webReady)
        XCTAssertNil(model.webSession)
        XCTAssertEqual(model.rememberedComputer, remembered)
        await model.reconnect()
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.webSession)
    }
    @MainActor
    func testShellMenuUsesInjectedBridgeAndWebOwnsBackGesture() {
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }
        XCTAssertFalse(session.view.allowsBackForwardNavigationGestures)
        let script = session.view.configuration.userContentController.userScripts.first { $0.source.contains("weqRemoteShell") }
        XCTAssertEqual(script?.injectionTime, .atDocumentStart)
        XCTAssertEqual(script?.isForMainFrameOnly, true)
        session.onLoading = {}
        session.onMenu = {}
        session.onReloadRelease = {}
        session.close()
        XCTAssertNil(session.onLoading)
        XCTAssertNil(session.onMenu)
        XCTAssertNil(session.onReloadRelease)
    }
    @MainActor
    func testBackgroundVideoStaysInlineWithoutChangingPlaybackPolicy() {
        let configuration = WKWebViewConfiguration()
        // 显式模拟 iPhone 默认值，避免 iPad 默认允许页内播放掩盖回归。
        configuration.allowsInlineMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let session = RemoteWebSession(configuration: configuration,
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }

        XCTAssertTrue(session.view.configuration.allowsInlineMediaPlayback)
        XCTAssertTrue(session.view.uiDelegate === session)
        XCTAssertEqual(session.view.configuration.mediaTypesRequiringUserActionForPlayback, .all)
    }
    @MainActor
    func testNativeMediaBridgeIsOnlyInjectedForTheHttpCaptureFallback() {
        for scheme in ["http", "https"] {
            let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                           endpoint: URL(string: "\(scheme)://192.168.1.8:7691")!)
            let script = session.view.configuration.userContentController.userScripts.first { $0.source.contains("window.weqRemoteMedia=") }
            XCTAssertEqual(script != nil, scheme == "http")
            if let script {
                XCTAssertEqual(script.injectionTime, .atDocumentStart)
                XCTAssertTrue(script.isForMainFrameOnly)
            }
            session.close()
        }
    }
    @MainActor
    func testExternalWindowBridgeIsInjectedBeforeBusinessScriptsAndOnlyForTheMainFrame() {
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }
        let script = session.view.configuration.userContentController.userScripts.first {
            $0.source == RemoteWebSession.externalLinksScript
        }
        XCTAssertNotNil(script)
        XCTAssertEqual(script?.injectionTime, .atDocumentStart)
        XCTAssertEqual(script?.isForMainFrameOnly, true)
    }

    @MainActor
    func testKeyboardBridgeInjectsAtDocumentStartAndFiltersFloatingKeyboards() {
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!)
        defer { session.close() }
        let script = session.view.configuration.userContentController.userScripts.first {
            $0.source == RemoteWebSession.keyboardInitScript
        }
        XCTAssertNotNil(script)
        XCTAssertEqual(script?.injectionTime, .atDocumentStart)
        XCTAssertEqual(script?.isForMainFrameOnly, true)

        let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        // 贴底全宽软键盘计算真实遮挡高度。
        XCTAssertEqual(RemoteKeyboardController.keyboardOverlap(
            viewBounds: bounds,
            keyboardFrameInView: CGRect(x: 0, y: 516, width: 393, height: 336)
        ), 336)
        // 浮空/分体或已离屏键盘不挤压页面高度。
        XCTAssertEqual(RemoteKeyboardController.keyboardOverlap(
            viewBounds: bounds,
            keyboardFrameInView: CGRect(x: 40, y: 400, width: 313, height: 240)
        ), 0)
        XCTAssertEqual(RemoteKeyboardController.keyboardOverlap(
            viewBounds: bounds,
            keyboardFrameInView: CGRect(x: 0, y: 860, width: 393, height: 336)
        ), 0)
        let ipadBounds = CGRect(x: 0, y: 0, width: 1024, height: 768)
        XCTAssertEqual(RemoteKeyboardController.keyboardOverlap(
            viewBounds: ipadBounds,
            keyboardFrameInView: CGRect(x: 350, y: 468, width: 320, height: 300)
        ), 0)
        XCTAssertEqual(RemoteKeyboardController.keyboardEasing(curve: 3), "linear")
        XCTAssertEqual(RemoteKeyboardController.keyboardEasing(curve: 7), "cubic-bezier(0.25, 1, 0.5, 1)")
    }

    @MainActor
    func testPageZoomInitializesUpdatesAndClampsViewportScript() {
        let session = RemoteWebSession(configuration: WKWebViewConfiguration(),
                                       endpoint: URL(string: "https://192.168.1.8:7691")!,
                                       pageZoomPercent: 85)
        defer { session.close() }
        func zoomScripts() -> [String] {
            session.view.configuration.userContentController.userScripts
                .map(\.source)
                .filter { $0.hasPrefix(RemotePageZoom.scriptPrefix) }
        }
        XCTAssertEqual(session.view.pageZoom, 1.0, accuracy: 0.001)
        XCTAssertEqual(zoomScripts().count, 1)
        XCTAssertTrue(zoomScripts()[0].contains("initial-scale=0.85, minimum-scale=0.85, maximum-scale=0.85"))

        session.updatePageZoomPercent(125)
        XCTAssertEqual(session.view.pageZoom, 1.0, accuracy: 0.001)
        XCTAssertEqual(zoomScripts().count, 1)
        XCTAssertTrue(zoomScripts()[0].contains("initial-scale=1.25, minimum-scale=1.25, maximum-scale=1.25"))

        session.updatePageZoomPercent(300)
        XCTAssertEqual(zoomScripts().count, 1)
        XCTAssertTrue(zoomScripts()[0].contains("initial-scale=1.50, minimum-scale=1.50, maximum-scale=1.50"))

        session.updatePageZoomPercent(10)
        XCTAssertEqual(zoomScripts().count, 1)
        XCTAssertTrue(zoomScripts()[0].contains("initial-scale=0.70, minimum-scale=0.70, maximum-scale=0.70"))

        session.updatePageZoomPercent(100)
        XCTAssertEqual(zoomScripts().count, 1)
        XCTAssertTrue(zoomScripts()[0].contains("width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1"))
    }
}
