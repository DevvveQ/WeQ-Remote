import XCTest
@testable import WeQRemote

final class RemotePageZoomTests: XCTestCase {
    func testClampsOutOfRangeValuesAndFormatsPercent() {
        XCTAssertEqual(RemotePageZoom.clamped(0), RemotePageZoom.minPercent)
        XCTAssertEqual(RemotePageZoom.clamped(69), 70)
        XCTAssertEqual(RemotePageZoom.clamped(70), 70)
        XCTAssertEqual(RemotePageZoom.clamped(100), 100)
        XCTAssertEqual(RemotePageZoom.clamped(150), 150)
        XCTAssertEqual(RemotePageZoom.clamped(220), 150)
        XCTAssertEqual(RemotePageZoom.label(for: 85), "85%")
        XCTAssertEqual(RemotePageZoom.label(for: 200), "150%")
    }

    func testScalesNativeMetricsIntoZoomedCssPixels() {
        XCTAssertEqual(RemotePageZoom.scale(for: 80), 0.8, accuracy: 0.0001)
        XCTAssertEqual(RemotePageZoom.scale(for: 125), 1.25, accuracy: 0.0001)
        XCTAssertEqual(RemotePageZoom.toCss(300, percent: 100), 300, accuracy: 0.001)
        XCTAssertEqual(RemotePageZoom.toCss(300, percent: 80), 375, accuracy: 0.001)
        XCTAssertEqual(RemotePageZoom.toCss(300, percent: 125), 240, accuracy: 0.001)
        XCTAssertEqual(RemotePageZoom.toCss(-10, percent: 80), 0, accuracy: 0.001)
    }

    func testViewportContentUsesDynamicScaleWithoutFixedWidthWhenZoomed() {
        XCTAssertEqual(
            RemotePageZoom.viewportContent(for: 100),
            "width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover"
        )
        XCTAssertEqual(
            RemotePageZoom.viewportContent(for: 70),
            "initial-scale=0.70, minimum-scale=0.70, maximum-scale=0.70, user-scalable=no, viewport-fit=cover"
        )
        XCTAssertEqual(
            RemotePageZoom.viewportContent(for: 150),
            "initial-scale=1.50, minimum-scale=1.50, maximum-scale=1.50, user-scalable=no, viewport-fit=cover"
        )
        XCTAssertEqual(
            RemotePageZoom.viewportContent(for: 200, cover: false),
            "initial-scale=1.50, minimum-scale=1.50, maximum-scale=1.50, user-scalable=no"
        )
        XCTAssertEqual(
            RemotePageZoom.viewportContent(for: 10, cover: false),
            "initial-scale=0.70, minimum-scale=0.70, maximum-scale=0.70, user-scalable=no"
        )
    }

    func testDocumentScriptPublishesZoomScaleAndScalesSafeAreaInsets() {
        let insets = RemotePageZoom.SafeAreaInsets(top: 59, right: 0, bottom: 34, left: 0)
        let zoomedOut = RemotePageZoom.documentScript(percent: 70, safeAreaInsets: insets)
        XCTAssertTrue(zoomedOut.hasPrefix(RemotePageZoom.scriptPrefix))
        XCTAssertTrue(zoomedOut.contains("window.weqRemotePageZoom=0.70;"))
        XCTAssertTrue(zoomedOut.contains("initial-scale=0.70, minimum-scale=0.70, maximum-scale=0.70, user-scalable=no, viewport-fit=cover"))
        XCTAssertTrue(zoomedOut.contains("root.style.setProperty('--weq-safe-top','84.29px');"))
        XCTAssertTrue(zoomedOut.contains("root.style.setProperty('--weq-safe-bottom','48.57px');"))
        XCTAssertTrue(zoomedOut.contains("window.__weqRemotePageZoomCleanup"))
        XCTAssertTrue(zoomedOut.contains("removeEventListener('DOMContentLoaded'"))
        XCTAssertTrue(zoomedOut.contains("obs.observe(document,"))

        let defaultScript = RemotePageZoom.documentScript(percent: 100, safeAreaInsets: insets)
        XCTAssertTrue(defaultScript.contains("window.weqRemotePageZoom=1.00;"))
        XCTAssertTrue(defaultScript.contains("root.style.removeProperty('--weq-safe-top');"))
        XCTAssertTrue(defaultScript.contains("root.style.removeProperty('--weq-safe-bottom');"))

        let pendingInsets = RemotePageZoom.documentScript(percent: 85, safeAreaInsets: nil)
        XCTAssertFalse(pendingInsets.contains("--weq-safe-top"))
    }
}
