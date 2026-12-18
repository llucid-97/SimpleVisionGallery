#if os(visionOS)
import Foundation
@preconcurrency import Photos

/// Cross-album transfer rules and commit ordering for filesystem backed media.
/// A source is retired only after the destination write has completed.
enum GalleryFilesystemTransfer {
    static func createPhotosAlbum(named name: String) async throws -> GalleryAlbum {
        guard !name.isEmpty, !GalleryRecycleBin.isRecycleBinTitle(name) else { throw GalleryFilesystemError.unavailableAlbum }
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
        let kind = item.filesystemRecord?.mediaKind ?? (item.isSharpScene ? .sharpScene : (item.mediaType == .video ? .video : .photo))
        let source: GalleryFilesystemTransferPolicy.Store = item.filesystemRecord != nil ? .filesystem : (item.vaultRecord != nil ? .vault : .photos)
        let target: GalleryFilesystemTransferPolicy.Store = destination.filesystemAlbum != nil ? .filesystem : (destination.collection != nil ? .photos : .vault)
        return GalleryFilesystemTransferPolicy.allows(kind, from: source, to: target)
    }

    static func copy(item: GalleryMediaItem, to destination: GalleryAlbum) async throws {
        try await transfer(item: item, to: destination, move: false)
    }

    static func move(item: GalleryMediaItem, to destination: GalleryAlbum) async throws {
        try await transfer(item: item, to: destination, move: true)
        GalleryMoveHistory.shared.recordSuccessfulMove(to: destination.id)
        publishRemoval(item)
    }

    static func copy(item: GalleryMediaItem, to destination: GalleryVaultAlbum) async throws {
        try await transfer(item: item, toVault: destination, move: false)
    }

    static func move(item: GalleryMediaItem, to destination: GalleryVaultAlbum) async throws {
        try await transfer(item: item, toVault: destination, move: true)
        GalleryMoveHistory.shared.recordSuccessfulVaultMove(to: destination.id)
        publishRemoval(item)
    }

    private static func publishRemoval(_ item: GalleryMediaItem) {
        guard let record = item.filesystemRecord else { return }
        NotificationCenter.default.post(name: .galleryFilesystemDidRemoveItems,
            object: nil, userInfo: ["sourceIdentifierSet": Set([record.id])])
    }

    private static func transfer(item: GalleryMediaItem, toVault destination: GalleryVaultAlbum, move: Bool) async throws {
        let kind = item.filesystemRecord?.mediaKind ?? (item.mediaType == .video ? .video : (item.isSharpScene ? .sharpScene : .photo))
        let source: GalleryFilesystemTransferPolicy.Store = item.filesystemRecord != nil ? .filesystem : (item.vaultRecord != nil ? .vault : .photos)
        guard GalleryFilesystemTransferPolicy.allows(kind, from: source, to: .vault) else { throw GalleryFilesystemError.sceneDestination }
        switch item {
        case .filesystem(let record):
            _ = try await GalleryVaultService.shared.importFilesystemFile(record, destination: destination)
            if move { try await GalleryFilesystemAlbumService.shared.delete(record) }
        case .photos(let asset):
            if move {
                _ = try await GalleryVaultService.shared.moveToVault(assets: [asset], destination: destination)
            } else {
                _ = try await GalleryVaultService.shared.copyPhotosAssetToVault(asset, destination: destination)
            }
        case .vault(let record):
            if move {
                try await GalleryVaultService.shared.move(recordID: record.id, from: nil, to: destination)
            } else {
                _ = try await GalleryVaultService.shared.copyVaultRecord(record, destination: destination)
            }
        }
    }

