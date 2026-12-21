#if os(visionOS)
import Combine
import CoreGraphics
import CoreImage
import CoreML
import Darwin
import Foundation
import ImageIO
import Metal
import Observation
import os
@preconcurrency import Photos
import SplatCore
import SwiftUI
import Synchronization
import UIKit
import UniformTypeIdentifiers

private extension ERP180RigPreset {
    nonisolated var inferenceCount: Int {
        viewCount + (self == .highPPD ? ERP180Rig.defaultSevenView.count : 0)
    }
}

struct BakedSharpPortal: Sendable {
    let conversionID: Int
    let asset: PortalLayerAsset
    let backdropImage: CGImage?

    var estimatedBytes: Int {
        // The package counts the actual Metal allocation for the atlas format.
        asset.estimatedBytes + (backdropImage.map { $0.bytesPerRow * $0.height } ?? 0)
    }
}

enum ExperimentalSharpDiagnostics {
    enum Event: Int, Sendable {
        case conversion = 1, presentation, cache_reject_limit, memoryWarning, erp_crop, erp_start, erp_cancel, erp_error, erp_finish, hemisphere_bake
    }

    enum Outcome: Int, Sendable {
        case none = 0, cacheHit, prefetchPromoted, coldMiss
    }

    enum Result: Int, Sendable {
        case success = 0, cancelled, failed
    }

    nonisolated struct Stages: Sendable {
        var sourceReadMs = 0.0
        var imgDecodeMs = 0.0
        var convertMs = 0.0
        var bakeMs = 0.0
        var uploadMs = 0.0
    }

    private nonisolated static let queue = DispatchQueue(label: "gallery.sharp.diagnostics", qos: .utility)
    private nonisolated static let fileLimit = 64 * 1024
    // Only accessed on the logging queue. Reset the previous process's log on first write.
    nonisolated(unsafe) private static var didWrite = false

    nonisolated static func elapsed(
        since start: ContinuousClock.Instant, until end: ContinuousClock.Instant = .now
    ) -> Double {
        let parts = (end - start).components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }

    // CSV v1:
    // version,event,request,conversion,outcome,result,sourceReadMs,imgDecodeMs,
    // convertMs,bakeMs,uploadMs,totalMs,estimatedMiB,cacheEntries,cacheRejected
    // Request and conversion IDs are process-local counters. A presentation's
    // conversion ID joins it to the original timings, including on a cache hit.
    nonisolated static func record(
        _ event: Event, request: Int = 0, conversion: Int = 0,
        outcome: Outcome = .none, result: Result = .success, stages: Stages = .init(),
        totalMs: Double = 0, estimatedBytes: Int = 0, cacheEntries: Int, cacheRejected: Bool = false
    ) {
        let line = Data((
            "1,\(event.rawValue),\(request),\(conversion),\(outcome.rawValue),\(result.rawValue)," +
            "\(stages.sourceReadMs),\(stages.imgDecodeMs),\(stages.convertMs),\(stages.bakeMs)," +
            "\(stages.uploadMs),\(totalMs),\(Double(estimatedBytes) / 1_048_576)," +
            "\(cacheEntries),\(cacheRejected ? 1 : 0)\n"
        ).utf8)
        queue.async { append(line) }
    }

    // CSV v2, event 5: version,event,cropIndex,cropCount,physFootprintMiB,availMemMiB,cropMs.
    // Crop indexes are zero-based. A failed footprint query is recorded as -1.
    nonisolated static func recordERPCrop(cropIndex: Int, cropCount: Int, cropMs: Double) {
        let (footprintMiB, availableMiB) = memoryMiB()
        let line = Data("2,\(Event.erp_crop.rawValue),\(cropIndex),\(cropCount),\(footprintMiB),\(availableMiB),\(cropMs)\n".utf8)
        // Complete the write before the next prediction can hit memory pressure.
        queue.sync { append(line) }
    }

    // ERP work is serialized. Each start has one terminal row, including cache hits.
    nonisolated static func recordERP(_ event: Event, _ fields: [Int]) {
        var values = [2, event.rawValue] + fields
        if event == .erp_error {
            let (footprint, available) = memoryMiB()
            values += [Int(footprint), Int(available)]
        }
        let line = Data((values.map(String.init).joined(separator: ",") + "\n").utf8)
        queue.sync { append(line) }
    }

    // CSV v2, event 10: version,event,estimatedMiB,totalTileCount,bakeMs,physFootprintMiB,availMemMiB.
    nonisolated static func recordHemisphereBake(estimatedBytes: Int, totalTileCount: Int, bakeMs: Double) {
        let (footprintMiB, availableMiB) = memoryMiB()
        let line = Data("2,\(Event.hemisphere_bake.rawValue),\(Double(estimatedBytes) / 1_048_576),\(totalTileCount),\(bakeMs),\(footprintMiB),\(availableMiB)\n".utf8)
        queue.sync { append(line) }
    }

    nonisolated static func errorCodes(_ error: Error) -> [Int] {
        if let export = error as? SharpGaussianExport.ExportError {
            switch export {
            case .nonFiniteValue(let field, _): return [1, field == "opacities" ? 1 : 2]
            case .invalidCovariance: return [1, 3]
            case .invalidShape: return [1, 4]
            case .invalidCamera: return [1, 5]
            case .unsupportedDataType: return [1, 6]
            @unknown default: return [1, 0]
            }
        }
        let ns = error as NSError
        switch error {
        case is SharpImageConverter.ConversionError: return [2, ns.code]
        case is ERP180ResamplingError: return [3, ns.code]
        case is ERP180MergeError: return [4, ns.code]
        case is ERP180PipelineError: return [5, ns.code]
        default:
            switch ns.domain {
            case MLModelError.errorDomain: return [6, ns.code]
            case NSCocoaErrorDomain: return [7, ns.code]
            case NSPOSIXErrorDomain: return [8, ns.code]
            default: return [0, ns.code]
            }
        }
    }

