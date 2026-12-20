// Target audience: agents. These doubles do not exercise PhotoKit.
import Foundation
struct PHAsset: Sendable { let localIdentifier: String }
enum GalleryMediaItem { case photos(PHAsset), filesystem }
nonisolated enum Injected: Error { case failed }
/// Capture queue activity and inject Photos failures without calling PhotoKit.
@MainActor final class GalleryViewerStore {
    static let shared = GalleryViewerStore()
    var captured: [String] = []
    var completed: [String] = []
    var failures: [String] = []
    var batches: [[String]] = []
    var failing: Set<String> = []
    var photoDelay = 10
    func stageQueuedDelete(_ request: GalleryDeleteRequest, asset: PHAsset?) { captured.append(request.itemID) }
    func finishQueuedDelete(_ request: GalleryDeleteRequest, succeeded: Bool) {
        completed.append(request.itemID)
        if !succeeded { failures.append(request.itemID) }
    }
    func performQueuedPhotoDeletes(_ requests: [GalleryDeleteRequest], onPhotosWaitChanged: @escaping @MainActor (Bool) -> Void) async -> [UUID: Error] {
        batches.append(requests.map(\.itemID))
        onPhotosWaitChanged(true)
        try? await Task.sleep(for: .milliseconds(photoDelay))
        onPhotosWaitChanged(false)
        return Dictionary(uniqueKeysWithValues: requests.filter { failing.contains($0.itemID) }.map { ($0.id, Injected.failed as Error) })
    }
    func performQueuedPhotoMove(_ request: GalleryDeleteRequest, onPhotosWaitChanged: @escaping @MainActor (Bool) -> Void) async -> Error? {
        batches.append(["move:" + request.itemID])
        onPhotosWaitChanged(true)
        try? await Task.sleep(for: .milliseconds(photoDelay))
        onPhotosWaitChanged(false)
        return failing.contains(request.itemID) ? Injected.failed : nil
    }
    func refreshAlbums() async {}
    func reset() { captured = []; completed = []; failures = []; batches = []; failing = []; photoDelay = 10 }
}
/// Exercise the production queue against fakes to check ordering and recovery.
@main struct Check {
    @MainActor static func idle(_ queue: GalleryDeleteQueue) async {
        let limit = ContinuousClock.now + .seconds(10)
        while queue.pendingCount != 0 && ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(5)) }
        precondition(queue.pendingCount == 0, "queue timed out")
    }
    @MainActor static func photo(_ id: String) {
        GalleryDeleteQueue.shared.enqueueRecycle(item: .photos(.init(localIdentifier: id)), sourceAlbumID: nil)
    }
    @MainActor static func main() async {
        let queue = GalleryDeleteQueue.shared, store = GalleryViewerStore.shared
        for n in 0..<40 {
            photo("p\(n)")
        }
        await idle(queue)
        precondition(store.completed == store.captured, "mixed requests must complete in global FIFO order")
        precondition(store.batches.map(\.count) == [40])
        store.reset()
        photo("a"); photo("b"); photo("a"); photo("c")
        await idle(queue)
        precondition(store.batches.map(\.count) == [3], "contiguous requests should coalesce")
        precondition(store.completed == store.captured)
        store.reset()
        store.failing = ["bad"]
        photo("bad"); photo("ok")
        await idle(queue)
        precondition(store.failures == ["bad"] && queue.errorMessage != nil, "failure must survive later success")
        photo("new")
        precondition(queue.errorMessage == nil, "accepted request clears prior error")
        await idle(queue)
        store.reset()
        queue.enqueueMove(item: .photos(.init(localIdentifier: "one")), sourceAlbumID: "source", sessionID: UUID(), action: .moveToPhotos(destinationID: "dest", newName: nil))
        photo("two")
        await idle(queue)
        precondition(store.completed == store.captured, "mixed moves and deletes must complete in capture order")
        precondition(store.batches == [["move:one"], ["two"]])
        store.reset(); store.failing = ["bad-move"]
        queue.enqueueMove(item: .photos(.init(localIdentifier: "bad-move")), sourceAlbumID: "source", sessionID: UUID(), action: .moveToPhotos(destinationID: "dest", newName: nil))
        photo("later")
        await idle(queue)
        precondition(store.failures == ["bad-move"] && store.completed == ["bad-move", "later"], "a failed move must not drop later requests")
        store.reset()
        var bulkResult: Bool? = nil
        precondition(queue.enqueuePhotos([.init(localIdentifier: "bad"), .init(localIdentifier: "ok")], sourceAlbumID: "bin", permanently: true) { bulkResult = $0 })
        store.failing = ["bad"]
        await idle(queue)
        precondition(bulkResult == false, "partial failure must be reported")
        store.reset()
        var duplicateCompletionCalls = 0
        photo("duplicate")
        precondition(!queue.enqueuePhotos([.init(localIdentifier: "duplicate")], sourceAlbumID: "bin", permanently: true) { _ in duplicateCompletionCalls += 1 })
        await idle(queue)
        precondition(duplicateCompletionCalls == 0, "rejected bulk input must not call completion")
        store.reset()
        queue.photosWatchdogDelay = .milliseconds(20)
        store.photoDelay = 200
        photo("slow")
        let deadline = ContinuousClock.now + .seconds(2)
        while !queue.photosUnresponsive && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        precondition(queue.photosUnresponsive)
        await idle(queue)
        precondition(!queue.photosUnresponsive)
        queue.photosWatchdogDelay = .seconds(20)
        print("PASS production queue with fake Photos backend")
    }
}
