//
//  AIImagePayloadOptimizer.swift
//  ExcalidrawZ
//

import CoreGraphics
import Foundation

import UIKit

enum AIImagePayloadOptimizer {
    struct Payload {
        let data: Data
        let mimeType: String
    }

    private enum Policy {
        static let maxLongEdge: CGFloat = 2048
        static let fallbackLongEdges: [CGFloat] = [2048, 1536, 1280, 1024]
        static let preferredMaxBytes = 1_500_000
        static let jpegQualities: [CGFloat] = [0.82, 0.72, 0.62]
    }

    static func optimize(_ image: UIImage) -> Payload? {
        let hasAlpha = uiImageHasAlpha(image)

        if hasAlpha,
           let resized = resizedUIImage(image, maxLongEdge: Policy.maxLongEdge, keepsAlpha: true),
           let data = resized.pngData(),
           data.count <= Policy.preferredMaxBytes {
            return Payload(data: data, mimeType: "image/png")
        }

        return bestJPEGPayload(from: image)
    }

    static func optimize(data: Data, mimeType: String?) -> Payload? {
        guard isOptimizableImageMIMEType(mimeType) else { return nil }
        guard let image = UIImage(data: data) else { return nil }
        return optimize(image)
    }

    static func dataURL(from payload: Payload) -> String {
        "data:\(payload.mimeType);base64,\(payload.data.base64EncodedString())"
    }

    private static func isOptimizableImageMIMEType(_ mimeType: String?) -> Bool {
        switch mimeType?.lowercased() {
            case "image/png", "image/jpeg", "image/jpg", "image/heic", "image/heif", "image/tiff":
                return true
            default:
                return false
        }
    }

    private static func bestJPEGPayload(from image: UIImage) -> Payload? {
        var fallback: Data?
        for longEdge in Policy.fallbackLongEdges {
            guard let resized = resizedUIImage(image, maxLongEdge: longEdge, keepsAlpha: false) else {
                continue
            }
            for quality in Policy.jpegQualities {
                guard let data = resized.jpegData(compressionQuality: quality) else { continue }
                fallback = data
                if data.count <= Policy.preferredMaxBytes {
                    return Payload(data: data, mimeType: "image/jpeg")
                }
            }
        }
        return fallback.map { Payload(data: $0, mimeType: "image/jpeg") }
    }

    private static func resizedUIImage(
        _ image: UIImage,
        maxLongEdge: CGFloat,
        keepsAlpha: Bool
    ) -> UIImage? {
        let sourcePixelSize = orientedPixelSize(for: image)
        let sourceLongEdge = max(sourcePixelSize.width, sourcePixelSize.height)
        let scale = min(1, maxLongEdge / max(sourceLongEdge, 1))
        let targetSize = CGSize(
            width: max(1, (sourcePixelSize.width * scale).rounded()),
            height: max(1, (sourcePixelSize.height * scale).rounded())
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !keepsAlpha
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { context in
            if !keepsAlpha {
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: targetSize))
            }
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    private static func orientedPixelSize(for image: UIImage) -> CGSize {
        guard let cgImage = image.cgImage else {
            return CGSize(
                width: image.size.width * image.scale,
                height: image.size.height * image.scale
            )
        }

        let size = CGSize(width: cgImage.width, height: cgImage.height)
        switch image.imageOrientation {
            case .left, .leftMirrored, .right, .rightMirrored:
                return CGSize(width: size.height, height: size.width)
            default:
                return size
        }
    }

    private static func uiImageHasAlpha(_ image: UIImage) -> Bool {
        guard let alphaInfo = image.cgImage?.alphaInfo else { return false }
        switch alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast:
                return true
            default:
                return false
        }
    }
}
