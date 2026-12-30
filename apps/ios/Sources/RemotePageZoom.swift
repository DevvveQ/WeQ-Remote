import Foundation

enum RemotePageZoom {
    static let minPercent = 70
    static let maxPercent = 150
    static let defaultPercent = 100

    static func clamped(_ value: Int) -> Int {
        min(maxPercent, max(minPercent, value))
    }

    static func scale(for percent: Int) -> Double {
        Double(clamped(percent)) / 100.0
    }

    static func toCss(_ nativeValue: Double, percent: Int) -> Double {
        guard nativeValue.isFinite, nativeValue > 0 else { return 0 }
        return nativeValue / scale(for: percent)
    }

    static func label(for percent: Int) -> String {
        "\(clamped(percent))%"
    }
}
