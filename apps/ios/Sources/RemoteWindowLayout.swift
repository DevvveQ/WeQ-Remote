import Foundation

struct RemoteWindowLayout: Codable, Equatable {
    struct Corner: Codable, Equatable {
        var width: Double = 0
        var height: Double = 0
    }

    var width: Double = 0
    var height: Double = 0
    var topLeft = Corner()
    var topRight = Corner()

    var hasCornerOverlap: Bool {
        (topLeft.width > 0 && topLeft.height > 0) || (topRight.width > 0 && topRight.height > 0)
    }

    func scaled(by pageZoom: Double) -> RemoteWindowLayout {
        guard pageZoom.isFinite, pageZoom > 0, abs(pageZoom - 1) > 0.0001 else { return self }
        return RemoteWindowLayout(
            width: width / pageZoom,
            height: height / pageZoom,
            topLeft: .init(width: topLeft.width / pageZoom, height: topLeft.height / pageZoom),
            topRight: .init(width: topRight.width / pageZoom, height: topRight.height / pageZoom)
        )
    }

    var json: String {
        guard let data = try? JSONEncoder().encode(self) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}
