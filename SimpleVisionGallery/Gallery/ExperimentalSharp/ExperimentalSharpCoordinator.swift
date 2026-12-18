#if os(visionOS)
import Combine
import CompositorServices
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Metal
import Observation
@preconcurrency import Photos
import SplatCore
import SwiftUI
import UIKit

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

    private enum Scene {
        case cloud(SharpGaussianCloud)
        case erp(URL)
    }

    private enum PresentationState {
        case opening(UUID)
        case open(UUID)
        case closing(UUID)

        var token: UUID {
            switch self {
            case .opening(let token), .open(let token), .closing(let token): token
            }
        }
    }

    private struct Source: Hashable {
        let id: String
        let revision: Date?
        let vaultID: UUID?
        let inVaultBin: Bool

        init(_ item: GalleryMediaItem) {
            id = item.localIdentifier
            revision = item.modificationDate
            vaultID = item.vaultRecord?.id
            inVaultBin = item.vaultRecord.map(GalleryVaultRecycleBin.contains) ?? false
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
        let photoKey: String
        let key: CacheKey
        let token: UUID
        let directory: URL
        let dismiss: DismissImmersiveSpaceAction
        let media: GalleryViewerMedia
    }

    private static let cacheDirectory = FileManager.default.temporaryDirectory
        .appending(path: "gallery-experimental-sharp", directoryHint: .isDirectory)
    private static let cacheByteLimit = 384 * 1024 * 1024
    private static let cacheEntryLimit = 4
    private static let portalCloudCacheLimit = 2

    private let converter = SharpImageConverter()
    private var cache: [CacheKey: CachedScene] = [:]
    private var usageOrder: [CacheKey] = []
    private var cloudCache: [CacheKey: SharpGaussianCloud] = [:]
    private var cloudUsageOrder: [CacheKey] = []
    private var prefetchDemand: [UUID: [GalleryMediaItem]] = [:]
    private var prefetchOwners: [UUID] = []
    private var failedPrefetches: Set<CacheKey> = []
    private var prefetchTask: Task<Void, Never>?
    private var prefetchingKey: CacheKey?
    private var prefetchingTask: Task<SharpGaussianCloud, Error>?
    private var cloudCacheGeneration = 0
    private var subscriptions: Set<AnyCancellable> = []
    private var request: Request?
    private var pendingRequest: Request?
    private var work: Task<Void, Never>?
    private var state: PresentationState?
    private var pendingScene: Scene?
    private var controls: SplatVisionControls?
    private var session: SplatVisionSession?
    private var openingTask: Task<Bool, Never>?
    private var dismissalTask: Task<Void, Never>?
    private var inlinePortalAsset: PortalLayerAsset?
    private var inlinePortalOwner: UUID?
    private var inlinePortalPhotoKey: String?
    private var inlinePortalSource: Source?
    private var inlinePortalToken: UUID?
    private var inlinePortalWork: Task<Void, Never>?
    private var inlinePortalPromotedPrefetch: Task<SharpGaussianCloud, Error>?
    private var inlinePortalDraining = false
    private var inlinePortalCleanup: Task<Void, Never>?
    private var inlinePortalCleanupToken: UUID?
    private weak var inlinePortalMedia: GalleryViewerMedia?
    private(set) var status: String?
    private(set) var error: String?
    private(set) var statusOwner: UUID?

    var canStart: Bool {
        work == nil && inlinePortalWork == nil && inlinePortalCleanup == nil &&
            !inlinePortalDraining && inlinePortalAsset == nil
    }

    func portalAsset(owner: UUID, photoKey: String?) -> PortalLayerAsset? {
        guard inlinePortalOwner == owner, inlinePortalPhotoKey == photoKey else { return nil }
        return inlinePortalAsset
    }

    func isBuildingInlinePortal(owner: UUID) -> Bool {
        inlinePortalOwner == owner && inlinePortalWork != nil
    }

    var rendererToken: UUID? {
        switch state {
        case .opening(let token), .open(let token): token
        case .closing, nil: nil
        }
    }

    var presentationToken: UUID? {
        guard case .open(let token) = state else { return nil }
        return token
    }

    func controls(owner: UUID, photoKey: String?) -> SplatVisionControls? {
        guard presentationToken != nil, let request, request.owner == owner,
              request.photoKey == photoKey else { return nil }
        return controls
    }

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
        notifications.publisher(for: UIApplication.didReceiveMemoryWarningNotification).sink { [weak self] _ in
            self?.resetPrefetch()
        }.store(in: &subscriptions)
        notifications.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                if !Self.prefetchEnabled { self?.resetPrefetch() }
            }.store(in: &subscriptions)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in self?.revalidatePhotos() }
    }

    private var sources: Set<Source> {
        var sources = Set(cache.keys.map(\.source))
        sources.formUnion(cloudCache.keys.map(\.source))
        sources.formUnion(prefetchDemand.values.flatMap { $0.map(Source.init) })
        if let prefetchingKey { sources.insert(prefetchingKey.source) }
        if let inlinePortalSource { sources.insert(inlinePortalSource) }
        if let request { sources.insert(request.key.source) }
        if let pendingRequest { sources.insert(pendingRequest.key.source) }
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

    private static var prefetchEnabled: Bool {
        UserDefaults.standard.bool(forKey: GalleryViewerPreferences.experimentalSharpViewerKey)
    }

    func updatePrefetch(owner: UUID, items: [GalleryMediaItem], enabled: Bool, sceneActive: Bool) {
        guard enabled else {
            resetPrefetch()
            return
        }
        let items = sceneActive ? Array(items.lazy.filter { $0.mediaType == .image }.prefix(Self.portalCloudCacheLimit)) : []
        if prefetchDemand[owner]?.map(Source.init) != items.map(Source.init) {
            prefetchOwners.removeAll { $0 == owner }
            prefetchDemand[owner] = items.isEmpty ? nil : items
            if !items.isEmpty { prefetchOwners.insert(owner, at: 0) }
        }
        reconcilePrefetch()
    }

    private var prefetchWindow: [(key: CacheKey, item: GalleryMediaItem)] {
        var window: [(key: CacheKey, item: GalleryMediaItem)] = []
        for owner in prefetchOwners {
            for item in prefetchDemand[owner] ?? [] {
                let key = CacheKey(source: Source(item), mode: .portal)
                guard !window.contains(where: { $0.key == key }) else { continue }
                window.append((key, item))
                if window.count == Self.portalCloudCacheLimit { return window }
            }
        }
        return window
    }

    private func resetPrefetch() {
        prefetchDemand.removeAll()
        prefetchOwners.removeAll()
        failedPrefetches.removeAll()
        cloudCache.removeAll()
        cloudUsageOrder.removeAll()
        cloudCacheGeneration += 1
        stopPrefetch()
        clearInlinePortal()
    }

    private func stopPrefetch() {
        prefetchingTask?.cancel()
        prefetchTask?.cancel()
    }

    private func reconcilePrefetch() {
        // During foreground work the worker may be draining a promoted pass.
        guard work == nil, state == nil, inlinePortalWork == nil, inlinePortalCleanup == nil,
              !inlinePortalDraining, inlinePortalAsset == nil else { return }
        let window = prefetchWindow
        let keys = Set(window.map(\.key))
        failedPrefetches.formIntersection(keys)
        guard Self.prefetchEnabled, !window.isEmpty, let model = Self.findModel().url else {
            stopPrefetch()
            return
        }
        if let prefetchingKey, !keys.contains(prefetchingKey) { stopPrefetch() }
        guard prefetchTask == nil else { return }
        let batch = window.filter { cloudCache[$0.key] == nil && !failedPrefetches.contains($0.key) }
        guard !batch.isEmpty else { return }
        for key in window.map(\.key) where cloudCache[key] != nil { touchCloud(key) }
        prefetchTask = Task(priority: .utility) {
            for (key, item) in batch {
                guard !Task.isCancelled, Self.prefetchEnabled, work == nil, state == nil,
                      Self.findModel().url == model else { break }
                guard prefetchWindow.contains(where: { $0.key == key }) else { continue }
                makeRoomForCloud()
                let conversion = Task {
                    try await convertPortal(item: item, source: key.source, model: model, keepModelLoaded: true)
                }
                prefetchingKey = key
                prefetchingTask = conversion
                let result = await conversion.result
                prefetchingTask = nil
                prefetchingKey = nil
                // Promotion cancels the batch but leaves its current conversion running.
                guard !Task.isCancelled, Self.prefetchEnabled else { break }
                switch result {
                case .success(let cloud): rememberCloud(cloud, for: key)
                case .failure: failedPrefetches.insert(key)
                }
            }
            await converter.unloadModel()
            prefetchTask = nil
            reconcilePrefetch()
        }
    }

    private func touchCloud(_ key: CacheKey) {
        cloudUsageOrder.removeAll { $0 == key }
        cloudUsageOrder.append(key)
    }

    private func evictCloud(_ key: CacheKey) {
        cloudUsageOrder.removeAll { $0 == key }
        cloudCache[key] = nil
    }

    private func makeRoomForCloud() {
        if cloudCache.count >= Self.portalCloudCacheLimit, let oldest = cloudUsageOrder.first {
            evictCloud(oldest)
        }
    }

    private func rememberCloud(_ cloud: SharpGaussianCloud, for key: CacheKey) {
        cloudCache[key] = cloud
        touchCloud(key)
    }

    private func invalidate(where matches: (Source) -> Bool) {
        for owner in prefetchOwners {
            prefetchDemand[owner]?.removeAll { matches(Source($0)) }
        }
        if let prefetchingKey, matches(prefetchingKey.source) { stopPrefetch() }
        if let inlinePortalSource, matches(inlinePortalSource), let owner = inlinePortalOwner {
            closeInlinePortal(owner: owner)
        }
        for key in cloudUsageOrder.filter({ matches($0.source) }) { evictCloud(key) }
        failedPrefetches = failedPrefetches.filter { !matches($0.source) }
        if let pendingRequest, matches(pendingRequest.key.source) {
            cancel(owner: pendingRequest.owner)
        }
        if let request, matches(request.key.source) {
            cancel(owner: request.owner)
            revokeWorkspace(request.directory)
        }
        for key in usageOrder.filter({ matches($0.source) }) { evict(key) }
        reconcilePrefetch()
    }

    /// Builds and retains the baked portal snapshot for the owning viewer pane.
    /// The predictor is unloaded before the GPU export starts.
    func startInlinePortal(item: GalleryMediaItem, owner: UUID, media: GalleryViewerMedia) {
        guard canStart, item.mediaType == .image else { return }
        guard let model = Self.findModel().url else {
            statusOwner = owner
            error = "Sharp.mlmodelc is missing. Add it to the app bundle or Documents."
            return
        }
        let key = CacheKey(source: Source(item), mode: .portal)
        let token = UUID()
        let generation = cloudCacheGeneration
        let drain = prefetchTask
        let promoted = cloudCache[key] == nil && prefetchingKey == key && prefetchingTask?.isCancelled == false
            ? prefetchingTask : nil
        if promoted == nil { stopPrefetch() } else { prefetchTask?.cancel() }
        inlinePortalPromotedPrefetch = promoted
        inlinePortalOwner = owner
        inlinePortalPhotoKey = item.cacheKey
        inlinePortalSource = key.source
        inlinePortalToken = token
        inlinePortalMedia = media
        statusOwner = owner
        status = "Preparing SHARP portal…"
        error = nil
        let previousDismissal = beginDismissal()
        inlinePortalWork = Task {
            defer {
                if inlinePortalToken == token {
                    inlinePortalWork = nil
                    inlinePortalPromotedPrefetch = nil
                    status = nil
                    if error == nil { statusOwner = nil }
                    reconcilePrefetch()
                }
            }
            do {
                await previousDismissal?.value
                await drain?.value
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                await media.beginSharpMemoryAdmission(for: item)
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                let cloud: SharpGaussianCloud
                if let cached = cloudCache[key] {
                    touchCloud(key)
                    cloud = cached
                } else {
                    cloud = try await portalCloud(item: item, source: key.source, model: model,
                        promoted: promoted, progress: { _ in })
                }
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                // Full-quality cloud conversion has completed. Drop Core ML before baking layers.
                await converter.unloadModel()
                let device = MTLCreateSystemDefaultDevice()
                guard let device, let queue = device.makeCommandQueue() else {
                    throw GenerationError.portalUnavailable
                }
                let asset = try await SplatSceneRenderer.makePortalLayers(cloud: cloud, device: device,
                    commandQueue: queue)
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                guard inlinePortalToken == token else { throw CancellationError() }
                if Self.prefetchEnabled, generation == cloudCacheGeneration { rememberCloud(cloud, for: key) }
                inlinePortalAsset = asset
                // Keep the gallery's speculative work paused until the portal is released.
            } catch is CancellationError {
                // Navigation, privacy changes, or a second tap retired this request.
            } catch {
                if inlinePortalToken == token, !Task.isCancelled { self.error = error.localizedDescription }
            }
            if inlinePortalToken != token || inlinePortalAsset == nil {
                media.endSharpMemoryAdmission()
            }
        }
    }

    func closeInlinePortal(owner: UUID) {
        guard inlinePortalOwner == owner else { return }
        clearInlinePortal()
    }

    func inlinePortalFailed(owner: UUID, photoKey: String, message: String) {
        guard portalAsset(owner: owner, photoKey: photoKey) != nil else { return }
        closeInlinePortal(owner: owner)
        statusOwner = owner
        error = message
    }

    func closeInlinePortalAndWait(owner: UUID) async {
        closeInlinePortal(owner: owner)
        await inlinePortalCleanup?.value
    }

    private func clearInlinePortal() {
        let media = inlinePortalMedia
        let work = inlinePortalWork
        let promoted = inlinePortalPromotedPrefetch
        let previousCleanup = inlinePortalCleanup
        inlinePortalToken = nil
        work?.cancel()
        promoted?.cancel()
        inlinePortalWork = nil
        inlinePortalPromotedPrefetch = nil
        inlinePortalAsset = nil
        inlinePortalOwner = nil
        inlinePortalPhotoKey = nil
        inlinePortalSource = nil
        inlinePortalMedia = nil
        error = nil
        if statusOwner != nil, status == "Preparing SHARP portal…" {
            status = nil
            statusOwner = nil
        }
        inlinePortalDraining = true
        let cleanupToken = UUID()
        inlinePortalCleanupToken = cleanupToken
        let cleanup = Task { @MainActor in
            await previousCleanup?.value
            await work?.value
            _ = try? await promoted?.value
            media?.clearSharpComparison()
            await media?.waitForSharpComparison()
            media?.endSharpMemoryAdmission()
            if inlinePortalCleanupToken == cleanupToken {
                inlinePortalDraining = false
                inlinePortalCleanup = nil
                inlinePortalCleanupToken = nil
                reconcilePrefetch()
            }
        }
        inlinePortalCleanup = cleanup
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
               open: OpenImmersiveSpaceAction, dismiss: DismissImmersiveSpaceAction, media: GalleryViewerMedia) {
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
        let next = Request(owner: owner, photoKey: item.cacheKey, key: key, token: token,
                           directory: directory, dismiss: dismiss, media: media)
        let generation = cloudCacheGeneration
        let drain = prefetchTask
        let promoted = mode == .portal && cloudCache[key] == nil &&
            prefetchingKey == key && prefetchingTask?.isCancelled == false ? prefetchingTask : nil
        // Stop the batch immediately. Only a matching pass may run to completion.
        if promoted == nil { stopPrefetch() } else { prefetchTask?.cancel() }
        let previousDismissal = beginDismissal()
        pendingRequest = next
        status = "Preparing SHARP scene…"
        work = Task {
            defer {
                work = nil
                pendingRequest = nil
                status = nil
                if state?.token != token { finishRequest(next) }
                if cache[key]?.directory != directory { try? FileManager.default.removeItem(at: directory) }
            }
            do {
                await drain?.value
                await previousDismissal?.value
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                request = next
                pendingRequest = nil
                await media.beginSharpMemoryAdmission(for: item)
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                try await prepareScene(item: item, request: next, model: model,
                                       promoted: promoted, cacheGeneration: generation)
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                await openPresentation(token: token, open: open)
            } catch is CancellationError {
                // Navigation and privacy changes cancel the current request.
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func prepareScene(item: GalleryMediaItem, request: Request, model: URL,
                              promoted: Task<SharpGaussianCloud, Error>?, cacheGeneration: Int) async throws {
        do {
            try await generateScene(item: item, request: request, model: model,
                                    promoted: promoted, cacheGeneration: cacheGeneration)
        } catch {
            await converter.unloadModel()
            throw error
        }
        await converter.unloadModel()
    }

    private func generateScene(item: GalleryMediaItem, request: Request, model: URL,
                               promoted: Task<SharpGaussianCloud, Error>?, cacheGeneration: Int) async throws {
        let key = request.key
        if let cloud = cloudCache[key] {
            touchCloud(key)
            pendingScene = .cloud(cloud)
            return
        }
        if let cached = cache[key], FileManager.default.fileExists(atPath: cached.ply.path),
           FileManager.default.fileExists(atPath: cached.ply.deletingPathExtension().appendingPathExtension("camera.json").path) {
            touch(key)
            pendingScene = .erp(cached.ply)
            return
        }
        evict(key)
        let progress: @Sendable (String) -> Void = { message in
            Task { @MainActor in
                let coordinator = Self.shared
                guard coordinator.request?.token == request.token, coordinator.status != nil,
                      coordinator.state == nil else { return }
                coordinator.status = message
            }
        }
        status = "Reading photo…"
        switch key.mode {
        case .portal:
            let cloud = try await portalCloud(item: item, source: key.source, model: model,
                                              promoted: promoted, progress: progress)
            try Task.checkCancellation()
            try verifyAccess(to: key.source)
            if Self.prefetchEnabled, cacheGeneration == cloudCacheGeneration { rememberCloud(cloud, for: key) }
            pendingScene = .cloud(cloud)
        case .immersive:
            let input = try await Self.decode(data: GalleryVaultMediaRequest.imageData(item))
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: request.directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete])
            let url = try await Self.generateERP(image: input.image, model: model, directory: request.directory,
                                                converter: converter, progress: progress)
            try Task.checkCancellation()
            try verifyAccess(to: key.source)
            try remember(url, directory: request.directory, for: key)
            pendingScene = .erp(url)
        }
    }

    private func portalCloud(item: GalleryMediaItem, source: Source, model: URL,
                             promoted: Task<SharpGaussianCloud, Error>?,
                             progress: @escaping @Sendable (String) -> Void) async throws -> SharpGaussianCloud {
        if let promoted {
            do {
                return try await promoted.value
            } catch {
                if promoted.isCancelled || error is CancellationError { throw CancellationError() }
                // Retry a failed speculative read or inference as foreground work.
            }
        }
        try Task.checkCancellation()
        makeRoomForCloud()
        return try await convertPortal(item: item, source: source, model: model,
                                       keepModelLoaded: false, progress: progress)
    }

    private func convertPortal(item: GalleryMediaItem, source: Source, model: URL, keepModelLoaded: Bool,
                               progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> SharpGaussianCloud {
        try Task.checkCancellation()
        try verifyAccess(to: source)
        let input = try await Self.decode(data: GalleryVaultMediaRequest.imageData(item))
        try Task.checkCancellation()
        if keepModelLoaded, !Self.prefetchEnabled || Self.findModel().url != model { throw CancellationError() }
        let cloud = try await converter.convertToCloud(
            cgImage: input.image, focalLengthPx: input.focalLengthPx, sourceImage: "photo",
            modelURL: model, keepModelLoaded: keepModelLoaded, progress: progress
        )
        try Task.checkCancellation()
        try verifyAccess(to: source)
        return cloud
    }

    private func openPresentation(token: UUID, open: OpenImmersiveSpaceAction) async {
        status = "Opening 3D scene…"
        controls = SplatVisionControls()
        state = .opening(token)
        let opening = Task {
            switch await open(id: ExperimentalSharpSpace.id) {
            case .opened:
                return true
            case .userCancelled:
                return false
            case .error:
                if !Task.isCancelled, rendererToken == token { error = "Couldn’t open the SHARP scene." }
                return false
            @unknown default:
                if rendererToken == token { error = "Couldn’t open the SHARP scene." }
                return false
            }
        }
        openingTask = opening
        let opened = await opening.value
        if case .opening(token) = state {
            if opened && !Task.isCancelled {
                state = .open(token)
                openingTask = nil
            } else {
                await beginDismissal()?.value
            }
        }
    }

    func close() {
        _ = beginDismissal()
    }

    func cancel(owner: UUID) {
        if statusOwner == owner {
            statusOwner = nil
            status = nil
            error = nil
            work?.cancel()
            if work != nil { stopPrefetch() }
        }
        if request?.owner == owner { close() }
    }

    func cancelAndWait(owner: UUID) async {
        let activeWork = (statusOwner == owner || request?.owner == owner) ? work : nil
        closeInlinePortal(owner: owner)
        let pendingInlineCleanup = inlinePortalCleanup
        cancel(owner: owner)
        await activeWork?.value
        await pendingInlineCleanup?.value
        if request?.owner == owner { await beginDismissal()?.value }
    }

    private func beginDismissal() -> Task<Void, Never>? {
        if let dismissalTask { return dismissalTask }
        guard let request, state?.token == request.token else { return nil }
        state = .closing(request.token)
        pendingScene = nil
        request.media.clearSharpComparison()
        let opening = openingTask
        let rendering = session
        rendering?.stop()
        let dismissal = Task {
            // During opening, only this task handles the eventual result and dismissal.
            let opened = await opening?.value ?? true
            if opened { await request.dismiss() }
            await rendering?.stopped()
            await request.media.waitForSharpComparison()
            session = nil
            openingTask = nil
            state = nil
            controls = nil
            finishRequest(request)
            dismissalTask = nil
        }
        dismissalTask = dismissal
        return dismissal
    }

    private func finishRequest(_ finished: Request) {
        defer { reconcilePrefetch() }
        guard request?.token == finished.token else { return }
        pendingScene = nil
        finished.media.endSharpMemoryAdmission()
        request = nil
    }

    func startRenderer(_ layer: LayerRenderer, token: UUID) {
        guard rendererToken == token, let scene = pendingScene, let controls else { return }
        // Transfer ownership. SplatCore keeps the cloud through upload and releases it afterward.
        pendingScene = nil
        let onError: @Sendable (String) -> Void = { message in
            Task { @MainActor in Self.shared.rendererFailed(token: token, message: message) }
        }
        let onStopped: @Sendable () -> Void = {
            Task { @MainActor in
                let coordinator = Self.shared
                if coordinator.rendererToken == token { coordinator.close() }
            }
        }
        switch scene {
        case .cloud(let cloud):
            session = SplatVisionRenderer.start(layer, cloud: cloud, viewingModeOverride: .portal,
                controls: controls, maxSplats: nil, onError: onError, onStopped: onStopped)
        case .erp(let url):
            session = SplatVisionRenderer.start(layer, sceneURL: url, viewingModeOverride: .immersive,
                controls: controls, maxSplats: nil, onError: onError, onStopped: onStopped)
        }
    }

    private func rendererFailed(token: UUID, message: String) {
        guard rendererToken == token else { return }
        if statusOwner == request?.owner { error = message }
        close()
    }

    private func verifyAccess(to source: Source) throws {
        if let id = source.vaultID {
            guard GalleryVaultStorage.shared.isUnlocked,
                  let record = GalleryVaultService.shared.records.first(where: { $0.id == id }),
                  Source(.vault(record)) == source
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
        case invalidImage, sceneTooLarge, sourceUnavailable, portalUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidImage: return "Couldn’t decode this photo for SHARP."
            case .sourceUnavailable: return "This photo is no longer available."
            case .portalUnavailable: return "A Metal device is unavailable for the SHARP portal."
            case .sceneTooLarge: return "This SHARP scene is too large to keep on this device."
            }
        }
    }

    @concurrent
    nonisolated private static func decode(data: Data) async throws -> (image: CGImage, focalLengthPx: Float) {
        try autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                throw GenerationError.invalidImage
            }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let pixelWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let pixelHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let fullEdge = max(pixelWidth, pixelHeight)

            let image: CGImage
            if fullEdge > 0, let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: fullEdge
            ] as CFDictionary) {
                image = oriented
            } else if let direct = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary) {
                image = direct
            } else {
                throw GenerationError.invalidImage
            }

            let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let focal35 = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue
            let focal = (exif?[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue
            let cameraFocal = focal.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 30
            // Match SharpImageInput's 35 mm equivalent rule, in the decoded image's pixels.
            let equivalent = focal35.flatMap { $0.isFinite && $0 >= 1 ? $0 : nil }
                ?? (cameraFocal < 10 ? cameraFocal * 8.4 : cameraFocal)
            let focalPixels = equivalent * hypot(Double(image.width), Double(image.height)) / hypot(36, 24)
            return (image, Float(focalPixels))
        }
    }

    @concurrent
    nonisolated private static func generateERP(image: CGImage, model: URL, directory: URL,
                                              converter: SharpImageConverter,
                                              progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let ply = directory.appendingPathComponent("scene.ply")
        var crop = 0
        let result = try await ERP180Pipeline.generate(
            erp: image, inputURL: directory.appendingPathComponent("photo"), plyURL: ply,
            model: ERP180ModelMetadata(focalInputRoute: "SplatCore convertToCloud"),
            maxSplats: nil, inferenceDidFinish: {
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
        try FileManager.default.removeItem(at: result.manifestURL)
        return result.plyURL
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
