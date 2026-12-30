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
}
