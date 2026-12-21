#!/usr/bin/env python3
"""Exercise the split planner, cache and worker pool with generated video media."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
gallery = root / "SimpleVisionGallery/Gallery"
split = gallery / "SplitVideos"

with tempfile.TemporaryDirectory(prefix="gallery-split-videos-") as temporary:
    work = Path(temporary)
    (work / ".delete").touch()
    source = work / "generated-source.mp4"
    # A real, 9-second H.264 fixture with keyframes at one-second intervals.
    subprocess.run([
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
        "-f", "lavfi", "-i", "testsrc=size=320x240:rate=15:duration=9",
        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "15", "-an", str(source),
    ], check=True)
    harness = work / "SplitVideosHost.swift"
    binary = work / "SplitVideosHost"
    harness.write_text(r'''import AVFoundation
import Foundation

nonisolated struct SplitPhotos: Sendable {
    func withSource<T: Sendable>(_ body: @Sendable (URL) async throws -> T) async throws -> T { throw CocoaError(.fileNoSuchFile) }
    func publish(_ chunks: [SplitChunk], source: URL, cache: URL) async throws {}
}
actor Counter {
    var active = 0
    var peak = 0
    var visited: [Int] = []
    func enter(_ index: Int) { active += 1; peak = max(peak, active); visited.append(index) }
    func leave() { active -= 1 }
    func snapshot() -> (Int, [Int]) { (peak, visited) }
}
@main struct Check {
    static func main() async throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let files = FileManager.default
        let albumFolder = root.appendingPathComponent("Split Album", isDirectory: true)
        try files.createDirectory(at: albumFolder, withIntermediateDirectories: true)
        let albumSource = albumFolder.appendingPathComponent("generated-source.mp4")
        try files.copyItem(at: source, to: albumSource)
        let expectedDate = Date(timeIntervalSince1970: 1_700_000_000)
        try files.setAttributes([.creationDate: expectedDate, .modificationDate: expectedDate], ofItemAtPath: albumSource.path)
        let store = GalleryFilesystemAlbumService(root: root)
        let album = try await store.addFolders([albumFolder]).first!
        let originalDigest = try SplitChunk.hash(albumSource)
        let suite = "split-host-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SplitSettings(seconds: 3, maximum: 5, workers: 2)
        settings.save(to: defaults)
        precondition(SplitSettings.load(from: defaults) == settings, "settings did not persist")
        precondition(settings.matches(5.001) && !settings.matches(5), "threshold must be strict")
        let job = try await SplitFolder.videos(albumID: album.id, service: store).first!
        let counter = Counter()
        let failed = LockedStrings()
        await SplitPipeline.run([job], settings: settings, root: root, beforeExport: { _, index in
            await counter.enter(index)
            try await Task.sleep(for: .milliseconds(index == 2 ? 40 : 160))
            await counter.leave()
            if index == 2 { throw NSError(domain: "InjectedFailure", code: 1) }
        }, progress: { _, value in if case .failed(let message) = value { failed.set(message) } })
        precondition(failed.value, "injected failure did not surface")
        precondition(FileManager.default.fileExists(atPath: albumSource.path), "original was removed after partial failure")
        let count = SplitPipeline.cachedCount(job, settings: settings, root: root)
        precondition(count >= 1, "verified chunks were not cached. Failure: \(failed.message)")
        precondition(SplitPipeline.cachedCount(job, settings: SplitSettings(seconds: 2, maximum: 5, workers: 2), root: root) == 0,
                     "cache mixed chunks generated with different segment settings")
        let manifests = try FileManager.default.subpathsOfDirectory(atPath: root.path)
            .filter { $0.hasSuffix("manifest.json") }
        precondition(manifests.count == 1, "resumable manifest was not retained")
        let manifestData = try Data(contentsOf: root.appendingPathComponent(manifests[0]))
        let manifest = try JSONSerialization.jsonObject(with: manifestData) as! [String: Any]
        let cachedIndices = Set((manifest["completed"] as! [[String: Any]]).compactMap { $0["index"] as? Int })
        precondition(cachedIndices.count == count && !cachedIndices.contains(2), "manifest does not list only verified completed chunks")

        let second = Counter()
        await SplitPipeline.run([job], settings: settings, root: root, beforeExport: { _, index in
            await second.enter(index); await second.leave()
            precondition(!cachedIndices.contains(index), "completed cached chunk was re-encoded")
        }, progress: { _, _ in })
        precondition(!FileManager.default.fileExists(atPath: albumSource.path), "original was not recycled after successful publication")
        let children = try FileManager.default.contentsOfDirectory(at: albumFolder, includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey])
            .filter { $0.lastPathComponent.hasPrefix("generated-source_part") && $0.pathExtension == "mov" }
        precondition(children.count == 3, "expected exactly three output chunks")
        var durationTotal = 0.0
        for child in children {
            let asset = AVURLAsset(url: child)
            let tracks = try await asset.load(.tracks)
            let duration = CMTimeGetSeconds(try await asset.load(.duration))
            precondition(tracks.contains(where: { $0.mediaType == .video }) && duration > 2 && duration <= 4, "invalid output chunk duration")
            durationTotal += duration
            let values = try child.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            precondition(values.creationDate == expectedDate && values.contentModificationDate == expectedDate, "dates not retained")
        }
        precondition(abs(durationTotal - 9) < 0.5, "chunks do not cover the complete source")
        let recycle = root.appendingPathComponent("RecycleBin", isDirectory: true)
        let recycled = try FileManager.default.contentsOfDirectory(at: recycle, includingPropertiesForKeys: nil)
        precondition(!recycled.isEmpty, "original was not moved into the filesystem recycle bin")
        let recycledPayloads = FileManager.default.enumerator(at: recycle, includingPropertiesForKeys: nil)!.allObjects.compactMap { $0 as? URL }
            .filter { $0.lastPathComponent == albumSource.lastPathComponent }
        let recycledDigest = try recycledPayloads.count == 1 ? SplitChunk.hash(recycledPayloads[0]) : ""
        precondition(recycledPayloads.count == 1 && recycledDigest == originalDigest,
                     "recycle bin did not retain the unchanged original")
        precondition(SplitPipeline.cachedCount(job, settings: settings, root: root) == 0, "cache was not cleaned after publication")
        let (peak, _) = await counter.snapshot()
        // A worker limit of two must allow overlapping work when the fixture has multiple chunks.
        precondition(peak >= 2, "worker pool did not run concurrently")
        // Exercise a linked child, cancellation, a damaged cache entry and a name collision.
        let parent = root.appendingPathComponent("Parent", isDirectory: true)
        let child = parent.appendingPathComponent("Child", isDirectory: true)
        try files.createDirectory(at: child, withIntermediateDirectories: true)
        let movie = child.appendingPathComponent("video.mp4")
        try files.copyItem(at: source, to: movie)
        let collision = child.appendingPathComponent("video_part001.mov")
        let untouched = Data("keep this file".utf8)
        try untouched.write(to: collision)
        let plan = try await store.inspectFolder(parent)
        let linked = try await store.addFolders(plan, selected: ["Child"], includeRoot: false).first!
        precondition(linked.relativeSubpath == "Child")
        let childJob = try await SplitFolder.videos(albumID: linked.id, service: store).first!
        let serial = SplitSettings(seconds: 3, maximum: 5, workers: 1)
        await Task {
            await SplitPipeline.run([childJob], settings: serial, root: root) { _, state in
                if case .working(completed: 1, total: _) = state {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }.value
        precondition(files.fileExists(atPath: movie.path))
        precondition(SplitPipeline.cachedCount(childJob, settings: serial, root: root) == 1)
        let retained = try files.subpathsOfDirectory(atPath: root.path).first { $0.hasSuffix("/chunk-0.mov") }!
        try Data("damaged".utf8).write(to: root.appendingPathComponent(retained))
        let retry = Counter()
        await SplitPipeline.run([childJob], settings: serial, root: root, beforeExport: { _, index in
            await retry.enter(index)
            await retry.leave()
        }, progress: { _, state in if case .failed(let error) = state { fatalError(error) } })
        let (_, retried) = await retry.snapshot()
        precondition(retried == [0, 1, 2], "invalid cached file was reused")
        let remaining = try Data(contentsOf: collision)
        precondition(remaining == untouched && !files.fileExists(atPath: movie.path))
        let outputs = try await store.records(in: linked.id).filter { ($0.duration ?? 0) > 0 }
        precondition(outputs.count == 3)
        let bin = try await store.binRecords()
        precondition(bin.count == 2 && bin.contains { $0.filename == "video.mp4" })
        print("PASS child bookmark, cancellation, damaged cache rejection and filename collision")
        print("PASS split settings, strict threshold, parallel export, failure cache, resume, chunk validation, date retention and cleanup")
    }
}
nonisolated final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock(); private var stored: String?
    var value: Bool { lock.lock(); defer { lock.unlock() }; return stored != nil }
    var message: String { lock.lock(); defer { lock.unlock() }; return stored ?? "none" }
    func set(_ message: String) { lock.lock(); stored = message; lock.unlock() }
}
''')
    sources = [gallery / "GalleryFilesystemModels.swift", gallery / "GalleryFilesystemAlbumService.swift",
               gallery / "GalleryFilesystemRecycleBin.swift", gallery / "GalleryFilesystemThumbnailDiskStore.swift",
               gallery / "GalleryUnifiedOrder.swift", split / "SplitEngine.swift", split / "SplitBatchIntegrity.swift",
               split / "SplitFolder.swift", split / "SplitPipeline.swift"]
    subprocess.run([
        "swiftc", "-swift-version", "5", "-default-isolation", "MainActor", "-parse-as-library", *map(str, sources), str(harness), "-o", str(binary)
    ], cwd=root, check=True)
    subprocess.run([str(binary), str(source), str(work / "cache")], cwd=root, check=True)
