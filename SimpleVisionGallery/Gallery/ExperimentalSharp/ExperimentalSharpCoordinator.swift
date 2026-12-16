#if os(visionOS)
import Combine
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Observation
@preconcurrency import Photos
import SplatCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ExperimentalSharpSpace {
    static let id = "gallery-experimental-sharp"
}

@MainActor
@Observable
final class ExperimentalSharpCoordinator: NSObject, PHPhotoLibraryChangeObserver {
    static let shared = ExperimentalSharpCoordinator()

    enum ModelLocation: String {
        case bundle = "Bundle"
        case documents = "Documents"
        case missing = "Missing"
    }

    struct Presentation: Sendable {
        let token: UUID
        let url: URL
        let mode: SplatViewingMode
    }

    private struct Source: Hashable {
        let id: String
        let revision: Date?
        let vaultID: UUID?

        init(_ item: GalleryMediaItem) {
            id = item.localIdentifier
            revision = item.modificationDate
            vaultID = item.vaultRecord?.id
        }
    }

    private struct CacheKey: Hashable {
        let source: Source
        let mode: SplatViewingMode
    }

    private struct CachedScene {
        let directory: URL
        let ply: URL
        let bytes: Int
    }

    private struct Request {
        let owner: UUID
        let key: CacheKey
        let token: UUID
        let directory: URL
        let dismiss: DismissImmersiveSpaceAction
    }

    private static let cacheDirectory = FileManager.default.temporaryDirectory
        .appending(path: "gallery-experimental-sharp", directoryHint: .isDirectory)
    private static let cacheByteLimit = 384 * 1024 * 1024
    private static let cacheEntryLimit = 4

    private let converter = SharpImageConverter()
    private var cache: [CacheKey: CachedScene] = [:]
    private var usageOrder: [CacheKey] = []
    private var subscriptions: Set<AnyCancellable> = []
    private var request: Request?
    private var work: Task<Void, Never>?
    private var closing = false
    private(set) var presentation: Presentation?
    private(set) var isOpen = false
    private(set) var status: String?
    private(set) var error: String?
    private(set) var statusOwner: UUID?

    var canStart: Bool { work == nil && presentation == nil && !closing }

    static var modelLocation: ModelLocation { findModel().location }