    private static func transfer(item: GalleryMediaItem, to destination: GalleryAlbum, move: Bool) async throws {
        guard allows(item, to: destination) else { throw GalleryFilesystemError.sceneDestination }
        guard let target = destination.filesystemAlbum else {
            // Filesystem sources can be imported to Photos. Vault imports are committed through the vault service.
            if case .filesystem(let record) = item {
                guard record.mediaKind != .sharpScene else { throw GalleryFilesystemError.sceneDestination }
                guard destination.collection != nil else { throw GalleryFilesystemError.unsupportedFile }
                try await importIntoPhotos(record, destination: destination, move: move)
                return
            }
            if case .vault(let record) = item {
                try await exportVaultToPhotos(record, destination: destination, move: move)
                return
            }
            if case .photos(let asset) = item, !move {
                try await copyPhotoToAlbum(asset, destination: destination)
                return
            }
            throw GalleryFilesystemError.unsupportedFile
        }

        switch item {
        case .filesystem(let record):
            _ = try await GalleryFilesystemAlbumService.shared.copy(record, to: target.id, move: move)
        case .photos(let asset):
            guard asset.mediaType == .image || asset.mediaType == .video else { throw GalleryFilesystemError.unsupportedFile }
            let resources = PHAssetResource.assetResources(for: asset)
            let pairedTypes: Set<PHAssetResourceType> = [.pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo]
            guard !asset.mediaSubtypes.contains(.photoLive), !resources.contains(where: { pairedTypes.contains($0.type) }) else {
                throw GalleryVaultTransferError.unsupportedResources
            }
            let hasEdits = GalleryVaultPhotoLibrary.hasEdits(resources)
            guard !move || (!hasEdits && resources.count == 1) else { throw GalleryVaultTransferError.unsupportedResources }
            let mainType: PHAssetResourceType = hasEdits
                ? (asset.mediaType == .video ? .fullSizeVideo : .fullSizePhoto)
                : (asset.mediaType == .video ? .video : .photo)
            guard let resource = resources.first(where: { $0.type == mainType }) else {
                throw GalleryVaultTransferError.missingResources
            }
            let suffix = URL(fileURLWithPath: resource.originalFilename).pathExtension
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + (suffix.isEmpty ? "" : "." + suffix))
            defer { try? FileManager.default.removeItem(at: temporary) }
            try await writePhotoResource(resource, to: temporary)
            _ = try await GalleryFilesystemAlbumService.shared.write(temporary, filename: resource.originalFilename, to: target.id)
            if move {
                guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil).firstObject,
                      current.modificationDate == asset.modificationDate, current.canPerform(.delete)
                else { throw GalleryVaultTransferError.changedOriginal }
                try await enqueuePhotoDeletion(current)
            }
        case .vault(let record):
            guard !move || record.resources.count == 1 else { throw GalleryVaultTransferError.unsupportedResources }
            guard let resource = GalleryVaultResourceSelection.displayResource(for: record) else { throw GalleryVaultTransferError.missingResources }
            let temporary = try await GalleryVaultStorage.shared.decryptResource(recordID: record.id, resourceID: resource.id)
            defer { _ = GalleryVaultStorage.shared.releasePlaintext(temporary) }
            _ = try await GalleryFilesystemAlbumService.shared.write(temporary, filename: resource.filename, to: target.id)
            if move { try await GalleryVaultService.shared.recycle(recordID: record.id) }
        }
    }

    private static func importIntoPhotos(_ record: GalleryFilesystemMediaRecord, destination: GalleryAlbum, move: Bool) async throws {
        let lease = try record.lease()
        defer { withExtendedLifetime(lease) {} }
        let url = lease.url
        guard FileManager.default.fileExists(atPath: url.path) else { throw GalleryFilesystemError.unavailableAlbum }
        guard let collection = destination.collection else { throw GalleryFilesystemError.unavailableAlbum }
        guard collection.canPerform(.addContent) else { throw GalleryFilesystemError.unavailableAlbum }
        var placeholder: PHObjectPlaceholder?
        var staged = false
        try await PHPhotoLibrary.shared().performChanges {
            guard let albumChange = PHAssetCollectionChangeRequest(for: collection) else { return }
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: record.mediaKind == .video ? .video : .photo, fileURL: url, options: nil)
            placeholder = request.placeholderForCreatedAsset
            if let placeholder { albumChange.addAssets([placeholder] as NSArray) }
            staged = true
        }
        guard staged, placeholder != nil else { throw GalleryVaultTransferError.importFailed }
        if move { try await GalleryFilesystemAlbumService.shared.delete(record) }
    }

    private static func exportVaultToPhotos(_ record: GalleryVaultRecord, destination: GalleryAlbum, move: Bool) async throws {
        guard let collection = destination.collection else { throw GalleryFilesystemError.unavailableAlbum }
        guard collection.canPerform(.addContent) else { throw GalleryFilesystemError.unavailableAlbum }
        guard !GalleryVaultRecycleBin.contains(record), record.state == .privateItem else { throw GalleryVaultTransferError.pendingCopyUnavailable }
        var files: [(GalleryVaultResource, URL)] = []
        defer { for (_, url) in files { _ = GalleryVaultStorage.shared.releasePlaintext(url) } }
        for resource in record.resources {
            files.append((resource, try await GalleryVaultStorage.shared.decryptResource(recordID: record.id, resourceID: resource.id)))
        }
        var staged = false
        try await PHPhotoLibrary.shared().performChanges {
            guard let albumChange = PHAssetCollectionChangeRequest(for: collection) else { return }
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = record.creationDate
            for (resource, url) in files {
                guard let type = PHAssetResourceType(rawValue: resource.type) else { return }
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = resource.filename
                options.uniformTypeIdentifier = resource.uniformTypeIdentifier
                request.addResource(with: type, fileURL: url, options: options)
            }
            guard let placeholder = request.placeholderForCreatedAsset else { return }
            albumChange.addAssets([placeholder] as NSArray)
            staged = true
        }
        guard staged else { throw GalleryVaultTransferError.importFailed }
        if move { try await GalleryVaultService.shared.recycle(recordID: record.id) }
    }

    private static func copyPhotoToAlbum(_ asset: PHAsset, destination: GalleryAlbum) async throws {
        guard let collection = destination.collection, (asset.mediaType == .image || asset.mediaType == .video),
              collection.canPerform(.addContent) else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard !asset.mediaSubtypes.contains(.photoLive),
              !resources.contains(where: { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo || $0.type == .adjustmentBasePairedVideo }),
              let resource = resources.first(where: { $0.type == (asset.mediaType == .video ? .video : .photo) }) ?? resources.first else {
            throw GalleryVaultTransferError.unsupportedResources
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
        guard staged else { throw GalleryVaultTransferError.importFailed }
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

    private static func enqueuePhotoDeletion(_ asset: PHAsset) async throws {
        let accepted = await withCheckedContinuation { continuation in
            let didEnqueue = GalleryDeleteQueue.shared.enqueuePhotos([asset], sourceAlbumID: nil, permanently: true) { succeeded in
                continuation.resume(returning: succeeded)
            }
            if !didEnqueue { continuation.resume(returning: false) }
        }
        guard accepted else { throw GalleryVaultTransferError.importFailed }
    }
}
#endif
