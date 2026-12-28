// Target audience: agents. Generated data only; exercises production queues and real PhotoKit.
import Foundation
import SwiftUI
import Combine
import Photos
import CryptoKit

private enum QueueProofFailure: Error { case check(String) }
private func requireQueueProof(_ value: Bool, _ step: String) throws {
    if !value { throw QueueProofFailure.check(step) }
}

/// Checks exact generated IDs and window state across queued mutations.
@MainActor final class QueueFunctionalChecks: ObservableObject {
    static let shared = QueueFunctionalChecks()
    @Published var status = "NotStarted"
    private let state = MeasurementState.shared
    private let queue = GalleryDeleteQueue.shared
    private var sessions: [UUID] = []
    private var report: [String: Any] = [:]

    private func writeReport() {
        let url = state.documents.appendingPathComponent("queue-functional-report.json")
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }
    private func check(_ value: Bool, _ step: String) throws {
        try requireQueueProof(value, step)
        report[step] = true
        writeReport()
    }
    private func photosIDs(_ fetch: PHFetchResult<PHAsset>) -> Set<String> {
        Set((0..<fetch.count).map { fetch.object(at: $0).localIdentifier })
    }
    private func binPhotosIDs() -> Set<String> {
        guard let bin = GalleryRecycleBin.existingCollection() else { return [] }
        return photosIDs(PHAsset.fetchAssets(in: bin, options: nil))
    }
    private func waitForQueue() async throws {
        let limit = ContinuousClock.now + .seconds(30)
        while queue.pendingCount > 0 && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(queue.pendingCount == 0, "queue_drained")
    }
    private func failed(_ error: Error) {
        if case QueueProofFailure.check(let step) = error { status = "Failed-" + step }
        else { status = "Failed-system-code-\((error as NSError).code)" }
        report["status"] = status
        writeReport()
    }

