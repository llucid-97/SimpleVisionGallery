#if os(visionOS)
import Combine
import CompositorServices
import CoreGraphics
import CoreImage
import Darwin
import Foundation
import ImageIO
import Metal
import Observation
@preconcurrency import Photos
import SplatCore
import SwiftUI
import UIKit

struct BakedSharpPortal: Sendable {
    let asset: PortalLayerAsset
    let backdropImage: CGImage?

    var estimatedBytes: Int {
        asset.estimatedBytes + (backdropImage.map { $0.bytesPerRow * $0.height } ?? 0)
    }
}

enum ExperimentalSharpDiagnostics {
    private static let queue = DispatchQueue(label: "gallery.sharp.diagnostics", qos: .utility)

    // Only fixed descriptions and numeric fields. System error text can contain paths.
    static func record(_ event: String) {
        queue.async {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sharp-portal-diag.log")
            let line = Data("\(Int(Date().timeIntervalSince1970)) \(event)\n".utf8)
            guard line.count <= 64 * 1024 else { return }
            do {
                if !FileManager.default.fileExists(atPath: url.path) {
                    try line.write(to: url)
                    return
                }
                let file = try FileHandle(forWritingTo: url)
                defer { try? file.close() }
                if try file.seekToEnd() + UInt64(line.count) > 64 * 1024 {
                    try file.truncate(atOffset: 0)
                }
                try file.write(contentsOf: line)
            } catch {
                // Diagnostics must never interrupt presentation.
            }
        }
    }
}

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
        var preset: ERP180RigPreset = .standard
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
    private static let cacheByteLimit = 1024 * 1024 * 1024
    private static let cacheEntryLimit = 2
    private static let portalAssetLimit = 2
    private static let portalByteLimit = 320 * 1024 * 1024

    private let converter = SharpImageConverter()
    private var cache: [CacheKey: CachedScene] = [:]
    private var usageOrder: [CacheKey] = []
    private var portalAssetCache: [CacheKey: BakedSharpPortal] = [:]
    private var portalUsageOrder: [CacheKey] = []
    private var prefetchDemand: [UUID: [GalleryMediaItem]] = [:]
    private var prefetchOwners: [UUID] = []
    private var failedPrefetches: Set<CacheKey> = []
    private var prefetchTask: Task<Void, Never>?
    private var prefetchingKey: CacheKey?
    private var prefetchingTask: Task<BakedSharpPortal, Error>?
    private var activeViewers: Set<UUID> = []
    var activeViewerCount: Int { activeViewers.count }
    private var readyViewers: Set<UUID> = []
    private var comparisonOwner: UUID?
    private var comparisonToken: UUID?
    private var unloadTask: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []
    private var request: Request?
    private var pendingRequest: Request?
    private var work: Task<Void, Never>?
    private var state: PresentationState?
    private var pendingScene: URL?
    private var controls: SplatVisionControls?
    private var session: SplatVisionSession?
    private var openingTask: Task<Bool, Never>?
    private var dismissalTask: Task<Void, Never>?
    private var inlinePortalAsset: BakedSharpPortal?
    private var inlinePortalUploading = false
    private var inlinePortalOwner: UUID?
    private var inlinePortalPhotoKey: String?
    private var inlinePortalSource: Source?
    private var inlinePortalToken: UUID?
    private var inlinePortalWork: Task<Void, Never>?
    private var inlinePortalPromotedPrefetch: Task<BakedSharpPortal, Error>?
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

    func portalAsset(owner: UUID, photoKey: String?) -> BakedSharpPortal? {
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
        for name in ["sharp_fp16", "Sharp"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
                return (.bundle, url)
            }
            let url = URL.documentsDirectory.appending(path: name + ".mlmodelc", directoryHint: .isDirectory)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return (.documents, url)
            }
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
            self?.handleMemoryWarning()
        }.store(in: &subscriptions)
        notifications.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                if !Self.prefetchEnabled { self?.disableSharp() }
            }.store(in: &subscriptions)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in self?.revalidatePhotos() }
    }

    private var sources: Set<Source> {
        var sources = Set(cache.keys.map(\.source))
        sources.formUnion(portalAssetCache.keys.map(\.source))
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

    func setViewerActive(owner: UUID, active: Bool, enabled: Bool) {
        guard enabled else { disableSharp(); return }
        if active {
            activeViewers.insert(owner)
        } else {
            unregisterViewer(owner: owner)
        }
    }

    func unregisterViewer(owner: UUID) {
        readyViewers.remove(owner)
        prefetchDemand[owner] = nil
        prefetchOwners.removeAll { $0 == owner }
        if inlinePortalOwner == owner { closeInlinePortal(owner: owner) }
        if activeViewers.remove(owner) != nil, activeViewerCount == 0 {
            work?.cancel()
            unloadAfterPrefetch()
        } else {
            reconcilePrefetch()
        }
    }

    func updatePrefetch(owner: UUID, items: [GalleryMediaItem], ready: Bool) {
        guard activeViewers.contains(owner) else { return }
        if ready { readyViewers.insert(owner) } else { readyViewers.remove(owner) }
        if prefetchDemand[owner]?.map(Source.init) != items.map(Source.init) {
            failedPrefetches.removeAll()
            prefetchOwners.removeAll { $0 == owner }
            prefetchDemand[owner] = items
            prefetchOwners.insert(owner, at: 0)
        }
        reconcilePrefetch()
    }

    private var prefetchWindow: [(key: CacheKey, item: GalleryMediaItem)] {
        guard let owner = prefetchOwners.first,
              activeViewers.contains(owner) else { return [] }
        var window: [(key: CacheKey, item: GalleryMediaItem)] = []
        for item in prefetchDemand[owner] ?? [] where item.mediaType == .image {
            let key = CacheKey(source: Source(item), mode: .portal)
            guard key.source != inlinePortalSource || inlinePortalAsset == nil,
                  !window.contains(where: { $0.key == key }) else { continue }
            window.append((key, item))
            if inlinePortalAsset != nil { break }
        }
        return window
    }

    private func disableSharp() {
        guard !activeViewers.isEmpty || !portalAssetCache.isEmpty || inlinePortalOwner != nil else { return }
        activeViewers.removeAll()
        resetPrefetch()
    }

    private func resetPrefetch() {
        work?.cancel()
        if inlinePortalOwner != nil { clearInlinePortal() }
        discardLookahead()
    }

    private func handleMemoryWarning() {
        ExperimentalSharpDiagnostics.record(
            "memory_warning activeInlinePortal=\(inlinePortalOwner != nil) cacheEntries=\(portalAssetCache.count)"
        )
        discardLookahead()
    }

    private func discardLookahead() {
        readyViewers.removeAll()
        prefetchDemand.removeAll()
        prefetchOwners.removeAll()
        failedPrefetches.removeAll()
        portalAssetCache.removeAll()
        portalUsageOrder.removeAll()
        unloadAfterPrefetch()
    }

    private func stopPrefetch() {
        // A promoted conversion now belongs to the foreground request.
        if prefetchingTask != inlinePortalPromotedPrefetch { prefetchingTask?.cancel() }
        prefetchTask?.cancel()
    }

    // A cancelled prediction or Metal export may still be running. Prevent a new
    // pass from racing its drain or a delayed unload after rapid reactivation.
    @discardableResult
    private func unloadAfterPrefetch() -> Task<Void, Never> {
        stopPrefetch()
        if let unloadTask { return unloadTask }
        let drain = prefetchTask
        let cleanup = inlinePortalCleanup
        let task = Task {
            await drain?.value
            await cleanup?.value
            await converter.unloadModel()
            unloadTask = nil
            reconcilePrefetch()
        }
        unloadTask = task
        return task
    }

    func beginComparison(owner: UUID) async -> Bool {
        guard inlinePortalOwner == owner || request?.owner == owner else { return false }
        let token = UUID()
        comparisonToken = token
        comparisonOwner = owner
        await unloadAfterPrefetch().value
        await inlinePortalWork?.value
        return !Task.isCancelled && comparisonToken == token && comparisonOwner == owner
    }

    func endComparison(owner: UUID, media: GalleryViewerMedia) {
        guard comparisonOwner == owner else { return }
        comparisonToken = nil
        Task {
            await media.waitForSharpComparison()
            guard comparisonOwner == owner, comparisonToken == nil else { return }
            comparisonOwner = nil
            reconcilePrefetch()
        }
    }

    private func reconcilePrefetch() {
        guard work == nil, state == nil, inlinePortalWork == nil, inlinePortalCleanup == nil,
              !inlinePortalDraining, !inlinePortalUploading, unloadTask == nil, comparisonOwner == nil else { return }
        let window = prefetchWindow
        failedPrefetches.formIntersection(window.map(\.key))
        // Reserve slots in playlist order. Never churn three candidates through two slots.
        let wanted = window.filter { !failedPrefetches.contains($0.key) }.prefix(Self.portalAssetLimit)
        guard Self.prefetchEnabled, activeViewerCount > 0, let model = Self.findModel().url,
              let (key, item) = wanted.first(where: { portalAssetCache[$0.key] == nil }) else {
            stopPrefetch()
            return
        }
        // Keep an already baked neighbor when the current photo is a miss.
        for hit in wanted.reversed() where portalAssetCache[hit.key] != nil { touchPortal(hit.key) }
        if let prefetchingKey, prefetchingKey != key { stopPrefetch() }
        // As in the native viewer, preserve a matching pass across load but
        // wait for the current photo before starting new speculative work.
        guard prefetchTask == nil, let owner = prefetchOwners.first,
              readyViewers.contains(owner) else { return }
        let conversion = Task(priority: .utility) {
            try await convertPortal(item: item, source: key.source, model: model)
        }
        prefetchingKey = key
        prefetchingTask = conversion
        prefetchTask = Task(priority: .utility) {
            let result = await conversion.result
            prefetchingTask = nil
            prefetchingKey = nil
            // Promotion cancels only this observer. The foreground owns the result.
            if !Task.isCancelled, Self.prefetchEnabled {
                switch result {
                case .success(let asset):
                    // A swipe can promote this pass to current during the bake.
                    let higherPriority = prefetchWindow.prefix { $0.key != key }.map(\.key)
                    if !rememberPortal(asset, for: key, protecting: higherPriority) {
                        failedPrefetches.insert(key)
                    }
                case .failure: failedPrefetches.insert(key)
                }
            }
            prefetchTask = nil
            reconcilePrefetch()
        }
    }

    private func touchPortal(_ key: CacheKey) {
        portalUsageOrder.removeAll { $0 == key }
        portalUsageOrder.append(key)
    }

    private func evictPortal(_ key: CacheKey) {
        portalUsageOrder.removeAll { $0 == key }
        portalAssetCache[key] = nil
    }

    @discardableResult
    private func rememberPortal(_ asset: BakedSharpPortal, for key: CacheKey, protecting: [CacheKey] = []) -> Bool {
        guard asset.estimatedBytes <= Self.portalByteLimit else { return false }
        for hit in protecting where portalAssetCache[hit] != nil { touchPortal(hit) }
        while let oldest = portalUsageOrder.first,
              portalAssetCache.count >= Self.portalAssetLimit ||
              portalAssetCache.values.reduce(asset.estimatedBytes, { $0 + $1.estimatedBytes }) > Self.portalByteLimit {
            guard !protecting.contains(oldest) else { return false }
            evictPortal(oldest)
        }
        portalAssetCache[key] = asset
        touchPortal(key)
        return true
    }

    private func invalidate(where matches: (Source) -> Bool) {
        for owner in prefetchOwners {
            prefetchDemand[owner]?.removeAll { matches(Source($0)) }
        }
        if let prefetchingKey, matches(prefetchingKey.source) { stopPrefetch() }
        if let inlinePortalSource, matches(inlinePortalSource), let owner = inlinePortalOwner {
            closeInlinePortal(owner: owner)
        }
        for key in portalUsageOrder.filter({ matches($0.source) }) { evictPortal(key) }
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
    func startInlinePortal(item: GalleryMediaItem, owner: UUID, media: GalleryViewerMedia) {
        guard canStart, item.mediaType == .image else { return }
        guard let model = Self.findModel().url else {
            statusOwner = owner
            error = "Sharp.mlmodelc is missing. Add it to the app bundle or Documents."
            return
        }
        let key = CacheKey(source: Source(item), mode: .portal)
        let token = UUID()
        guard activeViewers.contains(owner), Self.prefetchEnabled else { return }
        prefetchOwners.removeAll { $0 == owner }
        prefetchOwners.insert(owner, at: 0)
        let cached = portalAssetCache[key]
        let drain = prefetchTask
        let promoted = cached == nil && prefetchingKey == key && prefetchingTask?.isCancelled == false
            ? prefetchingTask : nil
        if promoted != nil {
            prefetchTask?.cancel()
        } else {
            stopPrefetch()
        }
        inlinePortalPromotedPrefetch = promoted
        inlinePortalOwner = owner
        inlinePortalPhotoKey = item.cacheKey
        inlinePortalSource = key.source
        inlinePortalToken = token
        inlinePortalMedia = media
        statusOwner = owner
        status = cached == nil ? "Preparing SHARP portal…" : nil
        error = nil
        let previousDismissal = beginDismissal()
        if let cached, previousDismissal == nil {
            // Publish in this turn, without waiting for an unrelated lookahead.
            do {
                try verifyAccess(to: key.source)
                touchPortal(key)
                publishInlinePortal(cached)
            } catch {
                evictPortal(key)
                clearInlinePortal()
                self.error = error.localizedDescription
                return
            }
        }
        let barrier = unloadTask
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
                await barrier?.value
                if cached == nil, promoted == nil { await drain?.value }
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                await media.beginSharpMemoryAdmission(for: item)
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                if let cached {
                    if previousDismissal != nil {
                        touchPortal(key)
                        publishInlinePortal(cached)
                    }
                } else {
                    let asset = try await preparePortal(item: item, source: key.source, model: model,
                                                        promoted: promoted)
                    try Task.checkCancellation()
                    try verifyAccess(to: key.source)
                    guard inlinePortalToken == token, Self.prefetchEnabled else { throw CancellationError() }
                    rememberPortal(asset, for: key)
                    publishInlinePortal(asset)
                }
                // Keep the gallery's speculative work paused until the portal is released.
            } catch is CancellationError {
                // Navigation, privacy changes, or a second tap retired this request.
            } catch {
                if inlinePortalToken == token, !Task.isCancelled {
                    evictPortal(key)
                    inlinePortalAsset = nil
                    ExperimentalSharpDiagnostics.record("portal_error preparation failed code=\((error as NSError).code)")
                    self.error = error.localizedDescription
                }
            }
            if inlinePortalToken == token, inlinePortalAsset == nil {
                let failure = error
                clearInlinePortal()
                statusOwner = owner
                error = failure
            }
        }
    }

    private func publishInlinePortal(_ portal: BakedSharpPortal) {
        inlinePortalUploading = true
        inlinePortalAsset = portal
    }

    // Cache hits and returns from Compare Apple can race an already running prediction.
    func beginPortalUpload(_ portal: BakedSharpPortal) async throws {
        guard inlinePortalAsset?.asset.colorAtlas === portal.asset.colorAtlas else { throw CancellationError() }
        inlinePortalUploading = true
        stopPrefetch()
        await prefetchTask?.value
        try Task.checkCancellation()
        guard inlinePortalAsset?.asset.colorAtlas === portal.asset.colorAtlas else { throw CancellationError() }
    }

    func portalReady(_ portal: BakedSharpPortal) {
        guard inlinePortalAsset?.asset.colorAtlas === portal.asset.colorAtlas else { return }
        inlinePortalUploading = false
        reconcilePrefetch()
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
        if let owner = inlinePortalOwner, let media {
            media.clearSharpComparison()
            endComparison(owner: owner, media: media)
        }
        let work = inlinePortalWork
        let promoted = inlinePortalPromotedPrefetch
        let previousCleanup = inlinePortalCleanup
        inlinePortalToken = nil
        work?.cancel()
        promoted?.cancel()
        inlinePortalWork = nil
        inlinePortalPromotedPrefetch = nil
        inlinePortalUploading = false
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
               preset: ERP180RigPreset = .highPPD, open: OpenImmersiveSpaceAction, dismiss: DismissImmersiveSpaceAction, media: GalleryViewerMedia) {
        guard canStart, mode == .immersive, activeViewers.contains(owner), Self.prefetchEnabled else { return }
        statusOwner = owner
        error = nil
        guard let model = Self.findModel().url else {
            error = "Sharp.mlmodelc is missing. Add it to the app bundle or Documents."
            return
        }
        let key = CacheKey(source: Source(item), mode: mode, preset: preset)
        let token = UUID()
        let directory = Self.cacheDirectory.appending(path: token.uuidString, directoryHint: .isDirectory)
        let next = Request(owner: owner, photoKey: item.cacheKey, key: key, token: token,
                           directory: directory, dismiss: dismiss, media: media)
        let drain = unloadAfterPrefetch()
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
                await drain.value
                await previousDismissal?.value
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                request = next
                pendingRequest = nil
                await media.beginSharpMemoryAdmission(for: item)
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                try await prepareScene(item: item, request: next, model: model)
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

    private func prepareScene(item: GalleryMediaItem, request: Request, model: URL) async throws {
        let key = request.key
        if let cached = cache[key], FileManager.default.fileExists(atPath: cached.ply.path),
           FileManager.default.fileExists(atPath: cached.ply.deletingPathExtension().appendingPathExtension("camera.json").path) {
            touch(key)
            pendingScene = cached.ply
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
        do {
            let input = try await Self.decode(data: GalleryVaultMediaRequest.imageData(item))
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: request.directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete])
            let url = try await Self.generateERP(image: input.image, model: model, directory: request.directory,
                                                preset: key.preset, converter: converter, progress: progress)
            try Task.checkCancellation()
            try verifyAccess(to: key.source)
            try remember(url, directory: request.directory, for: key)
            pendingScene = url
        } catch {
            await converter.unloadModel()
            throw error
        }
    }

    private func preparePortal(item: GalleryMediaItem, source: Source, model: URL,
                               promoted: Task<BakedSharpPortal, Error>?) async throws -> BakedSharpPortal {
        if let promoted {
            do {
                return try await promoted.value
            } catch {
                if promoted.isCancelled || error is CancellationError { throw CancellationError() }
                // Retry a failed speculative read or inference as foreground work.
            }
        }
        try Task.checkCancellation()
        return try await convertPortal(item: item, source: source, model: model)
    }

    private func convertPortal(item: GalleryMediaItem, source: Source, model: URL) async throws -> BakedSharpPortal {
        try Task.checkCancellation()
        try verifyAccess(to: source)
        let input = try await Self.decode(data: GalleryVaultMediaRequest.imageData(item))
        try Task.checkCancellation()
        guard Self.prefetchEnabled, activeViewerCount > 0, Self.findModel().url == model,
              comparisonOwner == nil, state == nil else { throw CancellationError() }
        let cloud = try await converter.convertToCloud(
            cgImage: input.image, focalLengthPx: input.focalLengthPx, sourceImage: "photo",
            modelURL: model, keepModelLoaded: true
        )
        try Task.checkCancellation()
        try verifyAccess(to: source)
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw GenerationError.portalUnavailable
        }
        let backdrop = await Self.makeBackdrop(from: input.image)
        try Task.checkCancellation()
        let asset = try await SplatSceneRenderer.makePortalLayers(cloud: cloud, device: device, commandQueue: queue)
        let portal = BakedSharpPortal(asset: asset, backdropImage: backdrop)
        ExperimentalSharpDiagnostics.record(
            "portal_baked w=\(asset.colorAtlas.width) h=\(asset.colorAtlas.height) stride=\(asset.atlasPageStride) " +
            "mips=\(asset.colorAtlas.mipmapLevelCount) tiles=\(asset.tiles.count) estimatedMiB=\(portal.estimatedBytes / 1_048_576)"
        )
        return portal
    }

    nonisolated private static let backdropContext = CIContext(options: [.cacheIntermediates: false])

    @concurrent
    nonisolated private static func makeBackdrop(from image: CGImage) async -> CGImage? {
        autoreleasepool {
            guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let scale = min(1, 224 / CGFloat(max(image.width, image.height)))
            let width = max(1, (CGFloat(image.width) * scale).rounded())
            let height = max(1, (CGFloat(image.height) * scale).rounded())
            let extent = CGRect(x: 0, y: 0, width: width, height: height)
            let small = CIImage(cgImage: image).transformed(by: CGAffineTransform(
                scaleX: width / CGFloat(image.width), y: height / CGFloat(image.height)
            )).cropped(to: extent)
            let blurred = small.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 28])
                .cropped(to: extent)
            return backdropContext.createCGImage(blurred, from: extent, format: .RGBA8, colorSpace: sRGB)
        }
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
        // The load task can run before SwiftUI delivers the settings change.
        if !Self.prefetchEnabled { disableSharp() }
        let activeWork = (statusOwner == owner || request?.owner == owner || pendingRequest?.owner == owner) ? work : nil
        closeInlinePortal(owner: owner)
        let pendingInlineCleanup = inlinePortalCleanup
        cancel(owner: owner)
        await activeWork?.value
        await pendingInlineCleanup?.value
        await unloadTask?.value
        if request?.owner == owner { await beginDismissal()?.value }
    }

    private func beginDismissal() -> Task<Void, Never>? {
        if let dismissalTask { return dismissalTask }
        guard let request, state?.token == request.token else { return nil }
        state = .closing(request.token)
        pendingScene = nil
        request.media.clearSharpComparison()
        endComparison(owner: request.owner, media: request.media)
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
        session = SplatVisionRenderer.start(layer, sceneURL: scene, viewingModeOverride: .immersive,
            controls: controls, maxSplats: nil, onError: onError, onStopped: onStopped)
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
    nonisolated private static func generateERP(image: CGImage, model: URL, directory: URL, preset: ERP180RigPreset,
                                              converter: SharpImageConverter,
                                              progress: @escaping @Sendable (String) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let ply = directory.appendingPathComponent("scene.ply")
        var crop = 0
        let result = try await ERP180Pipeline.generate(
            erp: image, inputURL: directory.appendingPathComponent("photo"), plyURL: ply,
            model: ERP180ModelMetadata(focalInputRoute: "SplatCore convertToCloud"),
            preset: preset, maxSplats: nil, inferenceDidFinish: {
                await converter.unloadModel()
                progress("Merging 180° scene…")
            }
        ) { image, focalLength in
            crop += 1
            progress("Generating crop \(crop) of \(preset.viewCount)…")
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
