#if os(visionOS)
import AVFoundation
import Foundation
import ImageIO
import UIKit

/// A small disk-backed cache for folder previews. The key changes when a file
/// is replaced in place, so old pixels can never be shown for new contents.
nonisolated enum GalleryFilesystemThumbnailCache {
    private final class EvictionCounter: @unchecked Sendable {
        let lock = NSLock()
        var writes = 0
    }

    private static let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 160
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    private static let evictionCounter = EvictionCounter()
    private static let initialEviction: Void = GalleryFilesystemThumbnailDiskStore.enforceLimits()

    static func key(for record: GalleryFilesystemMediaRecord) -> String {
        GalleryFilesystemThumbnailDiskStore.key(for: record)
    }

    @concurrent static func image(for record: GalleryFilesystemMediaRecord) async throws -> UIImage? {
        _ = initialEviction
        let cacheKey = key(for: record)
        let memoryKey = cacheKey as NSString
        if let image = memory.object(forKey: memoryKey) { return image }

        if let data = GalleryFilesystemThumbnailDiskStore.load(key: cacheKey),
           let source = CGImageSourceCreateWithData(data as CFData, nil),
           let pixels = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            let image = UIImage(cgImage: pixels)
            memory.setObject(image, forKey: memoryKey, cost: imageCost(image))
            return image
        }

        try Task.checkCancellation()
        let lease = try record.lease()
        defer { withExtendedLifetime(lease) {} }
        let image: UIImage?
        switch record.mediaKind {
        case .photo:
            guard let source = CGImageSourceCreateWithURL(lease.url as CFURL, nil),
                  let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 384
                  ] as CFDictionary) else { return nil }
            image = UIImage(cgImage: pixels)
        case .video:
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: lease.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 384, height: 384)
            image = try await UIImage(cgImage: generator.image(at: .zero).image)
        case .sharpScene:
            image = try SharpSceneArchiveAdapter.readThumbnail(from: lease.url)
        }
        guard let image, !Task.isCancelled else { return nil }
        memory.setObject(image, forKey: memoryKey, cost: imageCost(image))
        if let data = image.jpegData(compressionQuality: 0.82) {
            GalleryFilesystemThumbnailDiskStore.store(data, key: cacheKey)
            let shouldEvict = evictionCounter.lock.withLock {
                evictionCounter.writes = (evictionCounter.writes + 1) % 16
                return evictionCounter.writes == 0
            }
            if shouldEvict { GalleryFilesystemThumbnailDiskStore.enforceLimits() }
        }
        return image
    }

    static func invalidate(albumID: UUID) {
        memory.removeAllObjects()
        GalleryFilesystemThumbnailDiskStore.invalidate(albumID: albumID)
    }

    private static func imageCost(_ image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale) * 4
    }

}
#endif