    nonisolated private static func memoryMiB() -> (Double, Double) {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprintMiB = result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
        let availableMiB = Double(os_proc_available_memory()) / 1_048_576
        return (footprintMiB, availableMiB)
    }

    nonisolated private static func append(_ line: Data) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sharp-portal-diag.log")
        guard line.count <= fileLimit else { return }
        do {
            if !didWrite || !FileManager.default.fileExists(atPath: url.path) {
                try line.write(to: url, options: .atomic)
                didWrite = true
                return
            }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            if try file.seekToEnd() + UInt64(line.count) > UInt64(fileLimit) {
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
            }
            try file.write(contentsOf: line)
        } catch {
            // Diagnostics must never interrupt presentation.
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
        var isPhotos: Bool { !id.hasPrefix("filesystem:") }

        init(_ item: GalleryMediaItem) {
            id = item.localIdentifier
            revision = item.modificationDate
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
        let retained: Int
    }

    enum CancelReason: Int {
        case unexpected = 0, navigation, inlineSwitch, disappeared, background, disabled
        case photosRevoked = 7, hidden, photosChanged = 10
    }

    private var cancelReason: CancelReason?
    private let cropIndex = Mutex(-1)

    private func cancelWork(_ reason: CancelReason) {
        guard let work, !work.isCancelled else { return }
        cancelReason = reason
        work.cancel()
    }

    func backgroundViewer(owner: UUID) {
        if (pendingRequest ?? request)?.owner == owner, state == nil {
            cancelWork(.background)
        }
    }

    private struct Request {
        let owner: UUID
        let photoKey: String
        let key: CacheKey
        let token: UUID
        let directory: URL
        let dismiss: DismissImmersiveSpaceAction
        let media: GalleryViewerMedia
        let isArchive: Bool
    }

    private var isArchiveRequest: Bool {
        (pendingRequest ?? request)?.isArchive == true
    }

    private static let cacheDirectory = FileManager.default.temporaryDirectory
        .appending(path: "gallery-experimental-sharp", directoryHint: .isDirectory)
    private static let cacheByteLimit = 1024 * 1024 * 1024
    private static let cacheEntryLimit = 2
    private static let portalAssetLimit = 2
    private static let portalByteLimit = 768 * 1024 * 1024

    private let converter = SharpImageConverter()
    private var portalBaker: SplatPortalBaker?
    private var cache: [CacheKey: CachedScene] = [:]
    private var usageOrder: [CacheKey] = []
    private var portalAssetCache: [CacheKey: BakedSharpPortal] = [:]
    private var portalUsageOrder: [CacheKey] = []
    private var prefetchDemand: [UUID: [GalleryMediaItem]] = [:]
    private var prefetchOwners: [UUID] = []
    private var failedPrefetches: Set<CacheKey> = []
    private var prefetchTask: Task<Void, Never>?
    private var prefetchingKey: CacheKey?
    private var prefetchingID: Int?
    private var prefetchingTask: Task<BakedSharpPortal, Error>?
    private var prefetchResultInvalidated = false
    private var portalCacheEpoch = 0
    private var diagnosticSequence = 0
    private(set) var memoryWarningGeneration = 0
    private var activeViewers: Set<UUID> = []
    var activeViewerCount: Int { activeViewers.count }
    private var readyViewers: Set<UUID> = []
    private var comparisonOwner: UUID?
    private var comparisonToken: UUID?
    private var unloadTask: Task<Void, Never>?
    private var unloadToken: UUID?
    private var subscriptions: Set<AnyCancellable> = []
    private var request: Request?
    private var pendingRequest: Request?
    private var work: Task<Void, Never>?
    private var state: PresentationState?
    private(set) var hemispherePresentation: SharpHemispherePresentation?
    private var openingTask: Task<Bool, Never>?
    private var dismissalTask: Task<Void, Never>?
    private var inlinePortalAsset: BakedSharpPortal?
    private var inlinePortalUploading = false
    private var inlineTiming: InlineTiming?

    private struct InlineTiming {
        let requestID: Int
        let start: ContinuousClock.Instant
        var outcome: ExperimentalSharpDiagnostics.Outcome
        var conversionID = 0
        var estimatedBytes = 0
        var cacheRejected = false
    }
    private var inlinePortalOwner: UUID?
    private var inlinePortalPhotoKey: String?
    private var inlinePortalSource: Source?
    private var inlinePortalToken: UUID?
    private var inlinePortalWork: Task<Void, Never>?
    private var inlinePortalPromotedPrefetch: Task<BakedSharpPortal, Error>?
    private var inlinePromotedAdmission: Bool?
    private var inlinePortalCleanup: Task<Void, Never>?
    private var inlinePortalCleanupToken: UUID?
    private weak var inlinePortalMedia: GalleryViewerMedia?
    private(set) var status: String?
    private(set) var error: String?
    private(set) var statusOwner: UUID?

    func portalAsset(owner: UUID, photoKey: String?) -> BakedSharpPortal? {
        guard inlinePortalOwner == owner, inlinePortalPhotoKey == photoKey else { return nil }
        return inlinePortalAsset
    }

    func portalToken(owner: UUID, photoKey: String?) -> UUID? {
        guard inlinePortalOwner == owner, inlinePortalPhotoKey == photoKey else { return nil }
        return inlinePortalToken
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

    func controls(owner: UUID, photoKey: String?) -> SharpHemispherePresentation? {
        guard presentationToken != nil, let request, request.owner == owner,
              request.photoKey == photoKey else { return nil }
        return hemispherePresentation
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
        notifications.publisher(for: .galleryPhotosAccessDidRevoke).sink { [weak self] _ in
            self?.invalidate(reason: .photosRevoked) { $0.isPhotos }
        }.store(in: &subscriptions)
        notifications.publisher(for: .galleryFilesystemDidRemoveItems).sink { [weak self] note in
            let ids = note.userInfo?["sourceIdentifierSet"] as? Set<String> ?? []
            self?.invalidate(reason: .hidden) { ids.contains($0.id) }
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
        let photos = sources.filter { $0.isPhotos }
        guard !photos.isEmpty else { return }
        let visible = Self.visiblePhotos(ids: photos.map(\.id))
        invalidate(reason: .photosChanged) { $0.isPhotos && !visible.contains($0) }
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
            portalBaker = nil
            // A temporary inactive phase retires 2D demand only. The owner
            // explicitly cancels ERP on background or disappearance.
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
        guard work != nil || !activeViewers.isEmpty || !portalAssetCache.isEmpty || inlinePortalOwner != nil else { return }
        activeViewers.removeAll()
        resetPrefetch()
    }

    private func resetPrefetch() {
        if !isArchiveRequest { cancelWork(.disabled) }
        if inlinePortalOwner != nil { clearInlinePortal() }
        discardLookahead()
    }

    private func handleMemoryWarning() {
        ExperimentalSharpDiagnostics.record(.memoryWarning, cacheEntries: portalAssetCache.count)
        memoryWarningGeneration += 1
        discardLookahead(preservingForeground: true)
    }

    private func discardLookahead(preservingForeground: Bool = false) {
        readyViewers.removeAll()
        prefetchDemand.removeAll()
        prefetchOwners.removeAll()
        failedPrefetches.removeAll()
        evictPortalLookahead()
        unloadAfterPrefetch(preservingForeground: preservingForeground)
    }

    private func evictPortalLookahead() {
        portalBaker = nil
        portalAssetCache.removeAll()
        portalUsageOrder.removeAll()
        portalCacheEpoch += 1
    }

    private func stopPrefetch(discardResult: Bool = false, includingPromoted: Bool = false) {
        guard includingPromoted || prefetchingTask != inlinePortalPromotedPrefetch else { return }
        prefetchResultInvalidated = prefetchResultInvalidated || discardResult
        prefetchingTask?.cancel()
    }

    // Wait for exports already in flight, then unload. A warning may arrive
    // during a cold foreground conversion, which must finish before unloading.
    @discardableResult
    private func unloadAfterPrefetch(preservingForeground: Bool = false) -> Task<Void, Never>? {
        stopPrefetch(discardResult: true)
        // ERP owns model cleanup until its crop loop has drained.
        guard work == nil else { return nil }
        let foreground = preservingForeground ? inlinePortalWork : nil
        let previous = unloadTask
        if let previous, foreground == nil { return previous }
        let drain = prefetchTask
        let cleanup = inlinePortalCleanup
        let token = UUID()
        unloadToken = token
        let task = Task {
            await previous?.value
            await drain?.value
            await cleanup?.value
            await foreground?.value
            await converter.unloadModel()
            if unloadToken == token {
                unloadTask = nil
                unloadToken = nil
                reconcilePrefetch()
            }
        }
        unloadTask = task
        return task
    }

    func beginComparison(owner: UUID) async -> Bool {
        guard inlinePortalOwner == owner || request?.owner == owner else { return false }
        let token = UUID()
        comparisonToken = token
        comparisonOwner = owner
        await unloadAfterPrefetch()?.value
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
        let window = prefetchWindow
        if let prefetchingKey, !window.contains(where: { $0.key == prefetchingKey }) {
            // A matching foreground claim has already taken ownership. Release
            // stale speculation even while an unrelated cached portal uploads.
            stopPrefetch()
        }
        guard work == nil, state == nil, inlinePortalWork == nil, inlinePortalCleanup == nil,
              !inlinePortalUploading, unloadTask == nil, comparisonOwner == nil else { return }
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
        // A warm current item must not displace useful neighbor work.
        if let prefetchingKey, !wanted.contains(where: { $0.key == prefetchingKey }) { stopPrefetch() }
        // Preserve an incoming pass before the mono fallback finishes loading.
        guard prefetchTask == nil, let owner = prefetchOwners.first,
              readyViewers.contains(owner) else { return }
        let conversionID = nextDiagnosticID()
        let epoch = portalCacheEpoch
        let conversion = Task(priority: .utility) {
            try await convertPortal(item: item, source: key.source, model: model, conversionID: conversionID)
        }
        prefetchingKey = key
        prefetchingID = conversionID
        prefetchingTask = conversion
        prefetchResultInvalidated = false
        prefetchTask = Task(priority: .utility) {
            let result = await conversion.result
            let claimed = inlinePortalPromotedPrefetch == conversion
            let window = prefetchWindow
            if !prefetchResultInvalidated, epoch == portalCacheEpoch, Self.prefetchEnabled,
               claimed || window.contains(where: { $0.key == key }) {
                switch result {
                case .success(let asset):
                    // The observer owns cache admission even if a display request
                    // retires before it can consume the finished bake.
                    if (try? verifyAccess(to: key.source)) != nil {
                        let protecting = claimed ? [] : window.prefix { $0.key != key }.map(\.key)
                        let admitted = rememberPortal(asset, for: key, protecting: protecting)
                        if claimed { inlinePromotedAdmission = admitted }
                        if !admitted { failedPrefetches.insert(key) }
                    }
                case .failure:
                    if !conversion.isCancelled { failedPrefetches.insert(key) }
                }
            }
            prefetchingTask = nil
            prefetchingKey = nil
            prefetchingID = nil
            prefetchTask = nil
            reconcilePrefetch()
        }
    }

    private func nextDiagnosticID() -> Int {
        diagnosticSequence += 1
        return diagnosticSequence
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
        func reject() -> Bool {
            ExperimentalSharpDiagnostics.record(.cache_reject_limit, conversion: asset.conversionID,
                estimatedBytes: asset.estimatedBytes, cacheEntries: portalAssetCache.count, cacheRejected: true)
            return false
        }
        guard asset.estimatedBytes <= Self.portalByteLimit else { return reject() }
        if portalAssetCache[key] != nil {
            touchPortal(key)
            return true
        }
        for hit in protecting where portalAssetCache[hit] != nil { touchPortal(hit) }
        while let oldest = portalUsageOrder.first,
              portalAssetCache.count >= Self.portalAssetLimit ||
              portalAssetCache.values.reduce(asset.estimatedBytes, { $0 + $1.estimatedBytes }) > Self.portalByteLimit {
            guard !protecting.contains(oldest) else { return reject() }
            evictPortal(oldest)
        }
        portalAssetCache[key] = asset
        touchPortal(key)
        return true
    }

    private func invalidate(reason: CancelReason, where matches: (Source) -> Bool) {
        for owner in prefetchOwners {
            prefetchDemand[owner]?.removeAll { matches(Source($0)) }
        }
        if let prefetchingKey, matches(prefetchingKey.source) {
            stopPrefetch(discardResult: true, includingPromoted: true)
        }
        if let inlinePortalSource, matches(inlinePortalSource), let owner = inlinePortalOwner {
            closeInlinePortal(owner: owner)
        }
        for key in portalUsageOrder.filter({ matches($0.source) }) { evictPortal(key) }
        failedPrefetches = failedPrefetches.filter { !matches($0.source) }
        if let pendingRequest, matches(pendingRequest.key.source) {
            cancel(owner: pendingRequest.owner, reason: reason)
        }
        if let request, matches(request.key.source) {
            cancel(owner: request.owner, reason: reason)
            revokeWorkspace(request.directory)
        }
        for key in usageOrder.filter({ matches($0.source) }) { evict(key) }
        reconcilePrefetch()
    }

    func hasPortalPreparation(for item: GalleryMediaItem) -> Bool {
        let key = CacheKey(source: Source(item), mode: .portal)
        return portalAssetCache[key] != nil || (prefetchingKey == key && prefetchingTask?.isCancelled == false)
    }

    func inlinePortalBlocked(for owner: UUID) -> Bool {
        if let inlinePortalOwner, inlinePortalOwner != owner { return true }
        return (pendingRequest ?? request).map { $0.owner != owner } ?? false
    }

    func retireForNavigation(owner: UUID, photoKey: String?) {
        if inlinePortalOwner == owner, inlinePortalPhotoKey != photoKey { clearInlinePortal() }
        if let immersive = pendingRequest ?? request, immersive.owner == owner, immersive.photoKey != photoKey {
            cancel(owner: owner, reason: .navigation)
        }
    }

    /// Claims a cache entry or a matching pass before any unrelated work is drained.
    func startInlinePortal(item: GalleryMediaItem, owner: UUID, media: GalleryViewerMedia,
                           isCurrent: () -> Bool) async {
        guard !Task.isCancelled, isCurrent() else { return }
        let started = ContinuousClock.now
        retireForNavigation(owner: owner, photoKey: item.cacheKey)
        guard !inlinePortalBlocked(for: owner) else { return }
        if pendingRequest?.owner == owner || request?.owner == owner {
            await cancelAndWait(owner: owner, reason: .inlineSwitch)
        }
        guard !Task.isCancelled, isCurrent(), work == nil, state == nil, inlinePortalOwner == nil,
              item.mediaType == .image, activeViewers.contains(owner), Self.prefetchEnabled else { return }
        let key = CacheKey(source: Source(item), mode: .portal)
        let cached = portalAssetCache[key]
        guard let model = Self.findModel().url else {
            statusOwner = owner
            error = "Sharp.mlmodelc is missing. Add it to the app bundle or Documents."
            return
        }
        let promoted = cached == nil && prefetchingKey == key && prefetchingTask?.isCancelled == false
            ? prefetchingTask : nil
        inlinePortalPromotedPrefetch = promoted
        inlinePromotedAdmission = nil
        if cached == nil, promoted == nil { stopPrefetch() }
        prefetchOwners.removeAll { $0 == owner }
        prefetchOwners.insert(owner, at: 0)

        let token = UUID()
        let epoch = portalCacheEpoch
        inlinePortalOwner = owner
        inlinePortalPhotoKey = item.cacheKey
        inlinePortalSource = key.source
        inlinePortalToken = token
        inlinePortalMedia = media
        inlineTiming = InlineTiming(requestID: nextDiagnosticID(), start: started,
            outcome: cached != nil ? .cacheHit : promoted != nil ? .prefetchPromoted : .coldMiss,
            conversionID: promoted == nil ? 0 : prefetchingID ?? 0)
        statusOwner = owner
        status = cached == nil ? "Preparing SHARP portal…" : nil
        error = nil

        let cleanup = inlinePortalCleanup
        let barrier = unloadTask
        let observer = prefetchTask
        let drain = cached == nil && promoted == nil ? observer : nil
        if let cached {
            // Publishing a warm asset does not depend on a prior prediction, even
            // when a retired request or comparison is still releasing its media.
            do {
                try verifyAccess(to: key.source)
                touchPortal(key)
                publishInlinePortal(cached)
            } catch {
                evictPortal(key)
                failInlinePortal(owner: owner, error: error)
                return
            }
        }
        inlinePortalWork = Task {
            defer {
                if inlinePortalToken == token {
                    inlinePortalWork = nil
                    inlinePortalPromotedPrefetch = nil
                    inlinePromotedAdmission = nil
                    status = nil
                    if error == nil { statusOwner = nil }
                    reconcilePrefetch()
                }
            }
            do {
                await cleanup?.value
                await barrier?.value
                await drain?.value
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                await media.beginSharpMemoryAdmission(for: item)
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                if cached == nil {
                    let asset: BakedSharpPortal
                    if let promoted, case .success(let ready) = await promoted.result {
                        await observer?.value
                        asset = ready
                    } else {
                        try Task.checkCancellation()
                        // Finish observing the speculative pass before retrying it.
                        if promoted != nil {
                            await observer?.value
                            try Task.checkCancellation()
                            inlineTiming?.outcome = .coldMiss
                        }
                        let conversionID = nextDiagnosticID()
                        inlineTiming?.conversionID = conversionID
                        asset = try await convertPortal(item: item, source: key.source, model: model,
                                                        conversionID: conversionID)
                    }
                    try Task.checkCancellation()
                    try verifyAccess(to: key.source)
                    guard inlinePortalToken == token, Self.prefetchEnabled else { throw CancellationError() }
                    if epoch == portalCacheEpoch {
                        let admitted = inlinePromotedAdmission ?? rememberPortal(asset, for: key)
                        inlineTiming?.cacheRejected = !admitted
                    }
                    publishInlinePortal(asset)
                }
            } catch is CancellationError {
                if inlinePortalToken == token { clearInlinePortal() }
            } catch {
                if inlinePortalToken == token, !Task.isCancelled {
                    evictPortal(key)
                    failInlinePortal(owner: owner, error: error)
                }
            }
        }
    }

    private func publishInlinePortal(_ portal: BakedSharpPortal) {
        inlineTiming?.conversionID = portal.conversionID
        inlineTiming?.estimatedBytes = portal.estimatedBytes
        inlinePortalUploading = true
        inlinePortalAsset = portal
    }

    func beginPortalUpload(token: UUID) throws {
        guard inlinePortalToken == token, let portal = inlinePortalAsset else { throw CancellationError() }
        inlinePortalUploading = true
        if inlineTiming == nil {
            // Returning from Compare Apple rebuilds the same baked asset.
            inlineTiming = InlineTiming(requestID: nextDiagnosticID(), start: .now, outcome: .cacheHit,
                conversionID: portal.conversionID, estimatedBytes: portal.estimatedBytes)
        }
    }

    func portalReady(token: UUID, result: ExperimentalSharpDiagnostics.Result, uploadMs: Double) {
        guard inlinePortalToken == token else { return }
        inlinePortalUploading = false
        finishInlineTiming(result: result, uploadMs: uploadMs)
        reconcilePrefetch()
    }

    private func finishInlineTiming(result: ExperimentalSharpDiagnostics.Result, uploadMs: Double = 0) {
        guard let timing = inlineTiming else { return }
        inlineTiming = nil
        var stages = ExperimentalSharpDiagnostics.Stages()
        stages.uploadMs = uploadMs
        ExperimentalSharpDiagnostics.record(.presentation, request: timing.requestID, conversion: timing.conversionID,
            outcome: timing.outcome, result: result, stages: stages,
            totalMs: ExperimentalSharpDiagnostics.elapsed(since: timing.start), estimatedBytes: timing.estimatedBytes,
            cacheEntries: portalAssetCache.count, cacheRejected: timing.cacheRejected)
    }

    private func failInlinePortal(owner: UUID, error: Error) {
        finishInlineTiming(result: .failed)
        clearInlinePortal()
        statusOwner = owner
        self.error = error.localizedDescription
    }

    func closeInlinePortal(owner: UUID) {
        guard inlinePortalOwner == owner else { return }
        clearInlinePortal()
    }

    func inlinePortalFailed(owner: UUID, token: UUID, message: String) {
        guard inlinePortalOwner == owner, inlinePortalToken == token else { return }
        finishInlineTiming(result: .failed)
        closeInlinePortal(owner: owner)
        statusOwner = owner
        error = message
    }

    private func clearInlinePortal() {
        let media = inlinePortalMedia
        if let owner = inlinePortalOwner, let media {
            media.clearSharpComparison()
            endComparison(owner: owner, media: media)
        }
        let work = inlinePortalWork
        finishInlineTiming(result: .cancelled)
        let previousCleanup = inlinePortalCleanup
        inlinePortalToken = nil
        work?.cancel()
        inlinePortalWork = nil
        inlinePortalPromotedPrefetch = nil
        inlinePromotedAdmission = nil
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
        let cleanupToken = UUID()
        inlinePortalCleanupToken = cleanupToken
        let cleanup = Task { @MainActor in
            await previousCleanup?.value
            await work?.value
            media?.clearSharpComparison()
            await media?.waitForSharpComparison()
            media?.endSharpMemoryAdmission()
            if inlinePortalCleanupToken == cleanupToken {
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

    @discardableResult
    func start(item: GalleryMediaItem, owner: UUID, mode: SplatViewingMode,
               preset: ERP180RigPreset = .highPPD, open: OpenImmersiveSpaceAction, dismiss: DismissImmersiveSpaceAction, media: GalleryViewerMedia,
               archive: HemisphereLayerAsset? = nil) -> Bool {
        guard work == nil, mode == .immersive,
              (archive != nil || (activeViewers.contains(owner) && Self.prefetchEnabled)),
              !inlinePortalBlocked(for: owner) else { return false }
        closeInlinePortal(owner: owner)
        statusOwner = owner
        error = nil
        let model = archive == nil ? Self.findModel().url : nil
        guard model != nil || archive != nil else {
            error = "Sharp.mlmodelc is missing. Add it to the app bundle or Documents."
            return false
        }
        let key = CacheKey(source: Source(item), mode: mode, preset: preset)
        let token = UUID()
        let directory = Self.cacheDirectory.appending(path: token.uuidString, directoryHint: .isDirectory)
        let next = Request(owner: owner, photoKey: item.cacheKey, key: key, token: token,
                           directory: directory, dismiss: dismiss, media: media, isArchive: archive != nil)
        evictPortalLookahead()
        let drain = unloadAfterPrefetch()
        let previousDismissal = beginDismissal()
        pendingRequest = next
        status = "Preparing SHARP scene…"
        cancelReason = nil
        cropIndex.withLock { $0 = -1 }
        let started = ContinuousClock.now
        ExperimentalSharpDiagnostics.recordERP(.erp_start, [preset.inferenceCount])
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
                let retained: Int
                if let archive {
                    guard request?.token == token else { throw CancellationError() }
                    hemispherePresentation = SharpHemispherePresentation(asset: archive)
                    retained = archive.sourceSplatCount
                } else if let model {
                    retained = try await prepareScene(item: item, request: next, model: model)
                } else {
                    throw GenerationError.sourceUnavailable
                }
                try Task.checkCancellation()
                try verifyAccess(to: key.source)
                await openPresentation(token: token, open: open)
                try Task.checkCancellation()
                ExperimentalSharpDiagnostics.recordERP(.erp_finish, [
                    Int(ExperimentalSharpDiagnostics.elapsed(since: started)), retained
                ])
            } catch {
                let index = cropIndex.withLock { $0 }
                if Task.isCancelled || error is CancellationError {
                    let reason = cancelReason ?? .unexpected
                    ExperimentalSharpDiagnostics.recordERP(.erp_cancel, [reason.rawValue, index])
                    if reason == .unexpected || reason == .background {
                        self.error = "180° generation stopped. Try again."
                    }
                } else {
                    ExperimentalSharpDiagnostics.recordERP(.erp_error,
                        ExperimentalSharpDiagnostics.errorCodes(error) + [index])
                    if error is SharpGaussianExport.ExportError, index >= 0 {
                        self.error = "SHARP couldn’t decode crop \(index + 1) of \(preset.inferenceCount). Try again."
                    } else {
                        self.error = error.localizedDescription
                    }
                }
            }
        }
        return true
    }

    private func prepareScene(item: GalleryMediaItem, request: Request, model: URL) async throws -> Int {
        let key = request.key
        if let cached = cache[key], FileManager.default.fileExists(atPath: cached.ply.path),
           FileManager.default.fileExists(atPath: cached.ply.deletingPathExtension().appendingPathExtension("camera.json").path) {
            touch(key)
            try await bakeHemisphere(sceneURL: cached.ply, request: request)
            return cached.retained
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
            let image = try await Self.decode(data: GalleryMediaRequest.imageData(item))
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: request.directory, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete])
            let (url, retained) = try await Self.generateERP(image: consume image, model: model, directory: request.directory,
                                                preset: key.preset, converter: converter, cropIndex: cropIndex, progress: progress)
            try Task.checkCancellation()
            try verifyAccess(to: key.source)
            try remember(url, directory: request.directory, retained: retained, for: key)
            try await bakeHemisphere(sceneURL: url, request: request)
            return retained
        } catch {
            await converter.unloadModel()
            throw error
        }
    }

    private func bakeHemisphere(sceneURL: URL, request: Request) async throws {
        status = "Baking immersive layers…"
        let cameraURL = sceneURL.deletingPathExtension().appendingPathExtension("camera.json")
        let camera = try SharpCamera.load(from: cameraURL)
        try Task.checkCancellation()
        let started = ContinuousClock.now
        let asset: HemisphereLayerAsset
        do {
            let baker = try await Self.makePortalBaker()
            let layers = try await baker.makeHemisphereLayers(
                sceneURL: sceneURL,
                camera: camera,
                options: HemisphereLayerOptions(
                    frontResolution: 2048,
                    colorFormat: .rgba8UnormSRGB,
                    minimumPageAlpha: 1.0 / 255.0,
                    includeDepthAtlas: false
                ),
                progress: { message in
                    Task { @MainActor in
                        let coordinator = Self.shared
                        guard coordinator.request?.token == request.token,
                              coordinator.status != nil, coordinator.state == nil else { return }
                        coordinator.status = message
                    }
                }
            )
            try Task.checkCancellation()
            let png = try? Data(contentsOf: Self.backdropURL(for: sceneURL), options: .alwaysMapped)
            asset = HemisphereLayerAsset(faces: layers.faces, camera: layers.camera,
                sourceSplatCount: layers.sourceSplatCount, sourceERPBackdropPNG: png)
        }
        let bakeMs = ExperimentalSharpDiagnostics.elapsed(since: started)
        ExperimentalSharpDiagnostics.recordHemisphereBake(
            estimatedBytes: asset.estimatedBytes,
            totalTileCount: asset.totalTileCount,
            bakeMs: bakeMs
        )
        try Task.checkCancellation()
        try verifyAccess(to: request.key.source)
        guard self.request?.token == request.token else { throw CancellationError() }
        hemispherePresentation = SharpHemispherePresentation(asset: asset)
    }

    private func getPortalBaker(retainingFor epoch: Int) async throws -> SplatPortalBaker {
        if let portalBaker { return portalBaker }
        let baker = try await Self.makePortalBaker()
        try Task.checkCancellation()
        // A memory warning may let foreground work finish without retaining its baker.
        if epoch == portalCacheEpoch { portalBaker = baker }
        return baker
    }

    @concurrent
    nonisolated private static func makePortalBaker() async throws -> SplatPortalBaker {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw GenerationError.portalUnavailable
        }
        return try SplatPortalBaker(device: device, commandQueue: queue)
    }

    private func convertPortal(item: GalleryMediaItem, source: Source, model: URL,
                               conversionID: Int) async throws -> BakedSharpPortal {
        let start = ContinuousClock.now
        let epoch = portalCacheEpoch
        var stages = ExperimentalSharpDiagnostics.Stages()
        var result = ExperimentalSharpDiagnostics.Result.cancelled
        var estimatedBytes = 0
        defer {
            ExperimentalSharpDiagnostics.record(.conversion, conversion: conversionID, result: result, stages: stages,
                totalMs: ExperimentalSharpDiagnostics.elapsed(since: start), estimatedBytes: estimatedBytes,
                cacheEntries: portalAssetCache.count)
        }
        do {
            try Task.checkCancellation()
            try verifyAccess(to: source)
            let image: CGImage
            do {
                let data: Data
                do {
                    let readStart = ContinuousClock.now
                    defer { stages.sourceReadMs = ExperimentalSharpDiagnostics.elapsed(since: readStart) }
                    data = try await GalleryMediaRequest.imageData(item)
                }
                let decodeStart = ContinuousClock.now
                defer { stages.imgDecodeMs = ExperimentalSharpDiagnostics.elapsed(since: decodeStart) }
                image = try await Self.decode(data: data)
            }
            try Task.checkCancellation()
            let baker = try await getPortalBaker(retainingFor: epoch)
            guard Self.prefetchEnabled, activeViewerCount > 0, Self.findModel().url == model,
                  comparisonOwner == nil, state == nil else { throw CancellationError() }
            try verifyAccess(to: source)
            let options = PortalLayerOptions(colorFormat: .rgba8UnormSRGB, minimumPageAlpha: 1.0 / 255.0)
            let asset: PortalLayerAsset
            do {
                let convertStart = ContinuousClock.now
                let bakeTiming = Mutex<(start: ContinuousClock.Instant?, end: ContinuousClock.Instant?)>((nil, nil))
                defer {
                    let bake = bakeTiming.withLock { $0 }
                    let end = bake.end ?? .now
                    stages.convertMs = ExperimentalSharpDiagnostics.elapsed(since: convertStart, until: bake.start ?? end)
                    if let start = bake.start {
                        stages.bakeMs = ExperimentalSharpDiagnostics.elapsed(since: start, until: end)
                    }
                }
                asset = try await converter.convertToPortalLayers(
                    cgImage: image, focalLengthPx: nil, sourceImage: "photo",
                    modelURL: model, baker: baker, options: options, keepModelLoaded: true
                ) { stage in
                    // The pinned API reports both boundaries synchronously.
                    switch stage {
                    case "Baking portal layers": bakeTiming.withLock { $0.start = .now }
                    case "Conversion complete": bakeTiming.withLock { $0.end = .now }
                    default: break
                    }
                }
            }
            try Task.checkCancellation()
            try verifyAccess(to: source)
            let backdrop = await Self.makeBackdrop(from: image)
            try Task.checkCancellation()
            let portal = BakedSharpPortal(conversionID: conversionID, asset: asset, backdropImage: backdrop)
            estimatedBytes = portal.estimatedBytes
            result = .success
            return portal
        } catch {
            result = (Task.isCancelled || error is CancellationError) ? .cancelled : .failed
            throw error
        }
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

    func cancel(owner: UUID, reason: CancelReason) {
        if reason == .disabled, (pendingRequest ?? request)?.owner == owner, isArchiveRequest {
            return
        }
        if statusOwner == owner {
            statusOwner = nil
            status = nil
            error = nil
            cancelWork(reason)
            if work != nil { stopPrefetch() }
        }
        if request?.owner == owner { close() }
    }

    func cancelAndWait(owner: UUID, reason: CancelReason) async {
        // The load task can run before SwiftUI delivers the settings change.
        if !Self.prefetchEnabled { disableSharp() }
        if reason == .disabled, (pendingRequest ?? request)?.owner == owner, isArchiveRequest {
            return
        }
        let activeWork = (statusOwner == owner || request?.owner == owner || pendingRequest?.owner == owner) ? work : nil
        closeInlinePortal(owner: owner)
        let pendingInlineCleanup = inlinePortalCleanup
        cancel(owner: owner, reason: reason)
        await activeWork?.value
        await pendingInlineCleanup?.value
        await unloadTask?.value
        if request?.owner == owner { await beginDismissal()?.value }
    }

    private func beginDismissal(alreadyDismissed: Bool = false) -> Task<Void, Never>? {
        if let dismissalTask { return dismissalTask }
        guard let request, state?.token == request.token else { return nil }
        state = .closing(request.token)
        let presentation = hemispherePresentation
        hemispherePresentation = nil
        presentation?.clear()
        request.media.clearSharpComparison()
        endComparison(owner: request.owner, media: request.media)
        let opening = openingTask
        let dismissal = Task {
            // During opening, only this task handles the eventual result and dismissal.
            let opened = await opening?.value ?? true
            if opened, !alreadyDismissed { await request.dismiss() }
            await presentation?.waitForUpload()
            await request.media.waitForSharpComparison()
            openingTask = nil
            state = nil
            finishRequest(request)
            dismissalTask = nil
        }
        dismissalTask = dismissal
        return dismissal
    }

    private func finishRequest(_ finished: Request) {
        defer { reconcilePrefetch() }
        guard request?.token == finished.token else { return }
        // Cancellation can land after the bake but before the space starts opening.
        hemispherePresentation?.clear()
        hemispherePresentation = nil
        finished.media.endSharpMemoryAdmission()
        request = nil
    }

    func hemisphereDisappeared(_ presentation: SharpHemispherePresentation) {
        guard hemispherePresentation === presentation else { return }
        _ = beginDismissal(alreadyDismissed: true)
    }

    func hemisphereFailed(_ presentation: SharpHemispherePresentation) {
        guard hemispherePresentation === presentation else { return }
        if statusOwner == request?.owner { error = "Couldn’t render the SHARP scene." }
        close()
    }

    private func verifyAccess(to source: Source) throws {
        if source.isPhotos && !Self.visiblePhotos(ids: [source.id]).contains(source) {
            throw GenerationError.sourceUnavailable
        }
    }

    private func remember(_ ply: URL, directory: URL, retained: Int, for key: CacheKey) throws {
        let camera = ply.deletingPathExtension().appendingPathExtension("camera.json")
        let plyBytes = try ply.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let cameraBytes = try camera.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let backdrop = Self.backdropURL(for: ply)
        var bytes = plyBytes + cameraBytes
        if FileManager.default.fileExists(atPath: backdrop.path) {
            let size = try backdrop.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            if bytes + size <= Self.cacheByteLimit {
                bytes += size
            } else {
                // Never reject a full-quality scene solely for the optional background.
                try FileManager.default.removeItem(at: backdrop)
            }
        }
        guard bytes <= Self.cacheByteLimit else { throw GenerationError.sceneTooLarge }
        while let oldest = usageOrder.first, cache.count >= Self.cacheEntryLimit ||
                cache.values.reduce(bytes, { $0 + $1.bytes }) > Self.cacheByteLimit {
            evict(oldest)
        }
        cache[key] = CachedScene(directory: directory, ply: ply, bytes: bytes, retained: retained)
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
    nonisolated private static func decode(data: Data) async throws -> CGImage {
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

            return image
        }
    }

    nonisolated private static func backdropURL(for ply: URL) -> URL {
        ply.deletingPathExtension().appendingPathExtension("source-erp.png")
    }

    @concurrent
    nonisolated private static func generateERP(image: consuming CGImage, model: URL, directory: URL, preset: ERP180RigPreset,
                                              converter: SharpImageConverter, cropIndex: borrowing Mutex<Int>,
                                              progress: @escaping @Sendable (String) -> Void) async throws -> (URL, Int) {
        try Task.checkCancellation()
        let ply = directory.appendingPathComponent("scene.ply")
        // Stream the oriented source to protected storage before consuming it.
        // The model and crop spool never need to retain a second full-size image.
        let backdrop = backdropURL(for: ply)
        autoreleasepool {
            guard let destination = CGImageDestinationCreateWithURL(
                backdrop as CFURL, UTType.png.identifier as CFString, 1, nil
            ) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            if !CGImageDestinationFinalize(destination) { try? FileManager.default.removeItem(at: backdrop) }
        }
        try Task.checkCancellation()
        let result = try await ERP180Pipeline.generate(
            erp: consume image, inputURL: directory.appendingPathComponent("photo"), plyURL: ply,
            model: ERP180ModelMetadata(focalInputRoute: "SplatCore convertToCloud"),
            preset: preset, maxSplats: nil,
            cropWillStart: { index in
                cropIndex.withLock { $0 = index }
                progress("Generating crop \(index + 1) of \(preset.inferenceCount)…")
            },
            cropDidSpool: { index, count, ms in
                ExperimentalSharpDiagnostics.recordERPCrop(cropIndex: index, cropCount: count, cropMs: ms)
                if index + 1 == count {
                    cropIndex.withLock { $0 = -2 }
                    progress("Merging 180° scene…")
                }
            },
            inferenceDidFinish: { await converter.unloadModel() },
            spoolCrop: { _, cloud, write in
                try autoreleasepool { try write(localGaussians(from: cloud)) }
            }
        ) { _, image, focalLength in
            try await converter.convertToCloud(cgImage: image, focalLengthPx: focalLength,
                sourceImage: "photo", modelURL: model, keepModelLoaded: true)
        }
        try FileManager.default.removeItem(at: result.manifestURL)
        return (result.plyURL, result.diagnostics.retainedCounts.reduce(0, +))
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
