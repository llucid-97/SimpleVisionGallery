#if os(visionOS)
import Metal
import SplatCore
import SwiftUI
import UniformTypeIdentifiers
import UIKit

extension UTType {
    static let sharpScene = UTType(importedAs: "com.llucid.sharpscene", conformingTo: .data)
}

/// Keep the package API in one place.
nonisolated enum SharpSceneArchiveAdapter {
    enum Scene: Sendable {
        case portal2d(PortalLayerAsset, backdropPNG: Data?)
        case hemisphere180(HemisphereLayerAsset)
    }

    static var isAvailable: Bool { true }

    static func readThumbnail(from url: URL) throws -> UIImage? {
        UIImage(data: try SharpSceneArchive.readThumbnail(from: url))
    }

    static func read(from url: URL, device: MTLDevice) throws -> Scene {
        guard let queue = device.makeCommandQueue() else { throw CocoaError(.featureUnsupported) }
        switch try SharpSceneArchive.read(from: url, device: device, commandQueue: queue) {
        case let .portal2d(asset, png, _): return .portal2d(asset, backdropPNG: png)
        case let .hemisphere180(asset, _): return .hemisphere180(asset)
        }
    }
}

enum SharpSceneArchiveBridge {
    @concurrent static func thumbnail(_ record: GalleryFilesystemMediaRecord) async throws -> UIImage? {
        let lease = try record.lease()
        return try withExtendedLifetime(lease) { try SharpSceneArchiveAdapter.readThumbnail(from: lease.url) }
    }

    @concurrent static func load(_ record: GalleryFilesystemMediaRecord) async throws -> SharpSceneArchiveAdapter.Scene {
        try Task.checkCancellation()
        guard record.mediaKind == .sharpScene, let device = MTLCreateSystemDefaultDevice() else {
            throw CocoaError(.featureUnsupported)
        }
        let lease = try record.lease()
        return try withExtendedLifetime(lease) {
            try SharpSceneArchiveAdapter.read(from: lease.url, device: device)
        }
    }
}

struct SharpSceneArchivePreview: View {
    let record: GalleryFilesystemMediaRecord
    let owner: UUID
    let media: GalleryViewerMedia
    @Environment(\.openImmersiveSpace) private var open
    @Environment(\.dismissImmersiveSpace) private var dismiss
    @State private var portal: BakedSharpPortal?
    @State private var failure: String?
    @State private var preview: UIImage?
    @State private var loading = false

    var body: some View {
        Group {
            if let portal {
                SharpPortalRealityView(portal: portal, beforeUpload: {}, onFinish: { _, _ in },
                    onFailure: { failure = $0; self.portal = nil })
            } else {
                VStack(spacing: 14) {
                    if let preview {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 260)
                    } else {
                        Image(systemName: "cube.transparent").font(.largeTitle)
                    }
                    Text(record.filename).font(.headline).lineLimit(2)
                    if loading { ProgressView("Opening scene…") }
                    if let failure { Text(failure) }
                    if !SharpSceneArchiveAdapter.isAvailable {
                        Text("Scene playback isn’t available in this version.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task(id: GalleryMediaItem.filesystem(record).cacheKey) {
            portal = nil
            failure = nil
            preview = nil
            guard SharpSceneArchiveAdapter.isAvailable else { return }
            loading = true
            defer { loading = false }
            do {
                let thumbnail = try? await SharpSceneArchiveBridge.thumbnail(record)
                try Task.checkCancellation()
                preview = thumbnail
                let scene = try await SharpSceneArchiveBridge.load(record)
                try Task.checkCancellation()
                switch scene {
                case let .portal2d(asset, png):
                    portal = BakedSharpPortal(conversionID: 0, asset: asset,
                        backdropImage: png.flatMap { UIImage(data: $0)?.cgImage })
                case let .hemisphere180(asset):
                    guard ExperimentalSharpCoordinator.shared.start(item: .filesystem(record), owner: owner,
                        mode: .immersive, open: open, dismiss: dismiss, media: media, archive: asset) else {
                        failure = "Close any other active scene and try again."
                        return
                    }
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
#endif
