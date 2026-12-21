import Foundation

nonisolated enum GalleryDeleteAction: Sendable, Equatable {
    case recycle, permanent
    case moveToPhotos(destinationID: String?, newName: String?)
    case removeFromAlbum
}

// Capture the target and session at the tap so later asynchronous work uses the same intent.
nonisolated struct GalleryDeleteRequest: Identifiable, Sendable {
    enum Target: Sendable {
        case photos(String, sourceAlbumID: String?)
    }
    let id = UUID()
    let target: Target
    let action: GalleryDeleteAction
    let sessionID: UUID?
    var itemID: String {
        switch target {
        case .photos(let id, _): id
        }
    }
}

/// Pending targets remain owned until their batch completes, including taps made during an await.
nonisolated struct GalleryDeleteFIFO {
    private(set) var waiting: [GalleryDeleteRequest] = []
    private(set) var active: [GalleryDeleteRequest] = []
    private(set) var identifiers = Set<String>()

    mutating func append(_ request: GalleryDeleteRequest) -> Bool {
        guard identifiers.insert(request.itemID).inserted else { return false }
        waiting.append(request)
        return true
    }
    mutating func takeBatch() -> [GalleryDeleteRequest] {
        precondition(active.isEmpty)
        active = waiting
        waiting.removeAll(keepingCapacity: true)
        return active
    }
    mutating func finish(failed: Set<UUID>) -> [GalleryDeleteRequest] {
        let failures = active.filter { failed.contains($0.id) }
        for request in active { identifiers.remove(request.itemID) }
        active.removeAll(keepingCapacity: true)
        return failures
    }
}

#if os(visionOS)
import Combine
import OSLog
@preconcurrency import Photos

@MainActor
// Own pending deletes and their worker so views share one ordered operation stream.
final class GalleryDeleteQueue: ObservableObject {
    static let shared = GalleryDeleteQueue()
    @Published private(set) var pendingCount = 0
    @Published private(set) var photosUnresponsive = false
    @Published private(set) var errorMessage: String?
    private var fifo = GalleryDeleteFIFO()
    private var worker: Task<Void, Never>?
    private var photosWatchdog: Task<Void, Never>?
    var photosWatchdogDelay: Duration = .seconds(20)
    private final class BulkCompletion {
        var remaining: Int
        var failed = false
        let completion: @MainActor (Bool) -> Void
        init(count: Int, completion: @escaping @MainActor (Bool) -> Void) {
            remaining = count; self.completion = completion
        }
    }
    private var bulkCompletions: [UUID: BulkCompletion] = [:]
    private(set) var pendingPhotoAssets: [String: PHAsset] = [:]
    private static let log = Logger(subsystem: "com.llucid.simplevisiongallery", category: "viewer-gate")

    var pendingRequests: [GalleryDeleteRequest] { fifo.active + fifo.waiting }

    func isPending(_ identifier: String) -> Bool { fifo.identifiers.contains(identifier) }

    private init() {
    }

    func enqueueRecycle(item: GalleryMediaItem, sourceAlbumID: String?, sessionID: UUID? = nil) {
        switch item {
        case .filesystem:
            // File mutations use the folder service and never enter the Photos queue.
            return
        case .photos(let asset):
            enqueue(.init(target: .photos(asset.localIdentifier, sourceAlbumID: sourceAlbumID),
                action: .recycle, sessionID: sessionID), asset: asset)
        }
    }
    func enqueuePermanentPhotosDelete(asset: PHAsset, sourceAlbumID: String?, sessionID: UUID? = nil) {
        enqueue(.init(target: .photos(asset.localIdentifier, sourceAlbumID: sourceAlbumID),
            action: .permanent, sessionID: sessionID), asset: asset)
    }
    /// Freeze the target before staging so a later cursor change cannot retarget it.
    func enqueueMove(item: GalleryMediaItem, sourceAlbumID: String?, sessionID: UUID,
                     action: GalleryDeleteAction) {
        switch item {
        case .filesystem:
            // File mutations use the folder service and never enter the Photos queue.
            return
        case .photos(let asset):
            enqueue(.init(target: .photos(asset.localIdentifier, sourceAlbumID: sourceAlbumID),
                          action: action, sessionID: sessionID), asset: asset)
        }
    }
    @discardableResult
    func enqueuePhotos(_ assets: [PHAsset], sourceAlbumID: String?, permanently: Bool,
                       completion: (@MainActor (Bool) -> Void)? = nil) -> Bool {
        let ids = assets.map(\.localIdentifier)
        guard !ids.isEmpty else { return false }
        if completion != nil {
            guard Set(ids).count == ids.count,
                  ids.allSatisfy({ !fifo.identifiers.contains($0) }) else { return false }
        }
        let group = completion.map { BulkCompletion(count: assets.count, completion: $0) }
        for asset in assets {
            let request = GalleryDeleteRequest(target: .photos(asset.localIdentifier, sourceAlbumID: sourceAlbumID),
                action: permanently ? .permanent : .recycle, sessionID: nil)
            if let group { bulkCompletions[request.id] = group }
            enqueue(request, asset: asset, publishing: false)
        }
        pendingCount = fifo.identifiers.count
        return true
    }

