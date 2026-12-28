import Foundation
@preconcurrency import Photos

/// The delete queue calls this from its detached worker task.
nonisolated enum GalleryQueuedPhotoDeletion {
    // Validate and stage one Photos transaction, retaining per-item errors for the queue.
    static func execute(_ requests: [GalleryDeleteRequest]) async -> [UUID: Error] {
        var failures: [UUID: Error] = [:]
        for group in Dictionary(grouping: requests, by: \.itemID).values where group.count > 1 {
            for request in group { failures[request.id] = PhotoDeleteError.duplicateAsset }
        }
        let candidates = requests.filter { failures[$0.id] == nil }
        guard !candidates.isEmpty else { return failures }

        var itemErrors: [UUID: Error] = [:]
        var staged = Set<UUID>()
        // Validate again inside the transaction because library membership can change.
        do {
            try await PHPhotoLibrary.shared().performChanges {
                var lookup = PhotoLookup()
                let bin = GalleryRecycleBin.existingCollection()
                var assets: [UUID: PHAsset] = [:]
                var sources: [String: PHAssetCollection] = [:]
                var eligible: [GalleryDeleteRequest] = []

                for request in candidates {
                    do {
                        let (asset, source) = try validate(request, lookup: &lookup, bin: bin)
                        assets[request.id] = asset
                        if let source { sources[source.localIdentifier] = source }
                        eligible.append(request)
                    } catch { itemErrors[request.id] = error }
                }
                guard !eligible.isEmpty else { return }

                let needsBin = eligible.contains { $0.action == .recycle }
                let binChange: PHAssetCollectionChangeRequest?
                if needsBin, let bin {
                    binChange = PHAssetCollectionChangeRequest(for: bin)
                } else if needsBin, eligible.contains(where: { $0.action == .recycle }) {
                    binChange = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(
                        withTitle: GalleryRecycleBin.title)
                } else {
                    binChange = nil
                }
                if needsBin && binChange == nil {
                    for request in eligible where request.action == .recycle {
                        itemErrors[request.id] = PhotoDeleteError.binUnavailable
                    }
                }

                var sourceChanges: [String: PHAssetCollectionChangeRequest] = [:]
                for (id, source) in sources {
                    guard let change = PHAssetCollectionChangeRequest(for: source) else {
                        for request in eligible where hasSource(request, id: id) {
                            itemErrors[request.id] = PhotoDeleteError.sourceUnavailable
                        }
                        continue
                    }
                    sourceChanges[id] = change
                }
                let stageable = eligible.filter { request in
                    guard itemErrors[request.id] == nil else { return false }
                    switch request.action {
                    case .recycle:
                        guard binChange != nil else { return false }
                        guard case .photos(_, let sourceID) = request.target, let sourceID else { return true }
                        return sourceChanges[sourceID] != nil
                    case .moveToPhotos, .removeFromAlbum: return false
                    case .permanent: return true
                    }
                }

                var additions: [PHAsset] = [], deletions: [PHAsset] = []
                var removals: [String: [PHAsset]] = [:]
                // Collect valid changes together while keeping individual rejection reasons.
                for request in stageable {
                    guard let asset = assets[request.id] else {
                        itemErrors[request.id] = PhotoDeleteError.assetUnavailable
                        continue
                    }
                    // Build the change for each action, rechecking permanent deletion before staging it.
                    switch request.action {
                    case .recycle:
                        additions.append(asset)
                        if case .photos(_, let sourceID) = request.target, let sourceID {
                            removals[sourceID, default: []].append(asset)
                        }
                    case .moveToPhotos, .removeFromAlbum: continue
                    case .permanent:
                        // Exact asset membership is checked again inside this change block.
                        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                              let deletionBin = lookup.bin(for: request, fallback: bin),
                              GalleryRecycleBin.isRecycleBinTitle(deletionBin.localizedTitle),
                              lookup.contains(asset, in: deletionBin) else {
                            itemErrors[request.id] = PhotoDeleteError.notInBin
                            continue
                        }
                        guard asset.canPerform(.delete) else {
                            itemErrors[request.id] = PhotoDeleteError.assetNotDeletable
                            continue
                        }
                        deletions.append(asset)
                    }
                    staged.insert(request.id)
                }
                if !additions.isEmpty { binChange?.addAssets(additions as NSArray) }
                for (id, assets) in removals { sourceChanges[id]?.removeAssets(assets as NSArray) }
                if !deletions.isEmpty { PHAssetChangeRequest.deleteAssets(deletions as NSArray) }
            }
        } catch {
            // Also fail requests whose change block was never entered.
            for request in candidates where itemErrors[request.id] == nil { failures[request.id] = error }
            failures.merge(itemErrors) { _, latest in latest }
            return failures
        }

        failures.merge(itemErrors) { _, latest in latest }
        for request in candidates where !staged.contains(request.id) && failures[request.id] == nil {
            failures[request.id] = PhotoDeleteError.changeUnavailable
        }
        let permanent = candidates.filter { staged.contains($0.id) && $0.action == .permanent }
        let ids = permanent.compactMap { request -> String? in
            if case .photos(let id, _) = request.target { return id }
            return nil
        }
        if !ids.isEmpty {
            let remaining = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            let remainingIDs = Set((0..<remaining.count).map { remaining.object(at: $0).localIdentifier })
            for request in permanent {
                if case .photos(let id, _) = request.target, remainingIDs.contains(id) {
                    failures[request.id] = PhotoDeleteError.deletePostcondition
                }
            }
        }
        return failures
    }

    /// Recheck permissions and captured memberships so only the intended Photos asset can change.
    private static func validate(_ request: GalleryDeleteRequest, lookup: inout PhotoLookup,
                                 bin: PHAssetCollection?) throws -> (PHAsset, PHAssetCollection?) {
        guard case .photos(let id, let sourceID) = request.target, let asset = lookup.asset(id) else {
            throw PhotoDeleteError.assetUnavailable
        }
        let bin = lookup.bin(for: request, fallback: bin)
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch request.action {
        case .recycle:
            guard status == .authorized || status == .limited else { throw PhotoDeleteError.accessRequired }
        case .moveToPhotos, .removeFromAlbum: throw PhotoDeleteError.unsupportedTarget
        case .permanent:
            guard status == .authorized else { throw PhotoDeleteError.fullAccessRequired }
        }
        // Apply action-specific permission and membership checks before staging a change.
        switch request.action {
        case .recycle:
            guard !lookup.contains(asset, in: bin) else { throw PhotoDeleteError.alreadyInBin }
            if let bin, !bin.canPerform(.addContent) { throw PhotoDeleteError.binUnavailable }
            if let sourceID {
                guard let source = lookup.collection(sourceID),
                      !GalleryRecycleBin.isRecycleBinTitle(source.localizedTitle),
                      source.canPerform(.removeContent), lookup.contains(asset, in: source) else {
                    throw PhotoDeleteError.sourceUnavailable
                }
                return (asset, source)
            }
        case .moveToPhotos, .removeFromAlbum: throw PhotoDeleteError.unsupportedTarget
        case .permanent:
            guard let bin, GalleryRecycleBin.isRecycleBinTitle(bin.localizedTitle),
                  lookup.contains(asset, in: bin) else { throw PhotoDeleteError.notInBin }
            guard asset.canPerform(.delete) else { throw PhotoDeleteError.assetNotDeletable }
        }
        return (asset, nil)
    }

    private static func hasSource(_ request: GalleryDeleteRequest, id: String) -> Bool {
        guard case .photos(_, let sourceID) = request.target else { return false }
        return request.action == .recycle && sourceID == id
    }
}

