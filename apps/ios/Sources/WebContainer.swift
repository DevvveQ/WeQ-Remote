import SwiftUI
import TailscaleKit
import WebKit

enum RemoteWebStartupError: LocalizedError {
    case load(Error), reported(String?), timeout

    var errorDescription: String? {
        if case .reported(let detail) = self { return detail }
        return nil
    }

    var loadCause: Error? {
        if case .load(let cause) = self { return cause }
        return nil
    }
}

final class RemoteWebView: WKWebView {
    var onSafeAreaInsetsChange: (() -> Void)?

    // WebKit 将编辑响应者的附加栏转交给 WebView；聊天操作由网页输入区提供。
    override var inputAccessoryView: UIView? { nil }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        onSafeAreaInsetsChange?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onSafeAreaInsetsChange?() }
    }
}

private final class RemoteCaptureHandler: NSObject, WKScriptMessageHandler {
    weak var owner: RemoteWebSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let owner, let id = message.body as? String,
              id.count <= 64, let url = message.frameInfo.request.url,
              RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint) else { return }
        owner.capture(id)
    }
}

private final class RemoteShellHandler: NSObject, WKScriptMessageHandler {
    weak var owner: RemoteWebSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let owner,
              let url = message.frameInfo.request.url,
              RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint) else { return }
        if message.body as? String == "menu" { owner.openMenu() }
        else if message.body as? String == "reload" { owner.reloadRelease() }
        else if let value = message.body as? [String: Any], let revision = value["menuRevision"] as? Int, let ready = value["menuReady"] as? Bool {
            owner.receiveMenuReady(revision: revision, ready: ready)
        }
        else if let value = message.body as? [String: String], let mode = value["dataSaverMode"], ["auto", "always", "never"].contains(mode) { owner.onNetworkPreference?(mode) }
        else if let value = message.body as? [String: String], let mode = value["themeMode"], mode == "light" || mode == "dark" { owner.onThemeMode?(mode) }
    }
}

private final class RemoteExternalLinkHandler: NSObject, WKScriptMessageHandler {
    weak var owner: RemoteWebSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let owner, message.webView === owner.view,
              let value = message.body as? String, value.count <= 8192,
              let url = message.frameInfo.request.url,
              RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint) else { return }
        owner.openRemoteLink(value)
    }
}

@MainActor
private final class RemoteBusinessCacheHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var owner: RemoteWebSession?
    let cache: RemoteBusinessCache
    private var active = 0

    init(cache: RemoteBusinessCache) { self.cache = cache }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard active < 12, message.frameInfo.isMainFrame, let owner, message.webView === owner.view,
              let url = message.frameInfo.request.url, RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint),
              let body = message.body as? [String: Any] else {
            replyHandler(nil, "Cache unavailable"); return
        }
        if body["action"] as? String == "clear" {
            Task {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    cache.clear { continuation.resume() }
                }
                replyHandler(true, nil)
            }
            return
        }
        guard let scope = body["scope"] as? String,
              let name = body["kind"] as? String, let kind = RemoteBusinessCache.Kind(rawValue: name) else {
            replyHandler(nil, "Cache unavailable"); return
        }
        switch body["action"] as? String {
        case "get":
            let newerThan = body["newerThan"] as? Double ?? 0
            active += 1
            Task {
                defer { active -= 1 }
                let payload = await cache.get(scope: scope, kind: kind, newerThan: newerThan)
                replyHandler(payload as Any? ?? NSNull(), nil)
            }
        case "put":
            guard let payload = body["payload"] as? String, let savedAt = body["savedAt"] as? Double else {
                replyHandler(nil, "Invalid snapshot"); return
            }
            active += 1
            Task {
                defer { active -= 1 }
                await cache.put(scope: scope, kind: kind, payload: payload, savedAt: savedAt)
                replyHandler(true, nil)
            }
        case "getRecords":
            let newerThan = body["newerThan"] as? Double ?? 0
            active += 1
            Task {
                defer { active -= 1 }
                switch await cache.getRecords(scope: scope, kind: kind, newerThan: newerThan) {
                case .legacy(let payload): replyHandler(payload, nil)
                case .records(let savedAt, let records):
                    replyHandler([
                        "scope": scope, "savedAt": savedAt,
                        "records": records.map { ["key": $0.key, "payload": $0.payload] }
                    ], nil)
                case nil: replyHandler(NSNull(), nil)
                }
            }
        case "putRecords":
            guard let savedAt = body["savedAt"] as? Double, let revision = body["revision"] as? String,
                  let keys = body["keys"] as? [String], keys.count <= BusinessCacheRecords.countLimit,
                  let rows = body["records"] as? [[String: String]], rows.count <= keys.count else {
                replyHandler(nil, "Invalid records"); return
            }
            let records = rows.compactMap { row -> BusinessCacheRecord? in
                guard let key = row["key"], let payload = row["payload"] else { return nil }
                return BusinessCacheRecord(key: key, payload: payload)
            }
            guard records.count == rows.count else { replyHandler(nil, "Invalid records"); return }
            let request = BusinessCacheRecordWrite(savedAt: savedAt, revision: revision,
                                                   base: body["base"] as? String, keys: keys, records: records)
            active += 1
            Task {
                defer { active -= 1 }
                let result = await cache.putRecords(scope: scope, kind: kind, request: request)
                replyHandler(result.rawValue, nil)
            }
        default: replyHandler(nil, "Invalid cache action")
        }
    }
}

