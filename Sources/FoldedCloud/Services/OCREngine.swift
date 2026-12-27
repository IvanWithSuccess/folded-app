import AppKit
import AVFoundation
import FoldedCore
import Foundation
import PDFKit

/// Lightweight background thumbnail generator + basic Spotlight metadata indexer.
/// Heavy on-device Vision OCR was intentionally removed to keep RAM, CPU, and battery usage minimal.
public actor OCREngine {
    private let spotlight: SpotlightIndexer
    private let cacheManager: CacheManager

    public init(spotlight: SpotlightIndexer, cacheManager: CacheManager) {
        self.spotlight = spotlight
        self.cacheManager = cacheManager
    }

    /// Generates a fast local thumbnail for Finder / QuickLook and indexes basic file metadata in Spotlight.
    public func processFile(_ file: FileRecord, localURL: URL) async {
        await generateThumbnailIfPossible(file: file, localURL: localURL)
        await spotlight.indexFile(file, extractedText: nil)
    }

    private func generateThumbnailIfPossible(file: FileRecord, localURL: URL) async {
        let thumbURL = await cacheManager.thumbnailURL(for: file.id)
        guard !FileManager.default.fileExists(atPath: thumbURL.path) else { return }

        await Task.detached(priority: .utility) {
            if file.isImage {
                guard let source = CGImageSourceCreateWithURL(localURL as CFURL, nil) else { return }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512
                ]
                guard let cgImg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }
                let rep = NSBitmapImageRep(cgImage: cgImg)
                if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) {
                    try? jpeg.write(to: thumbURL, options: .atomic)
                }
            } else if file.isPDF, let doc = PDFDocument(url: localURL), let page = doc.page(at: 0) {
                let img = page.thumbnail(of: CGSize(width: 512, height: 512), for: .cropBox)
                if let tiff = img.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff),
                   let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) {
                    try? jpeg.write(to: thumbURL, options: .atomic)
                }
            } else if file.isVideo {
                let asset = AVURLAsset(url: localURL)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 512, height: 512)
                if let cgImg = try? await generator.image(at: CMTime(seconds: 1.0, preferredTimescale: 600)).image {
                    let rep = NSBitmapImageRep(cgImage: cgImg)
                    if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) {
                        try? jpeg.write(to: thumbURL, options: .atomic)
                    }
                }
            }
        }.value
    }
}