/// Cache PhotoKit lookups during a transaction to reuse consistent asset and album references.
private nonisolated struct PhotoLookup {
    private var assets: [String: PHAsset] = [:]
    private var collections: [String: PHAssetCollection] = [:]
    private var memberships: [String: PHFetchResult<PHAsset>] = [:]

    mutating func asset(_ id: String) -> PHAsset? {
        if let cached = assets[id] { return cached }
        guard let fresh = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        assets[id] = fresh
        return fresh
    }
    mutating func collection(_ id: String) -> PHAssetCollection? {
        if let cached = collections[id] { return cached }
        guard let fresh = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        collections[id] = fresh
        return fresh
    }
    mutating func bin(for request: GalleryDeleteRequest, fallback: PHAssetCollection?) -> PHAssetCollection? {
        if request.action != .recycle, case .photos(_, let sourceID) = request.target, let sourceID {
            return collection(sourceID)
        }
        return fallback
    }
    mutating func contains(_ asset: PHAsset, in collection: PHAssetCollection?) -> Bool {
        guard let collection else { return false }
        let id = collection.localIdentifier
        if memberships[id] == nil { memberships[id] = PHAsset.fetchAssets(in: collection, options: nil) }
        return memberships[id]!.index(of: asset) != NSNotFound
    }
}

