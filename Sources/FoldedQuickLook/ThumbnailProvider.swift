import AppKit
import FoldedCore
import Foundation
import PDFKit
import QuickLookThumbnailing

final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let url = request.fileURL
        let maxSize = request.maximumSize
        let scale = request.scale
        let pixelSize = max(maxSize.width, maxSize.height) * scale

        // Attempt to draw fast thumbnail from local file (image or PDF)
        let reply = QLThumbnailReply(contextSize: maxSize) { context -> Bool in
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixelSize
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    let rect = Self.aspectFitRect(imageSize: CGSize(width: cgImage.width, height: cgImage.height), in: maxSize)
                    context.draw(cgImage, in: rect)
                    return true
                }
            }

            if let doc = PDFDocument(url: url), let page = doc.page(at: 0) {
                let thumb = page.thumbnail(of: maxSize, for: .cropBox)
                if let cgImage = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    let rect = Self.aspectFitRect(imageSize: CGSize(width: cgImage.width, height: cgImage.height), in: maxSize)
                    context.draw(cgImage, in: rect)
                    return true
                }
            }
            return false
        }

        handler(reply, nil)
    }

    private static func aspectFitRect(imageSize: CGSize, in bounds: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: bounds) }
        let ratio = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * ratio
        let h = imageSize.height * ratio
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }
}

