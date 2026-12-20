#if os(visionOS)
import Foundation
@preconcurrency import Photos

extension Notification.Name {
    static let galleryAlbumWasDeleted = Notification.Name("GalleryAlbumWasDeleted")
    static let galleryViewerAlbumDeleted = Notification.Name("GalleryViewerAlbumDeleted")
    static let galleryPhotosAccessDidRevoke = Notification.Name("GalleryPhotosAccessDidRevoke")
    static let galleryFilesystemDidRemoveItems = Notification.Name("GalleryFilesystemDidRemoveItems")
    static let galleryFilesystemDidChange = Notification.Name("GalleryFilesystemDidChange")
}

/// A Photos Library or filesystem gallery item.
enum GalleryMediaItem {
    case photos(PHAsset)
    case filesystem(GalleryFilesystemMediaRecord)

    var photosAsset: PHAsset? { if case .photos(let asset) = self { return asset }; return nil }
    var filesystemRecord: GalleryFilesystemMediaRecord? { if case .filesystem(let record) = self { return record }; return nil }
    var isSharpScene: Bool { filesystemRecord?.mediaKind == .sharpScene }
    var localIdentifier: String {
        switch self {
        case .photos(let asset): asset.localIdentifier
        case .filesystem(let record): record.id
        }
    }
    var mediaType: PHAssetMediaType {
        switch self {
        case .photos(let asset): asset.mediaType
        case .filesystem(let record):
            switch record.mediaKind { case .photo: .image; case .video: .video; case .sharpScene: .unknown }
        }
    }
    var mediaSubtypes: PHAssetMediaSubtype {
        switch self {
        case .photos(let asset): asset.mediaSubtypes
        case .filesystem: []
        }
    }
    var pixelWidth: Int { photosAsset?.pixelWidth ?? filesystemRecord?.pixelWidth ?? 0 }
    var pixelHeight: Int { photosAsset?.pixelHeight ?? filesystemRecord?.pixelHeight ?? 0 }
    var duration: Double { photosAsset?.duration ?? filesystemRecord?.duration ?? 0 }
    var creationDate: Date? { photosAsset?.creationDate ?? filesystemRecord?.creationDate }
    var modificationDate: Date? { photosAsset?.modificationDate ?? filesystemRecord?.modificationDate }
    var isFavorite: Bool { photosAsset?.isFavorite ?? false }
    var filename: String? { filesystemRecord?.filename }

    var cacheKey: String { "\(localIdentifier):\(modificationDate?.timeIntervalSince1970 ?? 0)" }

    /// Removes the cache's media-kind and modification-time suffixes, even if
    /// a platform identifier itself contains a colon.
    static func sourceIdentifier(forCacheKey key: String) -> String? {
        var value = key
        for suffix in [":scene", ":original", ":video"] where value.hasSuffix(suffix) {
            value.removeLast(suffix.count)
            break
        }
        guard let separator = value.lastIndex(of: ":") else { return nil }
        return String(value[..<separator])
    }
}
#endif
