#if os(visionOS)
import Foundation
@preconcurrency import Photos

/// Transfer rules and commit ordering for Photos and filesystem galleries.
/// A source is retired only after its destination write has completed.
enum GalleryFilesystemTransfer {
    static func createPhotosAlbum(named name: String) async throws -> GalleryAlbum {
        guard !name.isEmpty else { throw GalleryFilesystemError.unavailableAlbum }
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
            identifier = request.placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let identifier,
              let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [identifier], options: nil).firstObject
        else { throw GalleryFilesystemError.unavailableAlbum }
        return GalleryAlbum(id: identifier, title: name, assetCount: 0, collection: collection,
            coverAsset: nil, photoCount: 0, videoCount: 0)
    }

    static func allows(_ item: GalleryMediaItem, to destination: GalleryAlbum) -> Bool {
        // Recycle Bin entries must go through restore or permanent-delete so
        // the JSON journal and the visible Files copy stay in sync.
        if item.filesystemRecord?.id.hasPrefix("filesystem.recycle.") == true { return false }
        let kind = item.filesystemRecord?.mediaKind ?? (item.isSharpScene ? .sharpScene : (item.mediaType == .video ? .video : .photo))
        let source: GalleryFilesystemTransferPolicy.Store = item.filesystemRecord == nil ? .photos : .filesystem
        let target: GalleryFilesystemTransferPolicy.Store = destination.filesystemAlbum == nil ? .photos : .filesystem
        return GalleryFilesystemTransferPolicy.allows(kind, from: source, to: target)
    }

    static func copy(item: GalleryMediaItem, to destination: GalleryAlbum, sourceAlbum: GalleryAlbum? = nil) async throws {
        try await transfer(item: item, to: destination, move: false, sourceAlbum: sourceAlbum)
    }

    static func move(item: GalleryMediaItem, to destination: GalleryAlbum, sourceAlbum: GalleryAlbum? = nil) async throws {
        try await transfer(item: item, to: destination, move: true, sourceAlbum: sourceAlbum)
        GalleryMoveHistory.shared.recordSuccessfulMove(to: destination.id)
        if let record = item.filesystemRecord {
            NotificationCenter.default.post(name: .galleryFilesystemDidRemoveItems,
                object: nil, userInfo: ["sourceIdentifierSet": Set([record.id])])
        }
    }

    private static func transfer(item: GalleryMediaItem, to destination: GalleryAlbum, move: Bool,
                                 sourceAlbum: GalleryAlbum?) async throws {
        guard allows(item, to: destination) else { throw GalleryFilesystemError.sceneDestination }
        guard let target = destination.filesystemAlbum else {
            if case .photos(let asset) = item {
                try await addPhotoToAlbum(asset, destination: destination, sourceAlbum: sourceAlbum, move: move)
                return
            }
            guard case .filesystem(let record) = item, record.mediaKind != .sharpScene else {
                throw GalleryFilesystemError.unsupportedFile
            }
            try await importIntoPhotos(record, destination: destination, move: move)
            return
        }
        switch item {
        case .filesystem(let record):
            _ = try await GalleryFilesystemAlbumService.shared.copy(record, to: target.id, move: move)
        case .photos(let asset):
            guard asset.mediaType == .image || asset.mediaType == .video else { throw GalleryFilesystemError.unsupportedFile }
            let resources = PHAssetResource.assetResources(for: asset)
            let pairedTypes: Set<PHAssetResourceType> = [.pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo]
            guard !asset.mediaSubtypes.contains(.photoLive), !resources.contains(where: { pairedTypes.contains($0.type) }) else {
                throw GalleryFilesystemError.unsupportedFile
            }
            let hasEdits = hasEdits(resources)
            guard !move || (!hasEdits && resources.count == 1) else { throw GalleryFilesystemError.unsupportedFile }
            let mainType: PHAssetResourceType = hasEdits
                ? (asset.mediaType == .video ? .fullSizeVideo : .fullSizePhoto)
                : (asset.mediaType == .video ? .video : .photo)
            guard let resource = resources.first(where: { $0.type == mainType }) else { throw GalleryFilesystemError.unsupportedFile }
            let suffix = URL(fileURLWithPath: resource.originalFilename).pathExtension
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + (suffix.isEmpty ? "" : "." + suffix))
            defer { try? FileManager.default.removeItem(at: temporary) }
            try await writePhotoResource(resource, to: temporary)
            _ = try await GalleryFilesystemAlbumService.shared.write(temporary, filename: resource.originalFilename, to: target.id)
            if move {
                // The usual permanent-delete queue requires Recycle Bin membership.
                // This move has already saved the original outside Photos.
                try await retireExportedPhoto(asset)
            }
        }
    }

    private static func importIntoPhotos(_ record: GalleryFilesystemMediaRecord, destination: GalleryAlbum, move: Bool) async throws {
        let lease = try record.lease()
        defer { withExtendedLifetime(lease) {} }
        guard FileManager.default.fileExists(atPath: lease.url.path), let collection = destination.collection,
              collection.canPerform(.addContent) else { throw GalleryFilesystemError.unavailableAlbum }
        let resourceID = GalleryFileIdentity(lease.url).resourceID
        var placeholder: PHObjectPlaceholder?
        try await PHPhotoLibrary.shared().performChanges {
            guard let albumChange = PHAssetCollectionChangeRequest(for: collection) else { return }
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: record.mediaKind == .video ? .video : .photo, fileURL: lease.url, options: nil)
            placeholder = request.placeholderForCreatedAsset
            if let placeholder { albumChange.addAssets([placeholder] as NSArray) }
        }
        guard placeholder != nil else { throw GalleryFilesystemError.unavailableAlbum }
        if move { try await GalleryFilesystemAlbumService.shared.retireAfterTransfer(record, expectedResourceID: resourceID) }
    }

    private static func addPhotoToAlbum(_ asset: PHAsset, destination: GalleryAlbum,
                                        sourceAlbum: GalleryAlbum?, move: Bool) async throws {
        guard let collection = destination.collection, (asset.mediaType == .image || asset.mediaType == .video),
              collection.canPerform(.addContent) else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        if move, let sourceCollection = sourceAlbum?.collection {
            guard sourceCollection.localIdentifier != collection.localIdentifier else { return }
            guard sourceCollection.canPerform(.removeContent) else { throw GalleryFilesystemError.unavailableAlbum }
            var staged = false
            try await PHPhotoLibrary.shared().performChanges {
                guard let destinationChange = PHAssetCollectionChangeRequest(for: collection),
                      let sourceChange = PHAssetCollectionChangeRequest(for: sourceCollection) else { return }
                destinationChange.addAssets([asset] as NSArray)
                sourceChange.removeAssets([asset] as NSArray)
                staged = true
            }
            guard staged else { throw GalleryFilesystemError.unavailableAlbum }
            return
        }
        if move {
            var staged = false
            try await PHPhotoLibrary.shared().performChanges {
                guard let destinationChange = PHAssetCollectionChangeRequest(for: collection) else { return }
                destinationChange.addAssets([asset] as NSArray)
                staged = true
            }
            guard staged else { throw GalleryFilesystemError.unavailableAlbum }
            return
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard !asset.mediaSubtypes.contains(.photoLive),
              !resources.contains(where: { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo || $0.type == .adjustmentBasePairedVideo }),
              let resource = resources.first(where: { $0.type == (asset.mediaType == .video ? .video : .photo) }) ?? resources.first else {
            throw GalleryFilesystemError.unsupportedFile
        }
        let suffix = URL(fileURLWithPath: resource.originalFilename).pathExtension
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + (suffix.isEmpty ? "" : "." + suffix))
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await writePhotoResource(resource, to: temporary)
        var staged = false
        try await PHPhotoLibrary.shared().performChanges {
            guard let albumChange = PHAssetCollectionChangeRequest(for: collection) else { return }
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: asset.mediaType == .video ? .video : .photo, fileURL: temporary, options: nil)
            guard let placeholder = request.placeholderForCreatedAsset else { return }
            albumChange.addAssets([placeholder] as NSArray)
            staged = true
        }
        guard staged else { throw GalleryFilesystemError.unavailableAlbum }
    }

    private static func hasEdits(_ resources: [PHAssetResource]) -> Bool {
        resources.contains { $0.type == .adjustmentData || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }
    }

    private static func writePhotoResource(_ resource: PHAssetResource, to url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    private static func retireExportedPhoto(_ asset: PHAsset) async throws {
        var staged = false
        try await PHPhotoLibrary.shared().performChanges {
            guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil).firstObject,
                  current.modificationDate == asset.modificationDate, current.canPerform(.delete) else { return }
            PHAssetChangeRequest.deleteAssets([current] as NSArray)
            staged = true
        }
        guard staged else { throw GalleryFilesystemError.sourceChanged }
    }
}
#endif