/// Give each rejected Photos operation a specific error that the queue can display.
private nonisolated enum PhotoDeleteError: LocalizedError, Sendable {
    case unsupportedTarget, duplicateAsset, assetUnavailable, sourceUnavailable, binUnavailable
    case alreadyInBin, notInBin, accessRequired, fullAccessRequired, assetNotDeletable
    case changeUnavailable, deletePostcondition
    var errorDescription: String? {
        // Map each failure to a useful message for the person who requested the change.
        switch self {
        case .unsupportedTarget: "Unsupported Photos deletion target."
        case .duplicateAsset: "This Photos item has more than one queued action."
        case .assetUnavailable: "This Photos item is no longer available."
        case .sourceUnavailable: "Photos no longer allows removing this item from its source album."
        case .binUnavailable: "Photos does not allow changing the Recycle Bin."
        case .alreadyInBin: "This Photos item is already in Recycle Bin."
        case .notInBin: "This Photos item is no longer in Recycle Bin."
        case .accessRequired: "Photos access is required to change this item."
        case .fullAccessRequired: "Full Photos access is required to permanently delete this item."
        case .assetNotDeletable: "Photos does not allow permanently deleting this item."
        case .changeUnavailable: "Photos could not prepare the requested change."
        case .deletePostcondition: "Photos reported deletion, but the item is still available."
        }
    }
}

/// Grid selections and individual viewer commands use one atomic album change.
nonisolated enum GalleryQueuedPhotoMove {
    struct Result: Sendable { let destinationID: String? }

    static func execute(_ request: GalleryDeleteRequest) async throws -> Result {
        guard case .photos(let id, let sourceID) = request.target else { throw PhotoMoveError.unavailable }
        return try await execute(assetIDs: [id], sourceID: sourceID, action: request.action)
    }

    static func execute(assetIDs: [String], sourceID: String?, action: GalleryDeleteAction) async throws -> Result {
        guard !assetIDs.isEmpty, Set(assetIDs).count == assetIDs.count else { throw PhotoMoveError.unavailable }
        let destinationID: String?
        let createName: String?
        switch action {
        case .moveToPhotos(let target, let name):
            destinationID = target
            createName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        case .removeFromAlbum: destinationID = nil; createName = nil
        default: throw PhotoMoveError.unavailable
        }
        var staged = false
        var resultDestination: String?
        var preparationError: Error?
        // Validate every selected item before staging either side of the move.
        try await PHPhotoLibrary.shared().performChanges {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
            guard fetched.count == assetIDs.count else {
                preparationError = PhotoMoveError.unavailable; return
            }
            // PhotoKit does not promise to return assets in selection order.
            var assetsByID: [String: PHAsset] = [:]
            for index in 0..<fetched.count {
                let asset = fetched.object(at: index)
                assetsByID[asset.localIdentifier] = asset
            }
            let assets = assetIDs.compactMap { assetsByID[$0] }
            guard assets.count == assetIDs.count else {
                preparationError = PhotoMoveError.unavailable; return
            }
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else { preparationError = PhotoMoveError.unavailable; return }
            let source: PHAssetCollection?
            if let sourceID {
                guard let found = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [sourceID], options: nil).firstObject,
                      found.canPerform(.removeContent) else {
                    preparationError = PhotoMoveError.sourceUnavailable; return
                }
                let sourceAssets = PHAsset.fetchAssets(in: found, options: nil)
                guard assets.allSatisfy({ sourceAssets.index(of: $0) != NSNotFound }) else {
                    preparationError = PhotoMoveError.sourceUnavailable; return
                }
                source = found
            } else { source = nil }
            let sourceChange = source.flatMap { PHAssetCollectionChangeRequest(for: $0) }
            guard source == nil || sourceChange != nil else { preparationError = PhotoMoveError.sourceUnavailable; return }
            let destinationChange: PHAssetCollectionChangeRequest?
            // Existing and newly created albums share the same source-removal transaction.
            if let destinationID {
                guard destinationID != sourceID,
                      let target = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [destinationID], options: nil).firstObject,
                      target.canPerform(.addContent), !GalleryRecycleBin.isRecycleBinTitle(target.localizedTitle),
                      let change = PHAssetCollectionChangeRequest(for: target) else {
                    preparationError = PhotoMoveError.destinationUnavailable; return
                }
                destinationChange = change; resultDestination = destinationID
            } else if let createName, !createName.isEmpty, !GalleryRecycleBin.isRecycleBinTitle(createName) {
                let change = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: createName)
                destinationChange = change; resultDestination = change.placeholderForCreatedAssetCollection.localIdentifier
            } else if action == .removeFromAlbum, source != nil { destinationChange = nil }
            else { preparationError = PhotoMoveError.destinationUnavailable; return }
            destinationChange?.addAssets(assets as NSArray)
            sourceChange?.removeAssets(assets as NSArray)
            staged = true
        }
        if let preparationError { throw preparationError }
        guard staged else { throw PhotoMoveError.unavailable }
        return .init(destinationID: resultDestination)
    }

    private enum PhotoMoveError: LocalizedError {
        case unavailable, sourceUnavailable, destinationUnavailable
        var errorDescription: String? {
            switch self {
            case .unavailable: "Photos could not move this item. Please try again."
            case .sourceUnavailable: "This item is no longer in the source album."
            case .destinationUnavailable: "Photos can no longer use that destination album."
            }
        }
    }
}