    /// Stage each accepted target immediately and start one worker to preserve order.
    private func enqueue(_ request: GalleryDeleteRequest, asset: PHAsset? = nil, publishing: Bool = true) {
        guard fifo.append(request) else { return } // Sibling taps on an already pending item coalesce.
        errorMessage = nil
        if let asset { pendingPhotoAssets[asset.localIdentifier] = asset }
        GalleryViewerStore.shared.stageQueuedDelete(request, asset: asset)
        if publishing { pendingCount = fifo.identifiers.count }
        guard worker == nil else { return }
        worker = Task { [weak self] in
            // Coalesce taps without delaying the immediate playlist handoff.
            try? await Task.sleep(for: .milliseconds(40))
            await self?.drain()
        }
    }

    /// Drain each batch before later requests so completion follows capture order.
    private func drain() async {
        var needsAlbumRefresh = false
        while !fifo.waiting.isEmpty {
            let batch = fifo.takeBatch()
            let failures = await executePhotos(batch)
            for request in batch {
                let error = failures[request.id]
                GalleryViewerStore.shared.finishQueuedDelete(request, succeeded: error == nil)
                if error == nil {
                    switch request.action {
                    case .moveToPhotos, .removeFromAlbum: needsAlbumRefresh = true
                    default: break
                    }
                }
                if error == nil {
                    NotificationCenter.default.post(name: .galleryQueuedPhotoDeleteCommitted,
                        object: nil, userInfo: ["request": request])
                }
                if let error { errorMessage = error.localizedDescription }
                pendingPhotoAssets.removeValue(forKey: request.itemID)
            }
            _ = fifo.finish(failed: Set(failures.keys))
            pendingCount = fifo.identifiers.count
            for request in batch {
                guard let group = bulkCompletions.removeValue(forKey: request.id) else { continue }
                group.failed = group.failed || failures[request.id] != nil
                group.remaining -= 1
                if group.remaining == 0 { group.completion(!group.failed) }
            }
        }
        worker = nil
        if needsAlbumRefresh { Task { await GalleryViewerStore.shared.refreshAlbums() } }
    }

    /// Execute Photos requests in capture order and time only the Photos waits.
    private func executePhotos(_ requests: [GalleryDeleteRequest]) async -> [UUID: Error] {
        guard !requests.isEmpty else { return [:] }
        var failures: [UUID: Error] = [:]
        // Mixed delete/move batches must retain capture order through the shared gate.
        var pendingDeletes: [GalleryDeleteRequest] = []
        func flushDeletes() async {
            guard !pendingDeletes.isEmpty else { return }
            failures.merge(await GalleryViewerStore.shared.performQueuedPhotoDeletes(pendingDeletes,
                onPhotosWaitChanged: setPhotosAwaiting)) { _, new in new }
            pendingDeletes.removeAll()
        }
        // Flush contiguous deletes before each move to keep their captured order.
        for request in requests {
            switch request.action {
            case .recycle, .permanent:
                pendingDeletes.append(request)
            case .moveToPhotos, .removeFromAlbum:
                await flushDeletes()
                if let error = await GalleryViewerStore.shared.performQueuedPhotoMove(request, onPhotosWaitChanged: setPhotosAwaiting) { failures[request.id] = error }
            }
        }
        await flushDeletes()
        return failures
    }

    /// Start the timer at the Photos call, never while waiting for the gate.
    private func setPhotosAwaiting(_ waiting: Bool) {
        photosWatchdog?.cancel()
        photosWatchdog = nil
        photosUnresponsive = false
        guard waiting else { return }
        let delay = photosWatchdogDelay
        photosWatchdog = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.photosUnresponsive = true
            Self.log.notice("photos_pending pending_count=\(self.pendingCount, privacy: .public)")
        }
    }
}

extension Notification.Name {
    static let galleryQueuedPhotoDeleteCommitted = Notification.Name("GalleryQueuedPhotoDeleteCommitted")
}
#endif