@MainActor
private final class RemoteQqImageHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var owner: RemoteWebSession?
    private var active = 0
    private var closed = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []
    private let images = RemoteQqImageDownload()
    private let gateway: Int32

    init(gateway: Int32) { self.gateway = gateway }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let binary = message.body as? [String: String]
        let id = binary?["id"]
        let raw = binary?["url"] ?? message.body as? String
        guard message.frameInfo.isMainFrame, let owner, message.webView === owner.view,
              let source = message.frameInfo.request.url, RemoteWebPolicy.sameOrigin(source, endpoint: owner.endpoint),
              let raw, let url = RemoteWebPolicy.qqImage(raw), !closed, waiters.count < 32,
              binary == nil || (gateway != 0 && id?.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil) else {
            replyHandler(nil, "Image unavailable"); return
        }
        Task {
            guard await acquireSlot() else {
                replyHandler(nil, "Image unavailable")
                return
            }
            defer { releaseSlot() }
            do {
                replyHandler(try await Self.loadReply(images, url: url, id: id, gateway: gateway), nil)
            } catch {
                replyHandler(nil, "Image unavailable")
            }
        }
    }

    private func acquireSlot() async -> Bool {
        if closed { return false }
        if active < 4 {
            active += 1
            return true
        }
        return await withCheckedContinuation { continuation in
            if closed {
                continuation.resume(returning: false)
            } else {
                waiters.append(continuation)
            }
        }
    }

    private func releaseSlot() {
        if !closed, !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume(returning: true)
        } else {
            active = max(0, active - 1)
        }
    }

    private nonisolated static func loadReply(_ images: RemoteQqImageDownload, url: URL, id: String?, gateway: Int32) async throws -> [String: String] {
        let image = try await images.load(url)
        if let id {
            let stored = image.bytes.withUnsafeBytes { bytes in
                WeQStoreGatewayImage(gateway, id, image.type,
                                     bytes.bindMemory(to: UInt8.self).baseAddress, Int32(bytes.count))
            }
            guard stored == 1 else { throw URLError(.resourceUnavailable) }
            return ["path": "/_weq-remote-local/image/" + id]
        }
        return ["type": image.type, "base64": image.bytes.base64EncodedString()]
    }

    func close() {
        closed = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume(returning: false) }
        images.close()
    }
}

private final class RemoteStartupHandler: NSObject, WKScriptMessageHandler {
    weak var owner: RemoteWebSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let owner, let url = message.frameInfo.request.url,
              RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint),
              let value = message.body as? [String: String], let state = value["state"] else { return }
        owner.receiveStartup(state, message: value["message"])
    }
}

private final class RemoteResourceHandler: NSObject, WKScriptMessageHandler {
    weak var owner: RemoteWebSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let owner, let url = message.frameInfo.request.url,
              message.webView === owner.view,
              RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint) else { return }
        if message.name == "weqDevelopmentResources" {
            if let progress = WebDevelopmentProgress(message: message.body) { owner.receiveDevelopmentProgress(progress) }
        } else if let progress = WebDownloadProgress(message: message.body) {
            owner.receiveDownload(progress)
        }
    }
}

private final class RemoteConnectionHandler: NSObject, WKScriptMessageHandler {
    weak var owner: RemoteWebSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let owner, message.webView === owner.view,
              message.body as? String == "failed", let url = message.frameInfo.request.url,
              RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint) else { return }
        owner.onConnectionFailure?()
    }
}

private final class RemoteWindowLayoutHandler: NSObject, WKScriptMessageHandler {
    weak var owner: RemoteWebSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let owner, message.webView === owner.view,
              message.body as? String == "ready", let url = message.frameInfo.request.url,
              RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint) else { return }
        owner.publishWindowLayout()
    }
}

private final class RemoteKeyboardHandler: NSObject, WKScriptMessageHandler {
    weak var owner: RemoteWebSession?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let owner, message.webView === owner.view,
              let url = message.frameInfo.request.url,
              RemoteWebPolicy.sameOrigin(url, endpoint: owner.endpoint),
              let body = message.body as? String else { return }
        if body == "managed" { owner.setKeyboardManaged(true) }
        else if body == "unmanaged" { owner.setKeyboardManaged(false) }
    }
}

private final class NotificationObserverBag {
    private var tokens: [NSObjectProtocol] = []
    func add(_ token: NSObjectProtocol) { tokens.append(token) }
    func clear() {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens.removeAll()
    }
    deinit { clear() }
}

/// 将 UIKit 键盘动画曲线与几何变化同步到网页，避免 WKWebView 内部整页滚动造成瞬移。
@MainActor
final class RemoteKeyboardController {
    private weak var webView: WKWebView?
    private let observers = NotificationObserverBag()
    private var offsetObservation: NSKeyValueObservation?
    private var resettingOffset = false
    private(set) var managed = false
    private(set) var currentOverlap: CGFloat = 0
    private var pageZoom: CGFloat = 1
    private var lastPublishedSafeBottom: CGFloat = 0

