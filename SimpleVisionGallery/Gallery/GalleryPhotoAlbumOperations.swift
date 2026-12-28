import Foundation
@preconcurrency import Photos

nonisolated struct GalleryAlbumDeletionPlan: Identifiable, Sendable {
    let id = UUID()
    let albumID: String
    let title: String
    let photoIDs: [String]
    let sharedPhotoCount: Int
}

private nonisolated enum GalleryAlbumDeletionError: LocalizedError {
    case changed, notDeletable, accessRequired

    var errorDescription: String? {
        switch self {
        case .changed: "The album changed. Review its current items before deleting it."
        case .notDeletable: "This album cannot be deleted."
        case .accessRequired: "Allow full Photos access before deleting an album."
        }
    }
}

/// Shared PhotoKit handling for the app-owned ordinary album named Recycle Bin.
@MainActor
enum GalleryRecycleBin {
    private static var moving = false
    private static var waiters: [CheckedContinuation<Void, Never>] = []
    nonisolated static let title = "Recycle Bin"

    static func isRecycleBin(_ album: GalleryAlbum) -> Bool {
        album.filesystemAlbum == nil && isRecycleBinTitle(album.title)
    }

    nonisolated static func isRecycleBinTitle(_ title: String?) -> Bool {
        guard let title else { return false }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(Self.title) == .orderedSame
    }

    nonisolated static func existingCollection() -> PHAssetCollection? {
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var firstMatching: PHAssetCollection?
        for index in 0..<albums.count {
            let album = albums.object(at: index)
            guard isRecycleBinTitle(album.localizedTitle) else { continue }
            if album.canPerform(.addContent) { return album }
            if firstMatching == nil { firstMatching = album }
        }
        return firstMatching
    }

    /// Adds assets to the bin and, when moving from a real album, removes them
    /// from that album in the same Photos transaction. Virtual sources have no
    /// Photos collection to remove from and must preserve unrelated membership.
    @discardableResult
    static func move(_ assets: [PHAsset], from source: PHAssetCollection?,
                     requireUnchangedAssets: Bool = false) async throws -> String {
        guard !assets.isEmpty else { throw GalleryRecycleBinError.noAssets }
        if moving { await withCheckedContinuation { waiters.append($0) } }
        moving = true
        defer {
            if waiters.isEmpty { moving = false }
            else { waiters.removeFirst().resume() }
        }
        return try await Task.detached(priority: .userInitiated) {
            try await performMove(assets, from: source, requireUnchangedAssets: requireUnchangedAssets)
        }.value
    }

    static func prepareAlbumDeletion(_ album: GalleryAlbum) async throws -> GalleryAlbumDeletionPlan {
        guard album.virtualScope == nil, !isRecycleBin(album), album.collection?.canPerform(.delete) == true
        else { throw GalleryAlbumDeletionError.notDeletable }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        else { throw GalleryAlbumDeletionError.accessRequired }
        let id = album.id
        guard let snapshot = try await Task.detached(priority: .userInitiated, operation: {
            try albumDeletionSnapshot(id: id)
        }).value else { throw GalleryAlbumDeletionError.changed }
        return GalleryAlbumDeletionPlan(albumID: id, title: album.title, photoIDs: snapshot.ids,
                                        sharedPhotoCount: snapshot.shared)
    }

    nonisolated static func albumDeletionSnapshot(id: String) throws -> (ids: [String], shared: Int)? {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        guard album.canPerform(.delete), !isRecycleBinTitle(album.localizedTitle) else { throw GalleryAlbumDeletionError.notDeletable }
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        let fetch = PHAsset.fetchAssets(in: album, options: options)
        var ids: [String] = [], shared = 0
        for index in 0..<fetch.count {
            let asset = fetch.object(at: index)
            ids.append(asset.localIdentifier)
            let parents = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
            if (0..<parents.count).contains(where: {
                let parent = parents.object(at: $0)
                return parent.localIdentifier != id && !isRecycleBinTitle(parent.localizedTitle)
            }) { shared += 1 }
        }
        return (ids.sorted(), shared)
    }

