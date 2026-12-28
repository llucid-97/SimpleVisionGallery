// Target audience: Gallery maintainers. Appended to the store in a disposable simulator build only.
import SwiftUI
import AVFoundation
import Photos

@main struct ViewerApp: App {
    var body: some Scene {
        WindowGroup { ViewerFixture() }
            .defaultSize(width: 1320, height: 920)
    }
}

struct ViewerFixture: View {
    @State private var value: GalleryViewerWindowValue?
    @State private var failure: String?
    private let args = ProcessInfo.processInfo.arguments
    var body: some View {
        Group {
            if let value {
                GalleryViewerWindowRoot(value: value)
            } else if let failure { Text(failure) }
            else { ProgressView() }
        }.task {
            guard value == nil else { return }
            let store = GalleryViewerStore.shared
            let still = args.contains("-sharp")
            var photos: PHFetchResult<PHAsset>?
            if args.contains("-photos") {
                guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
                    failure = "Photos permission missing"
                    return
                }
                let url = Bundle.main.url(forResource: "fixture", withExtension: "mp4")!
                var id: String?
                do {
                    try await PHPhotoLibrary.shared().performChanges {
                        id = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)?
                            .placeholderForCreatedAsset?.localIdentifier
                    }
                    guard let id else { failure = "No generated asset"; return }
                    photos = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
                    guard photos?.count == 1 else { failure = "Missing generated asset"; return }
                } catch { failure = error.localizedDescription; return }
            }
            var ids = [store.fixtureSession(still: still, photos: photos)]
            if args.contains("-pair") { ids.append(store.fixtureSession()) }
            // The UI test uses the first matching control, in the first pane.
            let target = store.session(ids[0])!.currentItem!.localIdentifier
            let test = ProcessInfo.processInfo.environment["GALLERY_RPA_CASE"]!
            try! target.write(to: FileManager.default.temporaryDirectory
                .appendingPathComponent("\(test).target"), atomically: true, encoding: .utf8)
            value = GalleryViewerWindowValue(id: UUID(), sessionIDs: ids)
        }
    }
}

enum ViewerRPADeleteIntent {
    static func record(_ action: String, _ identifier: String) {
        let test = ProcessInfo.processInfo.environment["GALLERY_RPA_CASE"]!
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(test).\(UUID().uuidString).intent")
        try! "\(action)\t\(identifier)".write(to: url, atomically: true, encoding: .utf8)
    }
}

// A mounted surface counts even if its transport is paused or the frame is black.
@MainActor func traceStage(_ media: GalleryViewerMedia, session: GalleryViewerSession) async {
    let item = session.currentItem!
    let key = "\(session.id):\(item.localIdentifier)"
    let isVideo = item.mediaType == .video
    let test = ProcessInfo.processInfo.environment["GALLERY_RPA_CASE"]!
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(test).\(UUID()).live")
    defer { try? FileManager.default.removeItem(at: url) }
    var previous = ""
    var last = Double.nan
    while !Task.isCancelled {
        let time = media.player?.currentTime().seconds ?? .nan
        let state = isVideo ? (time > last && media.player?.timeControlStatus == .playing ? "playing" : "waiting") : "photo"
        if previous != state {
            try! "\(key)\t\(state)".write(to: url, atomically: true, encoding: .utf8)
            previous = state
        }
        last = time
        try? await Task.sleep(for: .milliseconds(150))
    }
}

extension GalleryViewerStore {
    func fixtureSession(still: Bool = false, photos: PHFetchResult<PHAsset>? = nil) -> UUID {
        let url = Bundle.main.url(forResource: "fixture", withExtension: still ? "png" : "mp4")!
        let albumID = UUID()
        let records = (0..<3).map { i in
            GalleryFilesystemMediaRecord(id: "filesystem.rpa.\(albumID).\(i)", albumID: albumID, fileURL: url,
                filename: still ? "Photo-\(i).png" : "Video-\(i).mp4", mediaKind: still ? .photo : .video,
                creationDate: Date(), modificationDate: Date(), fileSize: 1000, pixelWidth: 960,
                pixelHeight: 540, duration: still ? nil : 60, relativePath: url.lastPathComponent)
        }
        let bin = ProcessInfo.processInfo.arguments.contains("-bin")
        let album = GalleryAlbum(id: "rpa", title: bin ? "Recycle Bin" : "Synthetic media",
            assetCount: photos?.count ?? records.count, collection: nil, coverAsset: nil, photoCount: 0, videoCount: 3)
        let snapshot = GalleryViewerSnapshot(id: UUID(), album: album, fetch: photos ?? PHFetchResult<PHAsset>(),
            displayOrder: photos == nil ? [-1,-2,-3] : nil, filesystemRecords: photos == nil ? records : [])
        let playlist = GalleryViewerPlaylist(snapshot)
        playlists[snapshot.id] = playlist
        let session = GalleryViewerSession(playlist: playlist, cursor: 0)
        sessions[session.id] = session
        return session.id
    }
}
