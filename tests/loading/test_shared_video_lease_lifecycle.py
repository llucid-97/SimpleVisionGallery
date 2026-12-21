# Target audience: developers. Verify filesystem access survives shared video reuse.
from pathlib import Path
import subprocess, sys, tempfile
root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.cwd()
s = (root / 'SimpleVisionGallery/Gallery/GalleryViewerMedia.swift').read_text()
def block(marker):
    start = s.index(marker); begin = s.index('{', start); depth = 0
    for i in range(begin, len(s)):
        if s[i] == '{': depth += 1
        elif s[i] == '}':
            depth -= 1
            if depth == 0: return s[start:i + 1]
    raise ValueError(marker)
parts = [block(m) for m in ['private final class GalleryPreparedVideo', '    private final class WeakVideo', '    func preparedVideo(for asset:', '    private func rememberVideo(']]
code = '''
import Foundation
final class GalleryFilesystemLease { let onRelease: () -> Void; init(_ onRelease: @escaping () -> Void) { self.onRelease = onRelease }; deinit { onRelease() } }
class AVAsset {}
enum GalleryMediaError: Error { case videoPrerollFailed }
final class GalleryPrerollCompletion { func finish(_ result: Result<Void,Error>) {}; func install(_ continuation: CheckedContinuation<Void,Error>) {} }
final class AVPlayerItem { enum Status { case unknown, readyToPlay, failed }; var status: Status = .readyToPlay; var error: Error?; var preferredForwardBufferDuration: Double = 0; init(asset: AVAsset) {} }
final class AVPlayer { enum Status { case unknown, readyToPlay, failed }; enum ActionAtItemEnd { case pause }; var status: Status = .readyToPlay; var error: Error?; var currentItem: AVPlayerItem?; var isMuted = false; var volume: Float = 1; var actionAtItemEnd: ActionAtItemEnd = .pause; init(playerItem: AVPlayerItem) { currentItem = playerItem }; func pause() {}; func cancelPendingPrerolls() {}; func replaceCurrentItem(with item: AVPlayerItem?) { currentItem = item }; func preroll(atRate: Float, completionHandler: @escaping (Bool)->Void) { completionHandler(true) } }
struct VideoPlayerComponent { let avPlayer: AVPlayer; init(avPlayer: AVPlayer) { self.avPlayer = avPlayer } }
func makeSpatialVideoPlayerComponent(for player: AVPlayer) async -> VideoPlayerComponent { VideoPlayerComponent(avPlayer: player) }
struct GalleryMediaItem { let localIdentifier: String }
enum GalleryPrefetchedMedia { case video(GalleryPreparedVideo) }
enum GalleryViewerPreferences { static let globalPrefetchItemBudget = 20 }
@MainActor VIDEO
@MainActor final class Probe {
 struct Retained { var media: GalleryPrefetchedMedia; var access: UInt64 }
 WEAK
 var clock: UInt64 = 0, completedVideos: [String: WeakVideo] = [:], retainedPrefetch: [String: Retained] = [:]
 static func key(for asset: GalleryMediaItem) -> String { asset.localIdentifier }
 LOOKUP
 REMEMBER
 func run() async throws {
  var released = false
  var lease: GalleryFilesystemLease? = GalleryFilesystemLease { released = true }
  let item = GalleryMediaItem(localIdentifier: "filesystem:folder/item.mov")
  var viewer1: GalleryPreparedVideo? = GalleryPreparedVideo(asset: AVAsset(), filesystemLease: lease)
  lease = nil
  weak var weakVideo = viewer1
  rememberVideo(viewer1!, key: item.localIdentifier)
  var viewer2: GalleryPreparedVideo? = preparedVideo(for: item, foreground: true)
  precondition(viewer2 === viewer1)
  viewer1 = nil
  precondition(!released, "the second viewer must keep its filesystem access lease")
  viewer2 = nil
  for _ in 0..<100 where !released { try await Task.sleep(nanoseconds: 1_000_000) }
  precondition(weakVideo == nil && released, "the last viewer must release filesystem access")
  print("PASS: shared filesystem video and last-viewer access lease release")
 }
}
@main struct Main { @MainActor static func main() async throws { try await Probe().run() } }
'''.replace('VIDEO', parts[0].replace('private final class', 'final class', 1)).replace(' WEAK', parts[1].replace('private final class', 'final class', 1)).replace(' LOOKUP', parts[2]).replace(' REMEMBER', parts[3])
with tempfile.TemporaryDirectory() as t:
    p = Path(t); (p / 'test.swift').write_text(code)
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', str(p / 'test.swift'), '-o', str(p / 'test')], check=True)
    subprocess.run([str(p / 'test')], check=True)