    init(webView: WKWebView) {
        self.webView = webView
        let center = NotificationCenter.default
        observers.add(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo
            let endFrame = (info?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            let duration = (info?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0
            let curve = (info?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 7
            let isLocal = (info?[UIResponder.keyboardIsLocalUserInfoKey] as? NSNumber)?.boolValue ?? true
            MainActor.assumeIsolated { self?.handleChange(endFrame: endFrame, duration: duration, curve: curve, isLocal: isLocal) }
        })
        observers.add(center.addObserver(forName: UIResponder.keyboardDidChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo
            let endFrame = (info?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            let isLocal = (info?[UIResponder.keyboardIsLocalUserInfoKey] as? NSNumber)?.boolValue ?? true
            MainActor.assumeIsolated { self?.handleDidChange(endFrame: endFrame, isLocal: isLocal) }
        })
        observers.add(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo
            let duration = (info?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0
            let curve = (info?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 7
            MainActor.assumeIsolated { self?.handleChange(endFrame: .zero, duration: duration, curve: curve, isLocal: true, forceZero: true) }
        })
        observers.add(center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDidChange(endFrame: .zero, isLocal: true, forceZero: true) }
        })
    }

    static func keyboardOverlap(viewBounds: CGRect, keyboardFrameInView frame: CGRect) -> CGFloat {
        guard viewBounds.height > 0, viewBounds.width > 0,
              frame.height > 0, frame.width > 0,
              frame.intersects(viewBounds),
              // iPadOS 浮空/分体键盘不压缩整页可视高度。
              frame.maxY >= viewBounds.maxY - 2,
              frame.width >= viewBounds.width * 0.9 else { return 0 }
        return min(viewBounds.height, max(0, viewBounds.maxY - frame.minY))
    }

    static func keyboardEasing(curve: UInt) -> String {
        switch curve {
        case 0: return "cubic-bezier(0.42, 0, 0.58, 1)"
        case 1: return "cubic-bezier(0.42, 0, 1, 1)"
        case 2: return "cubic-bezier(0, 0, 0.58, 1)"
        case 3: return "linear"
        default: return "cubic-bezier(0.25, 1, 0.5, 1)"
        }
    }

    func setManaged(_ value: Bool) {
        guard managed != value else { return }
        managed = value
        if value {
            startSuppressingScrollOffset()
            publish(phase: "settle", height: currentOverlap, target: currentOverlap, durationMs: 0, easing: "")
        } else {
            offsetObservation?.invalidate()
            offsetObservation = nil
        }
    }

    func close() {
        offsetObservation?.invalidate()
        offsetObservation = nil
        observers.clear()
        webView = nil
    }

    private func startSuppressingScrollOffset() {
        guard offsetObservation == nil, let scrollView = webView?.scrollView else { return }
        resetScrollOffsetIfNeeded(scrollView)
        offsetObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] observed, _ in
            MainActor.assumeIsolated { self?.resetScrollOffsetIfNeeded(observed, onlyWhenKeyboardActive: true) }
        }
    }

    private func resetScrollOffsetIfNeeded(_ scrollView: UIScrollView, onlyWhenKeyboardActive: Bool = false) {
        guard managed, !resettingOffset, abs(scrollView.zoomScale - pageZoom) <= 0.02 else { return }
        if onlyWhenKeyboardActive && currentOverlap <= 0 { return }
        let offset = scrollView.contentOffset
        guard abs(offset.x) > 0.5 || abs(offset.y) > 0.5 else { return }
        resettingOffset = true
        scrollView.setContentOffset(.zero, animated: false)
        resettingOffset = false
    }

    private func overlap(for endFrame: CGRect?, forceZero: Bool) -> CGFloat {
        if forceZero { return 0 }
        guard let endFrame, let view = webView, let window = view.window else { return 0 }
        let windowFrame = window.convert(endFrame, from: window.screen.coordinateSpace)
        let viewFrame = view.convert(windowFrame, from: window)
        return Self.keyboardOverlap(viewBounds: view.bounds, keyboardFrameInView: viewFrame)
    }

    private func handleChange(endFrame: CGRect?, duration: Double, curve: UInt, isLocal: Bool, forceZero: Bool = false) {
        guard isLocal else { return }
        let previous = currentOverlap
        let next = overlap(for: endFrame, forceZero: forceZero)
        currentOverlap = next
        guard managed else { return }
        if let scrollView = webView?.scrollView { resetScrollOffsetIfNeeded(scrollView) }
        let durationMs = duration > 0 ? Int((duration * 1000).rounded()) : 0
        if durationMs > 0 {
            publish(phase: "start", height: previous, target: next, durationMs: durationMs, easing: Self.keyboardEasing(curve: curve))
        } else {
            publish(phase: "settle", height: next, target: next, durationMs: 0, easing: "")
        }
    }

    private func handleDidChange(endFrame: CGRect?, isLocal: Bool, forceZero: Bool = false) {
        guard isLocal else { return }
        let next = overlap(for: endFrame, forceZero: forceZero)
        currentOverlap = next
        guard managed else { return }
        if let scrollView = webView?.scrollView { resetScrollOffsetIfNeeded(scrollView) }
        publish(phase: "end", height: next, target: next, durationMs: 0, easing: "")
    }

    func updatePageZoom(_ scale: CGFloat) {
        let safeScale = max(0.1, scale)
        guard abs(pageZoom - safeScale) > 0.0001 else { return }
        pageZoom = safeScale
        refreshSafeArea()
    }

    func refreshSafeArea() {
        guard managed, let view = webView, view.window != nil else { return }
        let safeBottom = max(0, view.safeAreaInsets.bottom)
        if currentOverlap > 0 || safeBottom > 0 || lastPublishedSafeBottom > 0 {
            publish(phase: "settle", height: currentOverlap, target: currentOverlap, durationMs: 0, easing: "")
        }
    }