    private static func findModel() -> (location: ModelLocation, url: URL?) {
        if let url = Bundle.main.url(forResource: "Sharp", withExtension: "mlmodelc") {
            return (.bundle, url)
        }
        let url = URL.documentsDirectory.appending(path: "Sharp.mlmodelc", directoryHint: .isDirectory)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return (.documents, url)
        }
        return (.missing, nil)
    }

    static func clearStaleFiles() {
        // Disk entries only live for this process. Clear files left by an interrupted run.
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    private override init() {
        super.init()
        PHPhotoLibrary.shared().register(self)

        let notifications = NotificationCenter.default
        notifications.publisher(for: .galleryVaultWillLock).sink { [weak self] _ in
            self?.invalidate { $0.vaultID != nil }
        }.store(in: &subscriptions)
        notifications.publisher(for: .galleryPhotosAccessDidRevoke).sink { [weak self] _ in
            self?.invalidate { $0.vaultID == nil }
        }.store(in: &subscriptions)
        notifications.publisher(for: .galleryVaultDidHideItems).sink { [weak self] note in
            let ids = note.userInfo?["sourceIdentifierSet"] as? Set<String> ?? []
            self?.invalidate { ids.contains($0.id) }
        }.store(in: &subscriptions)
        GalleryVaultService.shared.$records.sink { [weak self] records in
            guard let self else { return }
            // Only check the bounded set of sources referenced by SHARP.
            let sources = self.sources.filter { $0.vaultID != nil }
            guard !sources.isEmpty else { return }
            let wanted = Set(sources.compactMap(\.vaultID))
            let live = Set(records.lazy.filter { wanted.contains($0.id) }.map { Source(.vault($0)) })
            self.invalidate { $0.vaultID != nil && !live.contains($0) }
        }.store(in: &subscriptions)
        notifications.publisher(for: UIApplication.didBecomeActiveNotification).sink { [weak self] _ in
            self?.revalidatePhotos()
        }.store(in: &subscriptions)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in self?.revalidatePhotos() }
    }

    private var sources: Set<Source> {
        var sources = Set(cache.keys.map(\.source))
        if let request { sources.insert(request.key.source) }
        return sources
    }

    private func revalidatePhotos() {
        let photos = sources.filter { $0.vaultID == nil }
        guard !photos.isEmpty else { return }
        let visible = Self.visiblePhotos(ids: photos.map(\.id))
        invalidate { $0.vaultID == nil && !visible.contains($0) }
    }

    private static func visiblePhotos(ids: [String]) -> Set<Source> {
        let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard access == .authorized || access == .limited else { return [] }
        let results = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        return Set((0..<results.count).map { Source(.photos(results.object(at: $0))) })
    }

    private func invalidate(where matches: (Source) -> Bool) {
        if let request, matches(request.key.source) {
            cancel(owner: request.owner)
            revokeWorkspace(request.directory)
        }
        for key in usageOrder.filter({ matches($0.source) }) { evict(key) }
    }

    private func revokeWorkspace(_ directory: URL) {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else { return }
        let retired = directory.appendingPathExtension("revoked")
        defer { try? files.removeItem(at: retired) }
        // Replace the folder with a file in one step. SplatCore can be in a
        // synchronous prediction and would otherwise recreate a removed folder
        // when it starts its export. The request removes the file as it unwinds.
        do {
            try Data().write(to: retired, options: .atomic)
            if renamex_np(directory.path, retired.path, UInt32(RENAME_SWAP)) == 0 { return }
        } catch { }
        try? files.removeItem(at: directory)
    }

    func start(item: GalleryMediaItem, owner: UUID, mode: SplatViewingMode,
               open: OpenImmersiveSpaceAction, dismiss: DismissImmersiveSpaceAction) {
        guard canStart else { return }
        statusOwner = owner
        error = nil
        guard let model = Self.findModel().url else {
            error = "Sharp.mlmodelc is missing. Add it to the app bundle or Documents."
            return
        }
        let key = CacheKey(source: Source(item), mode: mode)
        let token = UUID()
        let directory = Self.cacheDirectory.appending(path: token.uuidString, directoryHint: .isDirectory)
        let next = Request(owner: owner, key: key, token: token, directory: directory, dismiss: dismiss)
        request = next
        status = "Preparing SHARP scene…"
        work = Task {
            defer {
                work = nil
                if presentation?.token != token && request?.token == token { request = nil }
                if cache[key]?.directory != directory { try? FileManager.default.removeItem(at: directory) }
                status = nil
            }
            do {
                try verifyAccess(to: key.source)
                let sceneURL: URL
                if let cached = cache[key], FileManager.default.fileExists(atPath: cached.ply.path),
                   FileManager.default.fileExists(atPath: cached.ply.deletingPathExtension().appendingPathExtension("camera.json").path) {
                    touch(key)
                    sceneURL = cached.ply
                } else {
                    evict(key)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                        attributes: [.protectionKey: FileProtectionType.complete])
                    status = "Reading photo…"
                    let data = try await GalleryVaultMediaRequest.imageData(item)
                    try Task.checkCancellation()
                    let progress: @Sendable (String) -> Void = { message in
                        Task { @MainActor in
                            let coordinator = Self.shared
                            guard coordinator.request?.token == token, coordinator.status != nil,
                                  coordinator.presentation == nil, coordinator.statusOwner == owner else { return }
                            coordinator.status = message
                        }
                    }
                    sceneURL = try await Self.generate(data: data, mode: mode, model: model, directory: directory,
                                                       converter: converter, progress: progress)
                    try Task.checkCancellation()
                    try verifyAccess(to: key.source)
                    try remember(sceneURL, directory: directory, for: key)
                }
                try Task.checkCancellation()
                status = "Opening 3D scene…"
                presentation = Presentation(token: token, url: sceneURL, mode: mode)
                switch await open(id: ExperimentalSharpSpace.id) {
                case .opened:
                    guard presentation?.token == token else {
                        await next.dismiss()
                        return
                    }
                    isOpen = true
                    if Task.isCancelled || error != nil {
                        await dismissPresentation(next)
                    }
                case .userCancelled:
                    presentation = nil
                case .error:
                    presentation = nil
                    if !Task.isCancelled { error = "Couldn’t open the SHARP scene." }
                @unknown default:
                    presentation = nil
                    if !Task.isCancelled { error = "Couldn’t open the SHARP scene." }
                }
            } catch is CancellationError {
                // Navigation and privacy changes cancel the current request.
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func close() {
        guard let request, isOpen, !closing else { return }
        closing = true
        Task { await dismissPresentation(request) }
    }

    func cancel(owner: UUID) {
        if statusOwner == owner {
            statusOwner = nil
            status = nil
            error = nil
        }
        guard request?.owner == owner else { return }
        work?.cancel()
        close()
    }

    private func dismissPresentation(_ request: Request) async {
        closing = true
        await request.dismiss()
        clearPresentation(token: request.token)
        closing = false
    }

    func rendererFailed(token: UUID, message: String) {
        guard presentation?.token == token else { return }
        if statusOwner != nil { error = message }
        close()
    }

    func rendererStopped(token: UUID) {
        clearPresentation(token: token)
    }

    private func clearPresentation(token: UUID) {
        guard presentation?.token == token else { return }
        presentation = nil
        isOpen = false
        if work == nil { request = nil }
    }

    private func verifyAccess(to source: Source) throws {
        if let id = source.vaultID {
            guard GalleryVaultStorage.shared.isUnlocked,
                  GalleryVaultService.shared.records.contains(where: { $0.id == id && $0.modificationDate == source.revision })
            else { throw GenerationError.sourceUnavailable }
        } else if !Self.visiblePhotos(ids: [source.id]).contains(source) {
            throw GenerationError.sourceUnavailable
        }
    }

    private func remember(_ ply: URL, directory: URL, for key: CacheKey) throws {
        let camera = ply.deletingPathExtension().appendingPathExtension("camera.json")
        let plyBytes = try ply.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let cameraBytes = try camera.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let bytes = plyBytes + cameraBytes
        guard bytes <= Self.cacheByteLimit else { throw GenerationError.sceneTooLarge }
        while let oldest = usageOrder.first, cache.count >= Self.cacheEntryLimit ||
                cache.values.reduce(bytes, { $0 + $1.bytes }) > Self.cacheByteLimit {
            evict(oldest)
        }
        cache[key] = CachedScene(directory: directory, ply: ply, bytes: bytes)
        touch(key)
    }

    private func touch(_ key: CacheKey) {
        usageOrder.removeAll { $0 == key }
        usageOrder.append(key)
    }

    private func evict(_ key: CacheKey) {
        usageOrder.removeAll { $0 == key }
        if let scene = cache.removeValue(forKey: key) {
            try? FileManager.default.removeItem(at: scene.directory)
        }
    }

    private enum GenerationError: LocalizedError {
        case invalidImage, sceneTooLarge, sourceUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidImage: return "Couldn’t decode this photo for SHARP."
            case .sourceUnavailable: return "This photo is no longer available."
            case .sceneTooLarge: return "This SHARP scene is too large to keep on this device."
            }
        }
    }

    @concurrent
    nonisolated private static func generate(data: Data, mode: SplatViewingMode, model: URL, directory: URL,
                                 converter: SharpImageConverter, progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let files = FileManager.default
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw GenerationError.invalidImage }

        switch mode {
        case .portal:
            let suffix = CGImageSourceGetType(source).flatMap { UTType($0 as String)?.preferredFilenameExtension }
            let input = directory.appendingPathComponent("photo").appendingPathExtension(suffix ?? "image")
            try data.write(to: input, options: [.atomic, .completeFileProtection])
            defer { try? files.removeItem(at: input) }
            try Task.checkCancellation()

            // At the pinned revision this overload unloads the model after prediction.
            let result = try await converter.convert(imageURL: input, modelURL: model, outputDirectory: directory,
                                                       progress: { message in
                if message == "Generating splats" { try? FileManager.default.removeItem(at: input) }
                progress(message)
            }, keepModelLoaded: false)
            try files.removeItem(at: result.metricsURL)
            return result.sceneURL

        case .immersive:
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            guard let width = properties?[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties?[kCGImagePropertyPixelHeight] as? Int,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(width, height)
                  ] as CFDictionary) else { throw GenerationError.invalidImage }

            let ply = directory.appendingPathComponent("scene.ply")
            var crop = 0
            let result = try await ERP180Pipeline.generate(
                erp: image, inputURL: directory.appendingPathComponent("photo"), plyURL: ply,
                model: ERP180ModelMetadata(focalInputRoute: "SplatCore convertToCloud"),
                maxSplats: 2_000_000, inferenceDidFinish: {
                    // Pipeline awaits this from a defer, before scale solving or PLY export.
                    await converter.unloadModel()
                    progress("Merging 180° scene…")
                }
            ) { image, focalLength in
                crop += 1
                progress("Generating crop \(crop) of 7…")
                let cloud = try await converter.convertToCloud(cgImage: image, focalLengthPx: focalLength,
                    sourceImage: "photo", modelURL: model, keepModelLoaded: true)
                try Task.checkCancellation()
                return try localGaussians(from: cloud)
            }
            try files.removeItem(at: result.manifestURL)
            return result.plyURL
        }
    }

    nonisolated private static func localGaussians(from cloud: SharpGaussianCloud) throws -> [ERP180LocalGaussian] {
        // Match SharpGaussianExport.write(cloud:): positions are already metric
        // OpenCV XYZ, scales are linear sigma, and rotations store WXYZ in SIMD xyzw
        // lanes. RGB needs the sRGB transfer before SH DC. Opacity is linear alpha.
        func dc(_ linear: Float) -> Float {
            let c = Double(linear)
            let srgb = c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
            return Float((srgb - 0.5) / ERP180Spec.shC0)
        }
        return try cloud.positions.indices.map { index in
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            let p = cloud.positions[index]
            let s = cloud.scales[index]
            let q = cloud.rotations[index]
            let c = cloud.colorsLinear[index]
            let alpha = min(max(Double(cloud.opacities[index]), 1e-6), 1 - 1e-6)
            return ERP180LocalGaussian(x: p.x, y: p.y, z: p.z, fDC0: dc(c.x), fDC1: dc(c.y), fDC2: dc(c.z),
                opacityLogit: Float(ERP180LocalGaussian.logit(alpha)),
                scale0: Float(log(Double(s.x))), scale1: Float(log(Double(s.y))), scale2: Float(log(Double(s.z))),
                rotW: q.x, rotX: q.y, rotY: q.z, rotZ: q.w)
        }
    }
}
#endif