    /// Creates two attached viewers after generated Photos have entered the visible snapshot.
    func prepareWindows() {
        status = "PreparingWindows"
        // Wait for the generated library and attach both windows before queue assertions.
        Task {
            // Fail setup immediately if the generated library or either session is unavailable.
            do {
                await state.manager.openLibrarySection(.photos)
                let seedDeadline = ContinuousClock.now + .seconds(30)
                while ContinuousClock.now < seedDeadline {
                    if let snapshot = state.manager.viewerSnapshot(),
                       state.seededPhotoIDs.isSubset(of: photosIDs(snapshot.fetch)) { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard let initial = state.manager.viewerSnapshot(),
                      state.seededPhotoIDs.isSubset(of: photosIDs(initial.fetch)) else {
                    throw QueueProofFailure.check("seeded_photos_visible_before_viewer")
                }
                guard let first = state.store.createSession(from: state.manager, at: 0),
                      let second = state.store.duplicateSession(first) else {
                    throw QueueProofFailure.check("sessions_created")
                }
                sessions = [first, second]
                if let next=state.store.session(first)?.nextItem { CoreTrace.shared.delayedImageKey=next.cacheKey }
                for id in sessions {
                    let value = GalleryViewerWindows.shared.makeWindow(sessionIDs: [id])
                    NotificationCenter.default.post(name: Notification.Name("measurement-open-viewer"), object: value)
                }
                status = "WindowsReady"
            } catch { failed(error) }
        }
    }

    /// Exercises shared prefetch and mixed queued mutations against frozen generated IDs.
    func run() {
        status = "RunningMixed20"
        // Run the stateful matrix in one task so later assertions observe the preceding commits.
        Task {
            // Keep failures tied to their fixed proof step while exercising the complete mutation sequence.
            do {
                guard sessions.count == 2, let first = state.store.session(sessions[0]),
                      let second = state.store.session(sessions[1]) else {
                    throw QueueProofFailure.check("sessions_live")
                }
                let windowsDeadline = ContinuousClock.now + .seconds(10)
                while state.store.session(sessions[0]) != nil,
                      GalleryViewerWindows.shared.proofAttachedCount(for: Set(sessions)) != 2,
                      ContinuousClock.now < windowsDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try check(GalleryViewerWindows.shared.proofAttachedCount(for: Set(sessions)) == 2,
                    "two_native_window_scenes_attached")
                guard let sharedNext=first.nextItem, second.nextItem?.cacheKey == sharedNext.cacheKey else {
                    throw QueueProofFailure.check("two_windows_same_next")
                }
                let sharedKey=sharedNext.cacheKey
                let inflightDeadline=ContinuousClock.now + .seconds(15)
                while !CoreTrace.shared.delayedImageStarted && ContinuousClock.now < inflightDeadline {
                    try await Task.sleep(for:.milliseconds(10))
                }
                try check(CoreTrace.shared.delayedImageStarted,"two_windows_prefetch_in_flight")
                CoreTrace.shared.finishedOwners[sharedKey]=[]
                state.store.next(first.id);state.store.next(second.id)
                let readyDeadline=ContinuousClock.now + .seconds(20)
                while (CoreTrace.shared.finishedOwners[sharedKey]?.count ?? 0) < 2 && ContinuousClock.now < readyDeadline {
                    try await Task.sleep(for:.milliseconds(10))
                }
                try check((CoreTrace.shared.finishedOwners[sharedKey]?.count ?? 0) == 2 &&
                    first.currentItem?.cacheKey == sharedKey && second.currentItem?.cacheKey == sharedKey,
                    "two_windows_same_inflight_result")
                CoreTrace.shared.delayedImageKey=nil
                state.store.previous(first.id);state.store.previous(second.id)
                state.store.shuffle(second.id)
                let initialGrid = state.manager.totalAssetCount
                let initialSession = first.count
                let settleDeadline = ContinuousClock.now + .seconds(5)
                while state.manager.totalAssetCount != first.count && ContinuousClock.now < settleDeadline {
                    try await Task.sleep(for:.milliseconds(20))
                }
                if let sessionSnapshot=state.store.proofSnapshotForSession(first.id),
                   let managerSnapshot=state.manager.viewerSnapshot() {
                    let sessionIDs = photosIDs(sessionSnapshot.fetch)
                    let managerIDs = photosIDs(managerSnapshot.fetch)
                    let onlyManager = managerIDs.subtracting(sessionIDs)
                    report["manager_only_count"] = onlyManager.count
                    report["manager_only_equals_new_seed"] = onlyManager == state.seededPhotoIDs
                    report["manager_seeded_overlap"] = onlyManager.intersection(state.seededPhotoIDs).count
                    report["session_only_count"] = sessionIDs.subtracting(managerIDs).count

                    report["session_native_on_attach"] = sessionSnapshot.nativeCount
                    report["manager_native_on_attach"] = managerSnapshot.nativeCount
                    report["snapshot_ids_equal"] = sessionSnapshot.id == managerSnapshot.id
                }
                report["grid_on_attach"] = initialGrid
                report["session_on_attach"] = initialSession
                report["grid_after_settle"] = state.manager.totalAssetCount
                report["session_after_settle"] = first.count
                if let freshSnapshot = state.manager.viewerSnapshot() {
                    report["fresh_snapshot_count"] = freshSnapshot.count
                    report["fresh_snapshot_native_count"] = freshSnapshot.nativeCount
                }
                writeReport()
                let allPhotos = photosIDs(PHAsset.fetchAssets(with: nil))
                let binBefore = binPhotosIDs()
                let countBefore = first.count
                report["session_before"] = countBefore
                report["grid_before"] = state.manager.totalAssetCount
                report["grid_is_photos_scope"] = state.manager.selectedAlbum?.virtualScope == .photos
                writeReport()
                var photoTargets: [String] = []
                let shuffledNext = second.nextItem?.localIdentifier
                for offset in 0..<20 {
                    guard let item = first.currentItem, let asset = item.photosAsset else {
                        throw QueueProofFailure.check("photo_target_visible")
                    }
                    photoTargets.append(asset.localIdentifier)
                    queue.enqueueRecycle(item: item, sourceAlbumID: nil, sessionID: first.id)
                    if offset == 0 {
                        try check(second.currentItem?.localIdentifier == shuffledNext,
                            "shuffled_successor_preserved")
                    }
                }
                try check(queue.pendingCount == 20, "twenty_pending_no_drops")
                try check(first.count == countBefore - 20 && second.count == countBefore - 20,
                    "both_sessions_hide_twenty_pending")
                report["session_after_staging"] = first.count
                report["grid_after_staging"] = state.manager.totalAssetCount
                report["pending_photos_count"] = queue.pendingRequests.count
                writeReport()
                try check(state.manager.totalAssetCount == countBefore - 20,
                    "grid_hides_twenty_pending")
                let pending = Set(photoTargets)
                try check(!pending.contains(first.currentItem?.localIdentifier ?? "")
                    && !pending.contains(second.currentItem?.localIdentifier ?? ""), "both_cursors_advance")
                var shuffledSeen = Set<String>()
                for _ in 0..<40 {
                    guard let item = second.currentItem else { throw QueueProofFailure.check("shuffle_rank_live") }
                    try check(shuffledSeen.insert(item.localIdentifier).inserted, "shuffle_no_repeat")
                    if second.canGoNext { state.store.next(second.id) } else { break }
                }
                await Task.yield()
                try await waitForQueue()
                try check(photosIDs(PHAsset.fetchAssets(with: nil)) == allPhotos, "photos_library_ids_unchanged")
                try check(binPhotosIDs().subtracting(binBefore) == Set(photoTargets), "exact_twenty_photos_binned")
                report["photo_targets"] = photoTargets
                report["photos_ids_before"] = allPhotos.sorted()
                report["photos_ids_after"] = photosIDs(PHAsset.fetchAssets(with: nil)).sorted()
                writeReport()

                await state.manager.openLibrarySection(.recycleBin)
                let reviewDeadline = ContinuousClock.now + .seconds(10)
                while state.manager.totalAssetCount < photoTargets.count && ContinuousClock.now < reviewDeadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard let entire = await state.manager.prepareEntireRecycleBinDeletionReview() else {
                    throw QueueProofFailure.check("entire_bin_review_created")
                }
                try check(Set(entire.localIdentifiers).isSuperset(of: Set(photoTargets)), "entire_bin_freezes_photos")
                let canceledPhotos = photosIDs(PHAsset.fetchAssets(with: nil))
                try await Task.sleep(for: .milliseconds(50))
                try check(photosIDs(PHAsset.fetchAssets(with: nil)) == canceledPhotos,
                    "cancelled_review_changes_nothing")
                state.manager.clearSelection(silent:true)
                // This fixture uses a uniquely named Photos bin. Remove only its own generated
                // assets from that album, leaving every Photos asset itself intact.
                guard let generatedBin = GalleryRecycleBin.existingCollection() else { throw QueueProofFailure.check("generated_bin_exists") }
                let binFetch=PHAsset.fetchAssets(in:generatedBin,options:nil)
                let ownBinIDs=photosIDs(binFetch)
                try check(ownBinIDs == Set(photoTargets), "generated_bin_contains_only_test_photos")
                let ownPhotos=PHAsset.fetchAssets(withLocalIdentifiers:photoTargets,options:nil)
                let ownAssets=(0..<ownPhotos.count).map { ownPhotos.object(at:$0) }
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCollectionChangeRequest(for:generatedBin)?.removeAssets(ownAssets as NSArray)
                }
                try check(binPhotosIDs().isEmpty && photosIDs(PHAsset.fetchAssets(with:nil)) == allPhotos,
                    "remove_generated_bin_membership_keeps_all_photos")
                await state.manager.openLibrarySection(.photos)

                // Open a second manager before the real Photos transaction commits.
                do {
                    let freshManager = GalleryManager()
                    await freshManager.openLibrarySection(.photos)
                    guard let item = first.currentItem, let raceAsset = item.photosAsset else {
                        throw QueueProofFailure.check("fresh_viewer_photo_target")
                    }
                    queue.enqueueRecycle(item: item, sourceAlbumID: nil, sessionID: first.id)
                    try await waitForQueue()
                    // The other grid can still be sorting after the queue drains.
                    // Inspect the first usable snapshot, even if it still has the old fetch.
                    let start = ContinuousClock.now
                    let deadline = start + .seconds(10)
                    report["fresh_viewer_loading_at_drain"] = freshManager.isLoadingAlbum
                    report["fresh_viewer_sorting_at_drain"] = freshManager.isSortingAssets
                    while (freshManager.isLoadingAlbum || freshManager.isSortingAssets), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    report["fresh_viewer_wait_ms"] = Int(start.duration(to: ContinuousClock.now) / Duration.milliseconds(1))
                    guard freshManager.viewerSnapshot() != nil else {
                        throw QueueProofFailure.check("fresh_viewer_snapshot_ready")
                    }
                    guard let newID = state.store.createSession(from: freshManager, at: 0),
                          let fresh = state.store.session(newID) else {
                        throw QueueProofFailure.check("fresh_viewer_session_created")
                    }
                    let visible = Set(([fresh.currentItem].compactMap { $0 } + fresh.upcomingItems(limit: fresh.count))
                        .map(\.localIdentifier))
                    let grid = Set((0..<freshManager.totalAssetCount).compactMap { freshManager.mediaItem(at: $0)?.localIdentifier })
                    try check(!visible.contains(raceAsset.localIdentifier) && visible == grid,
                        "fresh_viewer_excludes_committed_photo_and_matches_grid")
                    state.store.disposeSession(newID)
                }

                report["status"] = "Passed"
                writeReport()
                status = "Passed"
            } catch { failed(error) }
        }
    }
}