    private func publish(phase: String, height: CGFloat, target: CGFloat, durationMs: Int, easing: String) {
        guard let view = webView else { return }
        let zoom = max(0.1, pageZoom)
        let safeBottom = max(0, view.safeAreaInsets.bottom) / zoom
        lastPublishedSafeBottom = safeBottom
        let h = String(format: "%.2f", Double(height / zoom))
        let t = String(format: "%.2f", Double(target / zoom))
        let s = String(format: "%.2f", Double(safeBottom))
        let script = "window.weqRemoteKeyboard={phase:'\(phase)',height:\(h),target:\(t),durationMs:\(durationMs),easing:'\(easing)',safeBottom:\(s)};window.dispatchEvent(new Event('weq-remote-keyboard'));"
        view.evaluateJavaScript(script, completionHandler: nil)
    }
}

@MainActor
final class RemoteWebSession: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    static let windowLayoutScript = """
    window.webkit.messageHandlers.weqWindowLayout.postMessage('ready');
    """
    static let keyboardInitScript = """
    window.weqRemoteKeyboard=window.weqRemoteKeyboard||{phase:'settle',height:0,target:0,durationMs:0,easing:''};
    """
    static let connectionHealthScript: String = {
        guard let url = Bundle.main.url(forResource: "web-connection-health", withExtension: "js") else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }()
    static let externalLinksScript = """
    (function(){
        if(window.__weqRemoteExternalLinks)return;
        window.__weqRemoteExternalLinks=true;
        window.weqRemoteLinks=Object.assign({},window.weqRemoteLinks,{open:function(url){window.webkit.messageHandlers.weqLinks.postMessage(String(url));}});
        var original=window.open;
        window.open=function(url,target,features){
            if(url&&url!=='about:blank'){
                try{
                    var parsed=new URL(url,location.href);
                    if(parsed.origin!==location.origin&&/^(https?:|mailto:|tel:|tencent:|mqqapi:)$/.test(parsed.protocol)){
                        window.weqRemoteLinks.open(parsed.href);
                        return null;
                    }
                }catch(error){return null;}
            }
            return original.call(window,url,target,features);
        };
    })();
    """
    let view: WKWebView
    let endpoint: URL
    private let startupURL: URL
    let localCache: RemoteLocalCache?
    var onNetworkPreference: ((String) -> Void)?
    private let fingerprint: String?
    private var themeAccent: String
    private var pageZoomPercent: Int
    private var appliedSafeAreaInsets: RemotePageZoom.SafeAreaInsets?
    private var downloads: [ObjectIdentifier: (WKDownload, URL, UUID?)] = [:]
    private var closed = false
    private var startupTimeout: Task<Void, Never>?
    private var startupFinished = false
    private var navigationGeneration = 0
    private static let menuObserver: String? = Bundle.main.url(forResource: "web-menu-handoff", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    private var windowLayout = RemoteWindowLayout()
    private var keyboard: RemoteKeyboardController?
    private var nativeMedia: RemoteNativeMedia?
    private var qqImages: RemoteQqImageHandler?
    private var dialogQueue: [(id: UUID, alert: UIAlertController, cancel: () -> Void)] = []
    private var activeDialog: (id: UUID, alert: UIAlertController, cancel: () -> Void)?
    // 正式页面准备完成才切到全屏；HTML 加载完成仍留在首页。
    var onReady: (() -> Void)?
    var onFailure: ((Error) -> Void)?
    var onLoading: (() -> Void)?
    var onProgress: ((String) -> Void)?
    var onDownload: ((WebDownloadProgress?) -> Void)?
    var onDevelopmentProgress: ((WebDevelopmentProgress) -> Void)?
    var onMenu: (() -> Void)?
    var onReloadRelease: (() -> Void)?
    var onMenuReady: ((Bool) -> Void)?
    var onThemeMode: ((String) -> Void)?
    var onConnectionFailure: (() -> Void)?

    func updateConnectionHealth(warning: ConnectionHealth.Warning?, recovery: Int, foreground: Int, pinned: Bool = false) {
        guard !closed else { return }
        let state = warning == .network ? "network" : warning == .connection ? "connection" : "connected"
        view.evaluateJavaScript("window.weqRemoteConnection={state:'\(state)',recovery:\(recovery),foreground:\(foreground),pinned:\(pinned ? "true" : "false")};window.dispatchEvent(new Event('weq-remote-connection'));", completionHandler: nil)
    }

    func updateWindowLayout(_ layout: RemoteWindowLayout) {
        guard !closed, layout != windowLayout else { return }
        windowLayout = layout
        publishWindowLayout()
    }

    fileprivate func publishWindowLayout(completion: (() -> Void)? = nil) {
        guard !closed else { return }
        let scaled = windowLayout.scaled(by: RemotePageZoom.scale(for: pageZoomPercent))
        view.evaluateJavaScript("window.weqRemoteWindowLayout=\(scaled.json);window.dispatchEvent(new Event('weq-remote-window-layout'));", completionHandler: { _, _ in completion?() })
    }

    fileprivate func setKeyboardManaged(_ managed: Bool) {
        guard !closed else { return }
        keyboard?.setManaged(managed)
    }

    func updateNetworkCost(_ cost: RemoteNetworkCost) {
        guard !closed else { return }
        updateDocumentSetting(prefix: "window.weqRemoteNetworkCost=", script: cost.script)
    }

    private static let themeAccentPrefix = "window.weqRemoteThemeAccent="

    private static func themeAccentScript(_ accent: String) -> String {
        "\(themeAccentPrefix)'\(RemoteThemeAccent.normalized(accent) ?? "")';window.dispatchEvent(new Event('weq-remote-theme-accent'));"
    }

    func updateThemeAccent(_ accent: String) {
        guard !closed, accent != themeAccent else { return }
        themeAccent = accent
        updateDocumentSetting(prefix: Self.themeAccentPrefix, script: Self.themeAccentScript(accent))
    }

    private func currentSafeAreaInsets() -> RemotePageZoom.SafeAreaInsets? {
        guard view.window != nil else { return appliedSafeAreaInsets }
        let insets = view.safeAreaInsets
        return RemotePageZoom.SafeAreaInsets(
            top: Double(max(0, insets.top)),
            right: Double(max(0, insets.right)),
            bottom: Double(max(0, insets.bottom)),
            left: Double(max(0, insets.left))
        )
    }

    private func pageZoomScript() -> String {
        RemotePageZoom.documentScript(percent: pageZoomPercent, safeAreaInsets: appliedSafeAreaInsets)
    }

    private func handleSafeAreaInsetsChange() {
        guard !closed else { return }
        let next = currentSafeAreaInsets()
        guard next != appliedSafeAreaInsets else { return }
        appliedSafeAreaInsets = next
        if pageZoomPercent != RemotePageZoom.defaultPercent {
            updateDocumentSetting(prefix: RemotePageZoom.scriptPrefix, script: pageZoomScript())
        }
        keyboard?.refreshSafeArea()
    }

    func updatePageZoomPercent(_ percent: Int) {
        let clamped = RemotePageZoom.clamped(percent)
        guard !closed, clamped != pageZoomPercent else { return }
        pageZoomPercent = clamped
        appliedSafeAreaInsets = currentSafeAreaInsets()
        updateDocumentSetting(prefix: RemotePageZoom.scriptPrefix, script: pageZoomScript())
        let zoom = CGFloat(RemotePageZoom.scale(for: clamped))
        keyboard?.updatePageZoom(zoom)
        if windowLayout.width > 0 && windowLayout.height > 0 {
            publishWindowLayout()
        }
    }

    private func replaceDocumentSettingScript(prefix: String, script: String) {
        let content = view.configuration.userContentController
        let scripts = content.userScripts.filter { !$0.source.hasPrefix(prefix) }
        content.removeAllUserScripts()
        content.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        for existing in scripts { content.addUserScript(existing) }
    }

    private func updateDocumentSetting(prefix: String, script: String) {
        replaceDocumentSettingScript(prefix: prefix, script: script)
        view.evaluateJavaScript(script, completionHandler: nil)
    }

    init(configuration: WKWebViewConfiguration, endpoint: URL, startupURL: URL? = nil, fingerprint: String? = nil, networkCost: RemoteNetworkCost = .unknown, businessCache: RemoteBusinessCache? = nil, imageGateway: Int32 = 0, localCache: RemoteLocalCache? = nil, themeAccent: String = "", pageZoomPercent: Int = RemotePageZoom.defaultPercent) {
        self.endpoint = endpoint
        self.startupURL = startupURL ?? endpoint
        self.fingerprint = fingerprint
        self.localCache = localCache
        self.themeAccent = themeAccent
        self.pageZoomPercent = RemotePageZoom.clamped(pageZoomPercent)
        // 网页背景已有 playsinline；iPhone 还需在创建 WebView 前允许页内播放。
        configuration.allowsInlineMediaPlayback = true
        configuration.applicationNameForUserAgent = "WeQRemote"
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = RemoteWebView(frame: .zero, configuration: configuration)
        view = webView
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        super.init()
        webView.onSafeAreaInsetsChange = { [weak self] in self?.handleSafeAreaInsetsChange() }
        configuration.userContentController.addUserScript(WKUserScript(
            source: pageZoomScript(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(WKUserScript(
            source: networkCost.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.themeAccentScript(themeAccent), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let capture = RemoteCaptureHandler()
        capture.owner = self
        configuration.userContentController.add(capture, name: "weqCapture")
        let shell = RemoteShellHandler()
        shell.owner = self
        configuration.userContentController.add(shell, name: "weqShell")
        let links = RemoteExternalLinkHandler()
        links.owner = self
        configuration.userContentController.add(links, name: "weqLinks")
        if let businessCache {
            let cache = RemoteBusinessCacheHandler(cache: businessCache)
            cache.owner = self
            configuration.userContentController.addScriptMessageHandler(cache, contentWorld: .page, name: "weqBusinessCache")
            configuration.userContentController.addUserScript(WKUserScript(
                source: "window.weqRemoteBusinessRecords=1;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let images = RemoteQqImageHandler(gateway: imageGateway)
        images.owner = self
        qqImages = images
        configuration.userContentController.addScriptMessageHandler(images, contentWorld: .page, name: "weqQqImage")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.weqRemoteDressImages=true;window.weqRemoteBinaryImages=\(imageGateway != 0);",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.externalLinksScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let startup = RemoteStartupHandler()
        startup.owner = self
        configuration.userContentController.add(startup, name: "weqStartup")
        let resources = RemoteResourceHandler()
        resources.owner = self
        configuration.userContentController.add(resources, name: "weqResources")
        configuration.userContentController.add(resources, name: "weqDevelopmentResources")
        let connection = RemoteConnectionHandler()
        connection.owner = self
        configuration.userContentController.add(connection, name: "weqConnection")
        let windowLayout = RemoteWindowLayoutHandler()
        windowLayout.owner = self
        configuration.userContentController.add(windowLayout, name: "weqWindowLayout")
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.windowLayoutScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let keyboardHandler = RemoteKeyboardHandler()
        keyboardHandler.owner = self
        configuration.userContentController.add(keyboardHandler, name: "weqKeyboard")
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.keyboardInitScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        keyboard = RemoteKeyboardController(webView: view)
        keyboard?.updatePageZoom(CGFloat(RemotePageZoom.scale(for: self.pageZoomPercent)))
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.connectionHealthScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if let url = Bundle.main.url(forResource: "web-startup-progress", withExtension: "js"),
           let source = try? String(contentsOf: url, encoding: .utf8) {
            configuration.userContentController.addUserScript(WKUserScript(
                source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.addEventListener('weq-remote-startup',function(){if(window.weqRemoteStartup)window.webkit.messageHandlers.weqStartup.postMessage(window.weqRemoteStartup)});",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.weqRemoteConnection={state:'connected',foreground:0};window.weqRemoteShell={openMenu:function(){window.webkit.messageHandlers.weqShell.postMessage('menu')},reloadRelease:function(){window.webkit.messageHandlers.weqShell.postMessage('reload')},connectionFailed:function(){window.webkit.messageHandlers.weqConnection.postMessage('failed')}};",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if endpoint.scheme == "http" {
            let media = RemoteNativeMedia(view: view, endpoint: endpoint)
            nativeMedia = media
            configuration.userContentController.add(media, name: "weqMedia")
            configuration.userContentController.addUserScript(WKUserScript(
                source: RemoteNativeMedia.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = false
        view.isInspectable = false
        // 全屏网页由页面自己的 env(safe-area-inset-*) 处理系统区域，WebView 不再额外内缩。
        view.scrollView.contentInsetAdjustmentBehavior = .never
    }

    func localCacheChanged(cleared: Bool) {
        guard !closed, let url = view.url, RemoteWebPolicy.sameOrigin(url, endpoint: endpoint) else { return }
        view.evaluateJavaScript("""
            if (typeof window.weqLocalCacheChanged === 'function') { window.weqLocalCacheChanged(\(cleared)); true } else { false }
            """) { [weak self] result, _ in
            guard cleared, (result as? Bool) != true, let self, !self.closed,
                  self.view.url == url else { return }
            self.view.reload()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !closed else { return }
        webView.evaluateJavaScript("if(window.weqRemoteStartup)window.webkit.messageHandlers.weqStartup.postMessage(window.weqRemoteStartup)", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !closed else { return }
        if pageZoomPercent != RemotePageZoom.defaultPercent {
            appliedSafeAreaInsets = currentSafeAreaInsets()
            if appliedSafeAreaInsets != nil {
                updateDocumentSetting(prefix: RemotePageZoom.scriptPrefix, script: pageZoomScript())
            }
        }
        if windowLayout.width > 0 && windowLayout.height > 0 {
            publishWindowLayout()
        }
        if let source = Self.menuObserver, let url = webView.url, RemoteWebPolicy.sameOrigin(url, endpoint: endpoint) {
            webView.evaluateJavaScript("\(source)\n(function(ready){window.webkit.messageHandlers.weqShell.postMessage({menuRevision:\(navigationGeneration),menuReady:ready});});", completionHandler: nil)
        }
        guard !startupFinished else { return }
        webView.evaluateJavaScript("if(window.weqRemoteDevelopmentResources)window.webkit.messageHandlers.weqDevelopmentResources.postMessage(window.weqRemoteDevelopmentResources)", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationGeneration += 1
        keyboard?.setManaged(false)
        cancelWebDialogs()
        nativeMedia?.stopAll()
        startupFinished = false
        onDownload?(nil)
        onLoading?()
        onProgress?(WebDownloadProgress.loadingMessage)
        startupTimeout?.cancel()
        startupTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            self?.failStartup(.timeout)
        }
    }

    private func failStartup(_ error: RemoteWebStartupError) {
        guard !closed, !startupFinished else { return }
        startupFinished = true
        startupTimeout?.cancel()
        onFailure?(error)
    }

    func receiveStartup(_ state: String, message: String?) {
        guard !closed, !startupFinished else { return }
        if state == "loading" {
            if let message, !message.isEmpty { onProgress?(String(message.prefix(100))) }
        } else if state == "ready" || state == "action-required" {
            startupFinished = true
            startupTimeout?.cancel()
            if view.url == nil || (windowLayout.width > 0 && windowLayout.height > 0 && !windowLayout.hasCornerOverlap) {
                onReady?()
            } else {
                // 首次显示前补发几何值，并等待网页布局提交；不重建 WebView。
                let generation = navigationGeneration
                publishWindowLayout { [weak self] in
                    guard let self, !self.closed, generation == self.navigationGeneration else { return }
                    self.view.callAsyncJavaScript("await new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))); return true;", arguments: [:], in: nil, in: .page) { [weak self] _ in
                        guard let self, !self.closed, generation == self.navigationGeneration else { return }
                        self.onReady?()
                    }
                }
            }
        } else if state == "error" {
            failStartup(.reported(message.flatMap { $0.isEmpty ? nil : String($0.prefix(500)) }))
        }
    }

    func receiveDownload(_ progress: WebDownloadProgress) {
        guard !closed, !startupFinished else { return }
        onDownload?(progress)
    }

    func receiveDevelopmentProgress(_ progress: WebDevelopmentProgress) {
        guard !closed, !startupFinished else { return }
        onDevelopmentProgress?(progress)
    }

    fileprivate func openMenu() {
        guard !closed else { return }
        onMenu?()
    }

    fileprivate func reloadRelease() {
        guard !closed else { return }
        onReloadRelease?()
    }

    func reloadReleaseFailed() {
        guard !closed, let url = view.url, RemoteWebPolicy.sameOrigin(url, endpoint: endpoint) else { return }
        view.evaluateJavaScript("window.dispatchEvent(new Event('weq-remote-reload-failed'));", completionHandler: nil)
    }

    func reloadStartup() {
        guard !closed else { return }
        navigationGeneration += 1
        onLoading?()
        view.load(URLRequest(url: startupURL))
    }

    func receiveMenuReady(revision: Int, ready: Bool) {
        guard !closed, revision == navigationGeneration else { return }
        onMenuReady?(ready)
    }

    func reload() {
        guard !closed else { return }
        navigationGeneration += 1
        onLoading?()
        if view.reload() == nil { view.load(URLRequest(url: startupURL)) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !closed else { return }
        onFailure?(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !closed else { return }
        onFailure?(error)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard fingerprint != nil else { completionHandler(.performDefaultHandling, nil); return }
        if let credential = pinnedCredential(challenge, endpoint: endpoint, fingerprint: fingerprint) { completionHandler(.useCredential, credential) }
        else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !closed, let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if RemoteWebPolicy.resource(url, endpoint: endpoint) {
            decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
            return
        }
        if RemoteWebPolicy.inlineDocument(
            url, endpoint: endpoint,
            mainFrameSource: navigationAction.sourceFrame.isMainFrame ? navigationAction.sourceFrame.request.url : nil,
            targetsSubframe: navigationAction.targetFrame?.isMainFrame == false
        ) {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil {
            openExternal(url)
        }
    }

    private func sameOrigin(_ url: URL) -> Bool {
        RemoteWebPolicy.sameOrigin(url, endpoint: endpoint)
    }

    private func openExternal(_ url: URL) {
        guard !closed, RemoteWebPolicy.external(url) else { return }
        UIApplication.shared.open(url)
    }

    fileprivate func openRemoteLink(_ value: String) {
        guard let url = URL(string: value), !sameOrigin(url) else { return }
        openExternal(url)
    }

    private func enqueueWebDialog(_ alert: UIAlertController, id: UUID, cancel: @escaping () -> Void) {
        guard !closed, view.window != nil else { cancel(); return }
        dialogQueue.append((id, alert, cancel))
        showNextWebDialog()
    }

    private func showNextWebDialog() {
        guard !closed, activeDialog == nil, !dialogQueue.isEmpty else { return }
        guard var presenter = view.window?.rootViewController else { cancelWebDialogs(); return }
        while let presented = presenter.presentedViewController { presenter = presented }
        let next = dialogQueue.removeFirst()
        activeDialog = next
        presenter.present(next.alert, animated: true)
    }

    private func finishWebDialog(_ id: UUID) {
        guard activeDialog?.id == id else { return }
        let alert = activeDialog?.alert
        activeDialog = nil
        alert?.dismiss(animated: true) { [weak self] in self?.showNextWebDialog() }
    }

    private func cancelWebDialogs() {
        let active = activeDialog
        let pending = dialogQueue
        activeDialog = nil; dialogQueue.removeAll()
        active?.cancel()
        active?.alert.dismiss(animated: false)
        for item in pending { item.cancel() }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let id = UUID(), result = WebDialogCompletion<Void>(cancelled: ()) { completionHandler() }
        let alert = UIAlertController(title: "WeQ", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { [weak self] _ in
            result.finish(()); self?.finishWebDialog(id)
        })
        enqueueWebDialog(alert, id: id, cancel: result.cancel)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let id = UUID(), result = WebDialogCompletion<Bool>(cancelled: false, callback: completionHandler)
        let alert = UIAlertController(title: "WeQ", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            result.cancel(); self?.finishWebDialog(id)
        })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self] _ in
            result.finish(true); self?.finishWebDialog(id)
        })
        enqueueWebDialog(alert, id: id, cancel: result.cancel)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let id = UUID(), result = WebDialogCompletion<String?>(cancelled: nil, callback: completionHandler)
        let alert = UIAlertController(title: "WeQ", message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
            result.cancel(); self?.finishWebDialog(id)
        })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak self, weak alert] _ in
            result.finish(alert?.textFields?.first?.text ?? ""); self?.finishWebDialog(id)
        })
        enqueueWebDialog(alert, id: id, cancel: result.cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !closed, let url = navigationAction.request.url else { return nil }
        if sameOrigin(url) { webView.load(navigationAction.request) }
        else { openExternal(url) }
        return nil
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let allowed = !closed && origin.protocol == endpoint.scheme && origin.host == endpoint.host
            && (origin.port == 0 ? (origin.protocol == "https" ? 443 : 80) : origin.port) == (endpoint.port ?? (endpoint.scheme == "https" ? 443 : 80))
        decisionHandler(allowed ? .prompt : .deny)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame, let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
            decisionHandler(.cancel)
            onFailure?(RemoteError.http(http.statusCode))
            return
        }
        let attachment = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true
        decisionHandler(!closed && (attachment || !response.canShowMIMEType) ? .download : closed ? .cancel : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard !closed else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        if fingerprint == nil { completionHandler(.performDefaultHandling, nil) }
        else if let credential = pinnedCredential(challenge, endpoint: endpoint, fingerprint: fingerprint) { completionHandler(.useCredential, credential) }
        else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        decisionHandler(!closed && request.url.map(sameOrigin) == true ? .allow : .cancel)
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        guard !closed else { completionHandler(nil); return }
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("weq-download-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let name = (suggestedFilename as NSString).lastPathComponent
            let target = directory.appendingPathComponent(name.isEmpty || name == "." || name == ".." ? "download" : name)
            let task = response.url.flatMap { url -> UUID? in
                guard sameOrigin(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      let id = components.queryItems?.first(where: { $0.name == "weqTaskDownload" })?.value else { return nil }
                return UUID(uuidString: id)
            }
            downloads[ObjectIdentifier(download)] = (download, target, task)
            completionHandler(target)
        } catch { completionHandler(nil); showDownloadError() }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let (_, file, task) = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        shareFile(file, task: task)
    }

    private func shareFile(_ file: URL, task: UUID? = nil) {
        guard !closed, var presenter = view.window?.rootViewController else { removeDownload(file); return }
        while let presented = presenter.presentedViewController { presenter = presented }
        let share = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = view
        share.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        share.completionWithItemsHandler = { [weak self] activity, completed, _, error in
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            guard let self, !self.closed, let task, completed, error == nil,
                  activity == .saveToCameraRoll || activity?.rawValue.hasSuffix(".SaveToFiles") == true,
                  let url = self.view.url, self.sameOrigin(url) else { return }
            let id = task.uuidString.lowercased()
            self.view.evaluateJavaScript("window.dispatchEvent(new CustomEvent('weq-remote-task-download-saved',{detail:'\(id)'}))", completionHandler: nil)
        }
        presenter.present(share, animated: true)
    }

    fileprivate func capture(_ id: String) {
        guard !closed else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = view.bounds
        configuration.afterScreenUpdates = true
        view.takeSnapshot(with: configuration) { [weak self] image, _ in
            guard let self, !self.closed else { return }
            do {
                guard let png = image?.pngData() else { throw RemoteError.response }
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("weq-download-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let file = directory.appendingPathComponent("WeQ-screenshot.png")
                do { try png.write(to: file, options: .atomic) }
                catch { try? FileManager.default.removeItem(at: directory); throw error }
                self.captureResult(id, ok: true)
                self.shareFile(file)
            } catch { self.captureResult(id, ok: false) }
        }
    }

    private func captureResult(_ id: String, ok: Bool) {
        let payload: [String: Any] = ["id": id, "ok": ok, "delivery": "native", "error": ok ? "" : "无法生成截图"]
        guard let data = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: data, encoding: .utf8) else { return }
        view.evaluateJavaScript("window.dispatchEvent(new CustomEvent('weq-remote-capture-result',{detail:\(json)}))", completionHandler: nil)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let (_, file, _) = downloads.removeValue(forKey: ObjectIdentifier(download)) { removeDownload(file) }
        if !closed { showDownloadError() }
    }

    private func showDownloadError() {
        guard var presenter = view.window?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        guard !(presenter is UIAlertController) else { return }
        let alert = UIAlertController(title: "文件未保存", message: "下载失败，请检查连接后重新下载。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        presenter.present(alert, animated: true)
    }

    private func removeDownload(_ file: URL) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    func close() {
        closed = true
        cancelWebDialogs()
        nativeMedia?.close()
        nativeMedia = nil
        keyboard?.close()
        keyboard = nil
        qqImages?.close()
        qqImages = nil
        startupTimeout?.cancel()
        startupTimeout = nil
        for (_, (download, file, _)) in downloads { download.cancel { _ in }; removeDownload(file) }
        downloads.removeAll()
        view.stopLoading()
        // 关闭时允许清空页面，避免来源限制拦住 about:blank，残留旧会话画面。
        (view as? RemoteWebView)?.onSafeAreaInsetsChange = nil
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqCapture")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqShell")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqLinks")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqBusinessCache", contentWorld: .page)
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqQqImage", contentWorld: .page)
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqStartup")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqResources")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqDevelopmentResources")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqConnection")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqWindowLayout")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqKeyboard")
        view.configuration.userContentController.removeScriptMessageHandler(forName: "weqMedia")
        onReady = nil
        onFailure = nil
        onLoading = nil
        onDevelopmentProgress = nil
        onProgress = nil
        onDownload = nil
        onMenu = nil
        onReloadRelease = nil
        onMenuReady = nil
        onThemeMode = nil
        onConnectionFailure = nil
        view.loadHTMLString("", baseURL: nil)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        reload()
    }
}

struct WebContainer: View {
    let session: RemoteWebSession
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        GeometryReader { geometry in
            if #available(iOS 26.0, *) {
                let leading = geometry.containerCornerInsets.topLeading
                let trailing = geometry.containerCornerInsets.topTrailing
                let left = direction == .leftToRight ? leading : trailing
                let right = direction == .leftToRight ? trailing : leading
                RemoteWebContent(session: session, layout: RemoteWindowLayout(
                    width: geometry.size.width, height: geometry.size.height,
                    topLeft: .init(width: left.width, height: left.height),
                    topRight: .init(width: right.width, height: right.height)))
            } else {
                RemoteWebContent(session: session, layout: RemoteWindowLayout(
                    width: geometry.size.width, height: geometry.size.height))
            }
        }
    }
}

private struct RemoteWebContent: UIViewRepresentable {
    let session: RemoteWebSession
    let layout: RemoteWindowLayout
    func makeUIView(context: Context) -> WKWebView { session.view }
    func updateUIView(_ uiView: WKWebView, context: Context) { session.updateWindowLayout(layout) }
}
