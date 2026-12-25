import CoreGraphics
import Foundation
import ImageIO
import Vision

enum QRCodeImageError: LocalizedError, Equatable {
    case unreadableImage
    case notFound
    case notWeQInvitation
    case invalidInvitation(String)

    var errorDescription: String? {
        switch self {
        case .unreadableImage:
            return "无法读取所选图片，请重试。"
        case .notFound:
            return "未在图片中识别到二维码，请确认图片清晰且包含完整配对码。"
        case .notWeQInvitation:
            return "图片中的二维码不是有效的 WeQ Remote 配对码。"
        case .invalidInvitation(let detail):
            return detail
        }
    }
}

enum QRCodeImageDecoder {
    private static let initialMaxPixelSize = 2048
    private static let highResMaxPixelSize = 4096

    static func decodePairingInvitation(from data: Data) -> Result<String, QRCodeImageError> {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return .failure(.unreadableImage)
        }

        let originalMaxDim = maxPixelDimension(of: source)
        guard let firstImage = thumbnailImage(from: source, maxPixelSize: initialMaxPixelSize) else {
            return .failure(.unreadableImage)
        }

        let firstResult = pickInvitation(from: detectQRPayloads(in: firstImage))
        if case .success = firstResult {
            return firstResult!
        }

        if originalMaxDim > initialMaxPixelSize,
           let highResImage = thumbnailImage(from: source, maxPixelSize: highResMaxPixelSize) {
            let secondResult = pickInvitation(from: detectQRPayloads(in: highResImage))
            if case .success = secondResult {
                return secondResult!
            }
            if let secondResult {
                return secondResult
            }
        }

        return firstResult ?? .failure(.notFound)
    }

    private static func maxPixelDimension(of source: CGImageSource) -> Int {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return 0
        }
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        return max(width, height)
    }

    private static func thumbnailImage(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func detectQRPayloads(in image: CGImage) -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        let observations = request.results ?? []
        return observations.compactMap { $0.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func pickInvitation(from payloads: [String]) -> Result<String, QRCodeImageError>? {
        guard !payloads.isEmpty else { return nil }
        for payload in payloads {
            if (try? PairingInvitation(payload)) != nil {
                return .success(payload)
            }
        }
        for payload in payloads where payload.lowercased().hasPrefix("weq-remote://") {
            do {
                _ = try PairingInvitation(payload)
                return .success(payload)
            } catch {
                return .failure(.invalidInvitation(error.localizedDescription))
            }
        }
        return .failure(.notWeQInvitation)
    }
}