    static func deleteAlbum(_ plan: GalleryAlbumDeletionPlan, includingItems: Bool) async throws {
        if moving { await withCheckedContinuation { waiters.append($0) } }
        moving = true
        defer {
            if waiters.isEmpty { moving = false }
            else { waiters.removeFirst().resume() }
        }
        try await Task.detached(priority: .userInitiated) {
            guard let source = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [plan.albumID], options: nil).firstObject,
                  source.canPerform(.delete), source.localizedTitle == plan.title, !isRecycleBinTitle(source.localizedTitle) else { throw GalleryAlbumDeletionError.changed }
            let bin = includingItems && !plan.photoIDs.isEmpty ? existingCollection() : nil
            if let bin, !bin.canPerform(.addContent) { throw GalleryRecycleBinError.binNotEditable }
            var staged = false
            try await PHPhotoLibrary.shared().performChanges {
                // Recheck the frozen item set before staging either half of the transaction.
                let options = PHFetchOptions()
                options.includeHiddenAssets = true
                options.includeAllBurstAssets = true
                let fetch = PHAsset.fetchAssets(in: source, options: options)
                let assets = (0..<fetch.count).map { fetch.object(at: $0) }
                guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                      assets.map(\.localIdentifier).sorted() == plan.photoIDs else { return }
                if includingItems && !assets.isEmpty {
                    let request: PHAssetCollectionChangeRequest
                    if let bin {
                        guard let existing = PHAssetCollectionChangeRequest(for: bin) else { return }
                        request = existing
                    } else { request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title) }
                    request.addAssets(assets as NSFastEnumeration)
                }
                PHAssetCollectionChangeRequest.deleteAssetCollections([source] as NSArray)
                staged = true
            }
            guard staged else { throw GalleryAlbumDeletionError.changed }
        }.value
        NotificationCenter.default.post(name: .galleryAlbumWasDeleted, object: nil, userInfo: ["albumID": plan.albumID])
    }

    private nonisolated static func performMove(_ assets: [PHAsset], from source: PHAssetCollection?,
                                                requireUnchangedAssets: Bool) async throws -> String {
        // Collections are immutable snapshots. Resolve current title/editability
        // so a rename cannot leave recycle behavior attached to the old name.
        let currentSource: PHAssetCollection?
        if let source {
            guard let refreshed = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [source.localIdentifier], options: nil).firstObject else {
                throw GalleryRecycleBinError.sourceNotEditable
            }
            guard !isRecycleBinTitle(refreshed.localizedTitle) else { throw GalleryRecycleBinError.alreadyInBin }
            guard refreshed.canPerform(.removeContent) else { throw GalleryRecycleBinError.sourceNotEditable }
            currentSource = refreshed
        } else {
            currentSource = nil
        }

        let bin = existingCollection()
        if let bin, !bin.canPerform(.addContent) { throw GalleryRecycleBinError.binNotEditable }

        var createdIdentifier: String?
        var staged = false
        var sourceChanged = false
        try await PHPhotoLibrary.shared().performChanges {
            if requireUnchangedAssets {
                // The Files copy represents these exact revisions. Keep changed originals in place.
                guard assets.allSatisfy({ asset in
                    guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil).firstObject
                    else { return false }
                    return current.modificationDate == asset.modificationDate
                }) else { sourceChanged = true; return }
            }
            let sourceRequest = currentSource.flatMap { PHAssetCollectionChangeRequest(for: $0) }
            guard currentSource == nil || sourceRequest != nil else { return }
            let binRequest: PHAssetCollectionChangeRequest
            if let bin {
                guard let request = PHAssetCollectionChangeRequest(for: bin) else { return }
                binRequest = request
            } else {
                let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: Self.title)
                createdIdentifier = request.placeholderForCreatedAssetCollection.localIdentifier
                binRequest = request
            }
            binRequest.addAssets(assets as NSFastEnumeration)
            sourceRequest?.removeAssets(assets as NSFastEnumeration)
            staged = true
        }
        guard !sourceChanged else { throw GalleryRecycleBinError.sourceChanged }
        guard staged else { throw GalleryRecycleBinError.changeUnavailable }
        return bin?.localIdentifier ?? createdIdentifier ?? ""
    }
}

private nonisolated enum GalleryRecycleBinError: LocalizedError {
    case noAssets, alreadyInBin, sourceNotEditable, binNotEditable, changeUnavailable, sourceChanged

    var errorDescription: String? {
        switch self {
        case .sourceChanged: return "The copy was saved. The original changed and was kept in Photos."
        case .noAssets: return "Select at least one item first."
        case .alreadyInBin: return "Items are already in Recycle Bin. Review them there before permanent deletion."
        case .sourceNotEditable: return "Photos does not allow removing items from this album."
        case .binNotEditable: return "Photos does not allow adding items to Recycle Bin."
        case .changeUnavailable: return "Photos could not prepare the recycle move. Nothing was changed."
        }
    }
}
