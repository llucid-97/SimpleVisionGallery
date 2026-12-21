import Foundation
import Photos
import AVFoundation
import CoreLocation

/// A stable reference to one video in one Photos album. PhotoKit objects are
/// looked up again at the point of use so a stale scan cannot delete a changed asset.
nonisolated struct SplitPhotos: Sendable {
    let albumID: String
    let assetID: String
    let duration: Double
    let bytes: Int64
    let filename: String
    let creationDate: Date?
    let modificationDate: Date?
    let location: CLLocation?
    let isFavorite: Bool

    var id: String { "photos:\(albumID):\(assetID)" }

    @concurrent static func videos(albumID: String, maximum: Int) async throws -> [SplitJob] {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            throw SplitPhotosError.fullAccessRequired
        }
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else {
            throw SplitPhotosError.albumUnavailable
        }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d AND duration > %f", PHAssetMediaType.video.rawValue, Double(maximum))
        let fetch = PHAsset.fetchAssets(in: album, options: options)
        var result: [SplitJob] = []
        result.reserveCapacity(fetch.count)
        for i in 0..<fetch.count {
            try Task.checkCancellation()
            let asset = fetch.object(at: i)
            let resources = PHAssetResource.assetResources(for: asset)
            guard let resource = resources.first(where: { $0.type == .video }) ?? resources.first(where: { $0.type == .fullSizeVideo }) else { continue }
            let bytes = await localFileSize(of: asset)
            let item = SplitPhotos(albumID: albumID, assetID: asset.localIdentifier,
                                   duration: asset.duration,
                                   bytes: bytes, filename: resource.originalFilename,
                                   creationDate: asset.creationDate, modificationDate: asset.modificationDate,
                                   location: asset.location, isFavorite: asset.isFavorite)
            let dateBits = asset.modificationDate?.timeIntervalSince1970 ?? 0
            // Availability can change when an iCloud asset downloads, so size
            // is display metadata and must not affect cache identity.
            let fingerprint = "\(asset.localIdentifier)|\(asset.creationDate?.timeIntervalSince1970 ?? 0)|\(dateBits)|\(asset.duration)"
            result.append(SplitJob(id: item.id, name: item.filename, duration: item.duration,
                                   bytes: item.bytes, fingerprint: fingerprint, target: .photos(item)))
        }
        return result
    }

    /// Materializes the original video only for the duration of the callback.
    /// This keeps PhotoKit and AVFoundation work outside the main actor while
    /// retaining explicit cancellation and cleanup behavior.
    func withSource(_ body: @Sendable (URL) async throws -> Void) async throws {
        _ = try checkedAlbum()
        let resource = try currentResource()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimpleVisionGallery-Split-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.write(resource, to: url)
        try Task.checkCancellation()
        try await body(url)
    }

    /// Publishes the complete chunk set in one Photos transaction, confirms
    /// every asset and its media before deleting the source into Recently Deleted.
    func publish(_ chunks: [SplitChunk], source: URL, cache: URL) async throws {
        guard !chunks.isEmpty else { throw SplitPhotosError.emptyBatch }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            throw SplitPhotosError.fullAccessRequired
        }
        let album = try checkedAlbum()
        let receiptURL = cache.appendingPathComponent("photos-publication.json")
        var receipt = SplitPhotosPublicationReceipt(assetIDs: [], committed: false)
        if FileManager.default.fileExists(atPath: receiptURL.path) {
            receipt = try JSONDecoder().decode(SplitPhotosPublicationReceipt.self, from: Data(contentsOf: receiptURL))
            guard !receipt.assetIDs.isEmpty else { throw SplitPhotosError.uncertainPreviousPublication }
            if !receipt.committed {
                let previousAssets = PHAsset.fetchAssets(withLocalIdentifiers: receipt.assetIDs, options: nil)
                // A pending transaction may have rolled back before the app
                // stopped. Retry only when PhotoKit confirms every ID is absent.
                if previousAssets.count == receipt.assetIDs.count {
                    receipt.committed = true
                    try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
                } else {
                    guard previousAssets.count == 0,
                          PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
                        throw SplitPhotosError.uncertainPreviousPublication
                    }
                    _ = try checkedAlbum()
                    try FileManager.default.removeItem(at: receiptURL)
                }
            }
        }
        if !receipt.committed {
            try Task.checkCancellation()
            // Write a pending receipt in the transaction block, before PhotoKit
            // commits. Its IDs let a later launch distinguish rollback from a
            // completed publication whose committed flag was not yet saved.
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    guard let change = PHAssetCollectionChangeRequest(for: album) else { return }
                    var placeholders: [PHObjectPlaceholder] = []
                    for chunk in chunks {
                        let creation = PHAssetCreationRequest.forAsset()
                        creation.creationDate = self.creationDate
                        creation.location = self.location
                        creation.isFavorite = self.isFavorite
                        let name = Self.chunkName(self.filename, index: chunk.index)
                        creation.addResource(with: .video, fileURL: chunk.url, options: Self.resourceOptions(filename: name))
                        guard let placeholder = creation.placeholderForCreatedAsset else { return }
                        placeholders.append(placeholder)
                    }
                    change.addAssets(placeholders as NSArray)
                    let pending = SplitPhotosPublicationReceipt(assetIDs: placeholders.map(\.localIdentifier), committed: false)
                    try? JSONEncoder().encode(pending).write(to: receiptURL, options: .atomic)
                }
            } catch {
                try? FileManager.default.removeItem(at: receiptURL)
                throw error
            }
            guard let data = try? Data(contentsOf: receiptURL) else { throw SplitPhotosError.uncertainPreviousPublication }
            var pending = try JSONDecoder().decode(SplitPhotosPublicationReceipt.self, from: data)
            guard !pending.assetIDs.isEmpty else { throw SplitPhotosError.uncertainPreviousPublication }
            pending.committed = true
            try JSONEncoder().encode(pending).write(to: receiptURL, options: .atomic)
            receipt = pending
        }
        guard receipt.committed else { throw SplitPhotosError.uncertainPreviousPublication }
        guard receipt.assetIDs.count == chunks.count, Set(receipt.assetIDs).count == chunks.count,
              !receipt.assetIDs.contains(assetID) else { throw SplitPhotosError.incompleteCommit }
        let membership = PHAsset.fetchAssets(in: album, options: nil)
        let committed = PHAsset.fetchAssets(withLocalIdentifiers: receipt.assetIDs, options: nil)
        guard committed.count == chunks.count else { throw SplitPhotosError.incompleteCommit }
        var committedAssets: [String: PHAsset] = [:]
        committed.enumerateObjects { asset, _, _ in committedAssets[asset.localIdentifier] = asset }
        for (chunk, id) in zip(chunks, receipt.assetIDs) {
            try Task.checkCancellation()
            guard let asset = committedAssets[id], membership.index(of: asset) != NSNotFound, asset.mediaType == .video,
                  abs(asset.duration - chunk.duration) <= max(1.0, chunk.duration * 0.08),
                  let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video }) else {
                throw SplitPhotosError.incompleteCommit
            }
            let probeURL = cache.appendingPathComponent("verify-\(chunk.index).mov")
            try? FileManager.default.removeItem(at: probeURL)
            try await Self.write(resource, to: probeURL)
            defer { try? FileManager.default.removeItem(at: probeURL) }
            try chunk.verifyCopy(at: probeURL)
        }

        let currentResource = try currentResource()
        let currentURL = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleVisionGallery-SourceCheck-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: currentURL) }
        try await Self.write(currentResource, to: currentURL)
        guard try SplitChunk.hash(currentURL) == SplitChunk.hash(source) else { throw SplitPhotosError.sourceChanged }
        let finalMembership = PHAsset.fetchAssets(in: try checkedAlbum(), options: nil)
        for chunkAsset in committedAssets.values {
            guard finalMembership.index(of: chunkAsset) != NSNotFound else { throw SplitPhotosError.incompleteCommit }
        }
        try Task.checkCancellation()
        let receiptIDs = receipt.assetIDs
        let expectedModificationDates = committedAssets.mapValues(\.modificationDate)
        let expectedChunkCount = chunks.count
        let deletionPreconditions = SplitPhotosDeletionPreconditions()
        try await PHPhotoLibrary.shared().performChanges {
            // Membership and chunk identities can change while the export and
            // verification work runs. Recheck the complete transaction here.
            guard let currentAlbum = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [self.albumID], options: nil
            ).firstObject,
                  let current = PHAsset.fetchAssets(withLocalIdentifiers: [self.assetID], options: nil).firstObject,
                  current.mediaType == .video,
                  current.creationDate == self.creationDate, current.modificationDate == self.modificationDate,
                  PHAsset.fetchAssets(in: currentAlbum, options: nil).index(of: current) != NSNotFound else { return }
            let currentChunks = PHAsset.fetchAssets(withLocalIdentifiers: receiptIDs, options: nil)
            guard currentChunks.count == expectedChunkCount else { return }
            let albumMembers = PHAsset.fetchAssets(in: currentAlbum, options: nil)
            var currentChunkIDs = Set<String>()
            currentChunks.enumerateObjects { chunkAsset, _, _ in
                guard chunkAsset.mediaType == .video,
                      let expectedDate = expectedModificationDates[chunkAsset.localIdentifier],
                      chunkAsset.modificationDate == expectedDate,
                      albumMembers.index(of: chunkAsset) != NSNotFound else { return }
                currentChunkIDs.insert(chunkAsset.localIdentifier)
            }
            guard currentChunkIDs == Set(receiptIDs) else { return }
            deletionPreconditions.markPassed()
            PHAssetChangeRequest.deleteAssets([current] as NSArray)
        }
        guard deletionPreconditions.passed else { throw SplitPhotosError.sourceChanged }
        guard PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).count == 0 else {
            throw SplitPhotosError.sourceDeletionUnconfirmed
        }
    }

    private func checkedAlbum() throws -> PHAssetCollection {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject,
              album.canPerform(.addContent) else { throw SplitPhotosError.albumUnavailable }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              asset.canPerform(.delete), asset.modificationDate == modificationDate,
              PHAsset.fetchAssets(in: album, options: nil).index(of: asset) != NSNotFound else {
            throw SplitPhotosError.sourceChanged
        }
        return album
    }

    private func currentResource() throws -> PHAssetResource {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              asset.mediaType == .video, asset.modificationDate == modificationDate else {
            throw SplitPhotosError.sourceChanged
        }
        let resources = PHAssetResource.assetResources(for: asset)
        // Never replace an edited video with chunks of the unedited original.
        if let rendered = resources.first(where: { $0.type == .fullSizeVideo }) { return rendered }
        guard !resources.contains(where: { $0.type == .adjustmentData }),
              let resource = resources.first(where: { $0.type == .video }) else { throw SplitPhotosError.sourceUnavailable }
        return resource
    }

    private static func write(_ resource: PHAssetResource, to url: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    private static func resourceOptions(filename: String) -> PHAssetResourceCreationOptions {
        let options = PHAssetResourceCreationOptions()
        options.originalFilename = filename
        return options
    }

    private static func chunkName(_ filename: String, index: Int) -> String {
        let base = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        return String(format: "%@-part-%04d.mov", base, index + 1)
    }

    private static func localFileSize(of asset: PHAsset) async -> Int64 {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = false
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                guard let urlAsset = avAsset as? AVURLAsset,
                      let attributes = try? FileManager.default.attributesOfItem(atPath: urlAsset.url.path),
                      let size = attributes[.size] as? NSNumber else { continuation.resume(returning: 0); return }
                continuation.resume(returning: size.int64Value)
            }
        }
    }
}

private nonisolated struct SplitPhotosPublicationReceipt: Codable, Sendable {
    var assetIDs: [String]
    var committed: Bool
}

private nonisolated final class SplitPhotosDeletionPreconditions: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var passed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func markPassed() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

nonisolated enum SplitPhotosError: LocalizedError {
    case fullAccessRequired, albumUnavailable, sourceUnavailable, sourceChanged
    case emptyBatch, incompleteCommit, uncertainPreviousPublication, sourceDeletionUnconfirmed
    var errorDescription: String? {
        switch self {
        case .fullAccessRequired: return "Full Photos access is required to split and verify videos."
        case .albumUnavailable: return "This Photos album is unavailable or cannot accept new videos."
        case .sourceUnavailable: return "The source video is no longer available."
        case .sourceChanged: return "The source video changed during splitting. The original was kept."
        case .emptyBatch: return "No verified chunks were provided."
        case .incompleteCommit: return "Photos did not confirm every video chunk in the album. The original was kept."
        case .uncertainPreviousPublication: return "A prior Photos publication needs review before retrying."
        case .sourceDeletionUnconfirmed: return "Photos did not confirm the source moved to Recently Deleted."
        }
    }
}
