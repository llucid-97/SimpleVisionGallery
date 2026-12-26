//
//  GalleryManager.swift
//  simple_vision_tools
//
//  Created by Codex Vector on 24/05/2026.
//

import Combine
import Foundation
@preconcurrency import Photos
import SwiftUI
#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#endif

#if canImport(UIKit)
    typealias GalleryPlatformImage = UIImage
#elseif canImport(AppKit)
    typealias GalleryPlatformImage = NSImage
#endif

nonisolated enum GalleryLibrarySection: String, CaseIterable, Sendable {
    case albums
    case photos
    case unfiled
    case recycleBin
}

nonisolated enum GalleryMediaFilter: String, CaseIterable, Sendable {
    case all
    case photos
    case videos

    var title: String {
        switch self {
        case .all: "Photos and Videos"
        case .photos: "Photos"
        case .videos: "Videos"
        }
    }
}

nonisolated enum GalleryAlbumSortMode: String, CaseIterable, Sendable {
    case name
    case dateModified
    case random
    case custom

    var title: String {
        switch self {
        case .name: "Name"
        case .dateModified: "Date Modified"
        case .random: "Random"
        case .custom: "Custom"
        }
    }
}

struct GalleryAlbum: Identifiable, Hashable {
    let id: String
    let title: String
    let assetCount: Int
    let collection: PHAssetCollection?
    let coverAsset: PHAsset?
    let virtualScope: GalleryVirtualScope?
    let photoCount: Int
    let videoCount: Int
    let latestModificationDate: Date?
    let filesystemAlbum: GalleryFilesystemAlbum?
    var sourceSymbol: String { filesystemAlbum == nil ? "photo.on.rectangle.angled" : "folder.fill" }

    init(
        id: String,
        title: String,
        assetCount: Int,
        collection: PHAssetCollection?,
        coverAsset: PHAsset?,
        virtualScope: GalleryVirtualScope? = nil,
        photoCount: Int? = nil,
        videoCount: Int? = nil,
        latestModificationDate: Date? = nil,
        filesystemAlbum: GalleryFilesystemAlbum? = nil
    ) {
        self.id = id
        self.title = title
        self.assetCount = assetCount
        self.collection = collection
        self.coverAsset = coverAsset
        self.virtualScope = virtualScope
        self.photoCount = photoCount ?? Self.mediaAssetCount(in: collection, type: .image)
        self.videoCount = videoCount ?? Self.mediaAssetCount(in: collection, type: .video)
        self.latestModificationDate = latestModificationDate
        self.filesystemAlbum = filesystemAlbum
    }

    private static func mediaAssetCount(in collection: PHAssetCollection?, type: PHAssetMediaType) -> Int {
        guard let collection else { return 0 }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d", type.rawValue)
        return PHAsset.fetchAssets(in: collection, options: options).count
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: GalleryAlbum, rhs: GalleryAlbum) -> Bool {
        lhs.id == rhs.id
    }

}

struct GalleryToast: Identifiable, Equatable {
    enum Kind {
        case info
        case success
        case warning
        case error
    }

    let id = UUID()
    let kind: Kind
    let message: String
}

nonisolated enum GalleryDeletionMediaKind: String, Sendable {
    case photo
    case video
    case other
}

nonisolated struct GalleryDeletionCandidate: Hashable, Sendable {
    let localIdentifier: String
    let mediaKind: GalleryDeletionMediaKind
}

nonisolated struct GalleryDeletionPlan: Identifiable, Equatable, Sendable {
    let id: UUID
    let candidates: [GalleryDeletionCandidate]
    let files: [GalleryFilesystemMediaRecord]
    let sourceAlbumID: String?
    let photosBinID: String?

    init?(candidates: [GalleryDeletionCandidate], sourceAlbumID: String? = nil, photosBinID: String? = nil,
          files: [GalleryFilesystemMediaRecord] = [], id: UUID = UUID()) {
        guard !candidates.isEmpty || !files.isEmpty,
            Set(files.map(\.id)).count == files.count,
            candidates.allSatisfy({ !$0.localIdentifier.isEmpty }),
            Set(candidates.map(\.localIdentifier)).count == candidates.count
        else {
            return nil
        }

        self.id = id
        self.candidates = candidates
        self.files = files
        self.sourceAlbumID = sourceAlbumID
        self.photosBinID = photosBinID
    }

    var localIdentifiers: [String] {
        candidates.map(\.localIdentifier)
    }

    var totalCount: Int {
        candidates.count + files.count
    }

    var photoCount: Int {
        candidates.count { $0.mediaKind == .photo } + files.count { $0.mediaKind == .photo }
    }

    var videoCount: Int {
        candidates.count { $0.mediaKind == .video } + files.count { $0.mediaKind == .video }
    }

    var otherCount: Int {
        candidates.count { $0.mediaKind == .other } + files.count { $0.mediaKind == .sharpScene }
    }

    var mediaBreakdown: String {
        let parts = [
            Self.countDescription(photoCount, singular: "photo"),
            Self.countDescription(videoCount, singular: "video"),
            Self.countDescription(otherCount, singular: "other item"),
        ].compactMap { $0 }
        return parts.joined(separator: ", ")
    }

    func matchesLiveCandidates(_ liveCandidates: [GalleryDeletionCandidate]) -> Bool {
        liveCandidates.count == candidates.count
            && Set(liveCandidates) == Set(candidates)
    }

    private static func countDescription(_ count: Int, singular: String) -> String? {
        guard count > 0 else { return nil }
        return "\(count) \(singular)\(count == 1 ? "" : "s")"
    }
}

nonisolated struct GalleryDeletionReviewAuthority {
    private var pendingReview: GalleryDeletionPlan?

    mutating func issue(_ review: GalleryDeletionPlan) {
        pendingReview = review
    }

    mutating func consume(_ review: GalleryDeletionPlan) -> Bool {
        defer { pendingReview = nil }
        return pendingReview == review
    }

    mutating func invalidate() {
        pendingReview = nil
    }
}

private struct GalleryNamedAssetIndex: Sendable {
    let index: Int
    let name: String
}

nonisolated enum GalleryAssetSortMode: String, CaseIterable, Identifiable, Sendable {
    case photosOrder
    case name
    case date
    case size
    case random

    var id: String { rawValue }

    var title: String {
        switch self {
        case .photosOrder:
            return "Photos Order"
        case .name:
            return "Name"
        case .date:
            return "Date"
        case .size:
            return "Size"
        case .random:
            return "Random"
        }
    }

    var systemImage: String {
        switch self {
        case .photosOrder:
            return "list.number"
        case .name:
            return "textformat"
        case .date:
            return "calendar"
        case .size:
            return "externaldrive"
        case .random:
            return "shuffle"
        }
    }
}

nonisolated enum GalleryPagingPolicy {
    static let initialPageSize = 360
    static let pageSize = 240

    static func visibleCount(current: Int, total: Int, resetsForNewAlbum: Bool) -> Int {
        let boundedTotal = max(0, total)
        let startingCount = resetsForNewAlbum ? 0 : max(0, current)
        return min(max(startingCount, initialPageSize), boundedTotal)
    }
}

nonisolated enum GalleryAlbumIndexingPolicy {
    static let minimumProgressStride = 12
    static let maximumProgressUpdates = 200

    static func progressStride(total: Int) -> Int {
        max(minimumProgressStride, max(1, total / maximumProgressUpdates))
    }

    static func shouldReportProgress(processed: Int, total: Int) -> Bool {
        guard processed > 0, total > 0 else { return false }
        return processed == 1
            || processed.isMultiple(of: progressStride(total: total))
            || processed >= total
    }
}

nonisolated struct GalleryAlbumIndexingProgress: Equatable, Sendable {
    let processed: Int
    let total: Int
}

nonisolated struct GalleryAlbumIndexingRun: Sendable {
    let generation: UUID
    let total: Int
    private(set) var processed = 0

    init(generation: UUID = UUID(), total: Int) {
        self.generation = generation
        self.total = max(0, total)
    }

    mutating func advance() -> GalleryAlbumIndexingProgress? {
        guard processed < total else { return nil }

        processed += 1
        guard
            GalleryAlbumIndexingPolicy.shouldReportProgress(
                processed: processed,
                total: total
            )
        else {
            return nil
        }
        return GalleryAlbumIndexingProgress(processed: processed, total: total)
    }

    func canCommit(currentGeneration: UUID, isCancelled: Bool) -> Bool {
        !isCancelled && generation == currentGeneration && processed == total
    }
}

nonisolated struct GalleryAlbumChangeDecision: Equatable, Sendable {
    let shouldReloadAlbums: Bool
    let shouldRefreshAssets: Bool

    init(
        committedFetchChanged: Bool,
        inFlightFetchChanged: Bool,
        assetFetchChanged: Bool
    ) {
        shouldReloadAlbums = committedFetchChanged || inFlightFetchChanged
        shouldRefreshAssets = assetFetchChanged
    }
}

nonisolated struct GalleryAssetRefreshAuthority: Equatable, Sendable {
    let id: UUID
    let albumID: String
    let selectionGeneration: UUID

    static func issue(
        selectedAlbumID: String?,
        selectionGeneration: UUID,
        changedFetchAlbumIDs: Set<String>
    ) -> Self? {
        guard
            let selectedAlbumID,
            changedFetchAlbumIDs.contains(selectedAlbumID)
        else {
            return nil
        }
        return Self(
            id: UUID(),
            albumID: selectedAlbumID,
            selectionGeneration: selectionGeneration
        )
    }

    func isCurrent(albumID: String?, selectionGeneration: UUID) -> Bool {
        self.albumID == albumID && self.selectionGeneration == selectionGeneration
    }
}

nonisolated struct GalleryAlbumRemovalWarningIntent: Equatable, Sendable {
    let albumID: String

    func shouldWarn(selectedAlbumID: String?, availableAlbumIDs: Set<String>) -> Bool {
        selectedAlbumID == albumID && !availableAlbumIDs.contains(albumID)
    }
}

nonisolated struct GalleryAlbumOpenIntent: Equatable, Sendable {
    let id: UUID
    let albumID: String
    let selectionGeneration: UUID

    func isCurrent(albumID: String?, selectionGeneration: UUID) -> Bool {
        self.albumID == albumID && self.selectionGeneration == selectionGeneration
    }
}

nonisolated struct GalleryAlbumCommitActions: Equatable, Sendable {
    let shouldRefreshAssets: Bool
    let refreshesExternalAssetChange: Bool
    let shouldWarnAboutRemoval: Bool

    init(
        defaultAssetRefreshRequested: Bool,
        pendingAssetRefresh: GalleryAssetRefreshAuthority?,
        removalWarning: GalleryAlbumRemovalWarningIntent?,
        selectedAlbumID: String?,
        albumSelectionGeneration: UUID,
        availableAlbumIDs: Set<String>
    ) {
        let selectedAlbumIsAvailable = selectedAlbumID.map(availableAlbumIDs.contains) ?? false
        refreshesExternalAssetChange =
            selectedAlbumIsAvailable
            && (pendingAssetRefresh?.isCurrent(
                albumID: selectedAlbumID,
                selectionGeneration: albumSelectionGeneration
            ) ?? false)
        shouldRefreshAssets =
            selectedAlbumIsAvailable
            && (defaultAssetRefreshRequested || refreshesExternalAssetChange)
        shouldWarnAboutRemoval =
            removalWarning?.shouldWarn(
                selectedAlbumID: selectedAlbumID,
                availableAlbumIDs: availableAlbumIDs
            ) ?? false
    }
}

@MainActor
final class GalleryManager: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    static let initialPageSize = GalleryPagingPolicy.initialPageSize
    static let pageSize = GalleryPagingPolicy.pageSize
    static let preheatPadding = 120
    nonisolated static let thumbnailTargetSize = CGSize(width: 260, height: 260)
    private static let assetSortModeDefaultsKey = "gallery.assetSortMode.v1"
    private static let nameSortAscendingDefaultsKey = "gallery.nameSortAscending.v1"
    private static let dateSortAscendingDefaultsKey = "gallery.dateSortAscending.v1"
    private static let sizeSortAscendingDefaultsKey = "gallery.sizeSortAscending.v1"
    private static let mediaFilterDefaultsKey = "gallery.mediaFilter.v1"
    private static let albumSortModeDefaultsKey = "gallery.albumSortMode.v1"
    private static let albumCustomOrderDefaultsKey = "gallery.albumCustomOrder.v1"
    private static let albumRandomOrderDefaultsKey = "gallery.albumRandomOrder.v1"

    @Published var authorizationStatus: PHAuthorizationStatus = .notDetermined {
        didSet {
            guard oldValue != authorizationStatus else { return }
            photoAccessEpoch = UUID()
            #if canImport(UIKit) || canImport(AppKit)
            thumbnailCache.removeAllObjects()
            #endif
            imageManager.stopCachingImagesForAllAssets()
            if oldValue == .authorized || oldValue == .limited {
                clearPreviousPhotoAccess()
            }
        }
    }
    @Published var albums: [GalleryAlbum] = []
    @Published private(set) var librarySection: GalleryLibrarySection = .albums
    @Published private(set) var virtualLibraryRevision = 0
    @Published private var visibilityPreferences = GalleryVisibilityPreferences()
    @Published private(set) var assetSortMode: GalleryAssetSortMode = .photosOrder
    @Published private(set) var mediaFilter: GalleryMediaFilter = .all
    @Published private(set) var albumSortMode: GalleryAlbumSortMode = .name
    @Published var mediaSearchQuery = ""
    @Published private(set) var nameSortAscending = true
    @Published private(set) var dateSortAscending = false
    @Published private(set) var sizeSortAscending = true
    @Published private(set) var isSortingAssets = false
    @Published private(set) var sortingMessage: String?
    @Published var selectedAlbum: GalleryAlbum?
    @Published private var requestedVisibleAssetCount = 0
    private var backingTotalAssetCount = 0
    var visibleAssetCount: Int {
        get { min(requestedVisibleAssetCount, totalAssetCount) }
        set { requestedVisibleAssetCount = newValue }
    }
    var totalAssetCount: Int {
        get {
            rebuildPendingDisplayIndexIfNeeded()
            return pendingDisplayIndex.count
        }
        set {
            pendingDisplayIndexDirty = true
            backingTotalAssetCount = newValue
            objectWillChange.send()
        }
    }
    @Published var selectedIndexes = IndexSet()
    @Published var rangeAnchorIndex: Int?
    @Published private(set) var rangeSelectionEndpoints: [Int] = []
    @Published var isLoadingAlbums = false
    @Published var isLoadingAlbum = false
    @Published var loadedAlbumCount = 0
    @Published var totalAlbumCount = 0
    @Published var isPerformingOperation = false
    @Published var operationMessage: String?
    @Published var errorMessage: String?
    @Published var toast: GalleryToast?
    @Published var selectionFeedbackSignal = 0
    @Published var successFeedbackSignal = 0
    @Published var warningFeedbackSignal = 0
    @Published var errorFeedbackSignal = 0

    private var albumFetchResult: PHFetchResult<PHAssetCollection>?
    private var assetFetchResult: PHFetchResult<PHAsset>?
    private var assetScopeIndexes: [Int]?
    private var assetDisplayOrder: [Int]? {
        didSet { viewerSnapshotID = UUID(); pendingDisplayIndexDirty = true }
    }
    private var viewerSnapshotID = UUID()
    private var albumLoadGeneration = UUID()
    private var inFlightAlbumFetchGeneration: UUID?
    private var inFlightAlbumFetchResult: PHFetchResult<PHAssetCollection>?
    private var albumSelectionGeneration = UUID()
    private var assetLoadGeneration = UUID()
    private var assetFetchAlbumID: String?
    private var inFlightAssetFetchGeneration: UUID?
    private var inFlightAssetFetchAlbumID: String?
    private var inFlightAssetFetchResult: PHFetchResult<PHAsset>?
    private var pendingAssetRefreshAuthority: GalleryAssetRefreshAuthority?
    private var pendingAlbumRemovalWarning: GalleryAlbumRemovalWarningIntent?
    private var pendingAlbumOpenIntent: GalleryAlbumOpenIntent?
    @Published private var albumIndexingMessage: String?
    @Published private var assetLoadingMessage: String?
    private var visibleIndexes = Set<Int>()
    private var preheatedRange: Range<Int>?
    private var deletionReviewAuthority = GalleryDeletionReviewAuthority()
    private lazy var imageManager = PHCachingImageManager()
    private var photoAccessEpoch = UUID()
    private var virtualLibrarySubscription: AnyCancellable?
    private var currentFilesystemRecords: [GalleryFilesystemMediaRecord] = []
    private var filesystemThumbnailPrefetchTasks: [String: Task<Void, Never>] = [:]
    private var filesystemThumbnailPrefetchGeneration = 0
    private var filesystemAlbumSummaries: [UUID: (total: Int, photos: Int, videos: Int, latest: Date?)] = [:]
    private var folderSnapshots: [UUID: [GalleryFilesystemMediaRecord]] = [:]
    private var reconciliation: Task<Void, Never>?
    private var binFileCount = 0
    private var filesystemShuffleSeed = UUID()
    private var filesystemRemoveSubscription: AnyCancellable?
    private var filesystemChangeSubscription: AnyCancellable?
    private var deleteQueueSubscription: AnyCancellable?
    private var queuedDeleteCommitSubscription: AnyCancellable?
    /// Maps compact grid positions to the frozen media snapshot while deletes are pending.
    private var pendingDisplayIndex = GalleryPlaylistIndex(originalCount: 0)
    private var pendingDisplayIndexDirty = true
    private var committedNativeRemovals = IndexSet()
    /// Successful Photos deletes stay masked until a refreshed fetch reflects the change.
    private var committedPhotoDeletes: [String: GalleryDeleteRequest] = [:]
    private var committedPhotoAssets: [String: PHAsset] = [:]
    private var nativeAssetCount: Int { assetDisplayOrder?.count ?? assetFetchResult?.count ?? 0 }
    private var virtualAssetCounts: [GalleryVirtualScope: Int] = [:]
    private var virtualPhotoCounts: [GalleryVirtualScope: Int] = [:]
    private var virtualVideoCounts: [GalleryVirtualScope: Int] = [:]
    private var cachedSearchNamesByID: [String: String] = [:]
    private var cachedSearchRecords: [GalleryNamedAssetIndex]?
    private var cachedSearchSignature: String?
    @Published private(set) var isIndexingMediaSearch = false
    private var customAlbumOrder: [String] = []
    private var randomAlbumOrder: [String] = []

    #if canImport(UIKit) || canImport(AppKit)
        private let thumbnailCache: NSCache<NSString, GalleryPlatformImage> = {
            let cache = NSCache<NSString, GalleryPlatformImage>()
            cache.countLimit = 600
            cache.totalCostLimit = 64 * 1024 * 1024
            return cache
        }()
    #endif

    private let observesPhotoLibrary: Bool

    override convenience init() {
        self.init(observesPhotoLibrary: true)
    }

    /// Capture hosts can render presentation components without touching PhotoKit.
    init(observesPhotoLibrary: Bool) {
        self.observesPhotoLibrary = observesPhotoLibrary
        super.init()
        assetSortMode = GalleryAssetSortMode(
            rawValue: UserDefaults.standard.string(forKey: Self.assetSortModeDefaultsKey) ?? ""
        ) ?? .photosOrder
        mediaFilter = GalleryMediaFilter(
            rawValue: UserDefaults.standard.string(forKey: Self.mediaFilterDefaultsKey) ?? ""
        ) ?? .all
        albumSortMode = GalleryAlbumSortMode(
            rawValue: UserDefaults.standard.string(forKey: Self.albumSortModeDefaultsKey) ?? ""
        ) ?? .name
        customAlbumOrder = UserDefaults.standard.stringArray(forKey: Self.albumCustomOrderDefaultsKey) ?? []
        randomAlbumOrder = UserDefaults.standard.stringArray(forKey: Self.albumRandomOrderDefaultsKey) ?? []
        if UserDefaults.standard.object(forKey: Self.nameSortAscendingDefaultsKey) != nil {
            nameSortAscending = UserDefaults.standard.bool(forKey: Self.nameSortAscendingDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.dateSortAscendingDefaultsKey) != nil {
            dateSortAscending = UserDefaults.standard.bool(forKey: Self.dateSortAscendingDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.sizeSortAscendingDefaultsKey) != nil {
            sizeSortAscending = UserDefaults.standard.bool(forKey: Self.sizeSortAscendingDefaultsKey)
        }
        guard observesPhotoLibrary else { return }
        deleteQueueSubscription = GalleryDeleteQueue.shared.$pendingCount.sink { [weak self] _ in
            guard let self else { return }
            if !self.selectedIndexes.isEmpty { self.clearSelection(silent: true) }
            self.pendingDisplayIndexDirty = true
            self.objectWillChange.send()
        }
        queuedDeleteCommitSubscription = NotificationCenter.default.publisher(for: .galleryQueuedPhotoDeleteCommitted)
            .sink { [weak self] notification in
                guard let self, let request = notification.userInfo?["request"] as? GalleryDeleteRequest,
                      self.requestAffectsCurrentGrid(request),
                      case .photos(let id, _) = request.target,
                      let asset = GalleryDeleteQueue.shared.pendingPhotoAssets[id],
                      let fetch = self.assetFetchResult,
                      self.assetFetchAlbumID == self.selectedAlbum?.id else { return }
                let source = fetch.index(of: asset)
                guard source != NSNotFound,
                      self.assetDisplayOrder?.contains(source) ?? true else { return }
                self.committedPhotoDeletes[id] = request
                self.committedPhotoAssets[id] = asset
                self.pendingDisplayIndexDirty = true
                self.objectWillChange.send()
            }
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        PHPhotoLibrary.shared().register(self)
        filesystemRemoveSubscription = NotificationCenter.default.publisher(for: .galleryFilesystemDidRemoveItems)
            .sink { [weak self] notification in
                guard let self, let ids = notification.userInfo?["sourceIdentifierSet"] as? Set<String> else { return }
                // A sibling window may be showing Albums or a different alias.
                for id in Array(self.folderSnapshots.keys) {
                    guard self.folderSnapshots[id]?.contains(where: { ids.contains($0.id) }) == true else { continue }
                    self.folderSnapshots[id]?.removeAll { ids.contains($0.id) }
                    self.filesystemAlbumSummaries[id] = self.filesystemSummary(self.folderSnapshots[id] ?? [])
                    self.objectWillChange.send()
                }
                guard self.currentFilesystemRecords.contains(where: { ids.contains($0.id) }) else { return }
                let (records, order) = GalleryUnifiedOrder.removing(ids, from: self.currentFilesystemRecords,
                    order: self.assetDisplayOrder ?? [])
                self.setCurrentFilesystemRecords(records)
                self.assetDisplayOrder = order
                self.totalAssetCount = order.count
                self.visibleAssetCount = min(self.visibleAssetCount, self.totalAssetCount)
                self.clearSelection(silent: true)
            }
        filesystemChangeSubscription = NotificationCenter.default.publisher(for: .galleryFilesystemDidChange)
            .sink { [weak self] notification in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    await self?.loadAlbums(refreshSelectedAlbumAssets: true)
                }
            }
        virtualLibrarySubscription = GalleryVirtualLibraryIndex.shared.$revision
            .sink { [weak self] revision in
                guard let self else { return }
                self.virtualLibraryRevision = revision

                Task { @MainActor [weak self] in await self?.handleVirtualLibraryRevision() }
            }
    }

    deinit {
        if observesPhotoLibrary { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    #if DEBUG
    /// Presentation fixtures never fetch, mutate, or observe the Photos library.
    func configureCapturePresentation(section: GalleryLibrarySection, album: GalleryAlbum) {
        precondition(!observesPhotoLibrary)
        librarySection = section
        selectedAlbum = album
        totalAssetCount = album.assetCount
        visibleAssetCount = album.assetCount
    }
    #endif

    private func setCurrentFilesystemRecords(_ records: [GalleryFilesystemMediaRecord]) {
        cancelFilesystemThumbnailPrefetch()
        currentFilesystemRecords = records
        pendingDisplayIndexDirty = true
        viewerSnapshotID = UUID()
    }

    /// Freeze the selected Photos and folder items.
    func selectedMediaItems() throws -> [GalleryMediaItem] {
        let indexes = selectedIndexes.filter { $0 >= 0 && $0 < totalAssetCount }
        guard !indexes.isEmpty else { throw GalleryOperationError.noSelection }
        let items = indexes.compactMap { mediaItem(at: $0) }
        guard items.count == indexes.count else { throw GalleryOperationError.noSelection }
        return items
    }

    func inspectFilesystemFolder(_ url: URL) async throws -> GalleryFolderImport {
        try await GalleryFilesystemAlbumService.shared.inspectFolder(url)
    }

    func addFilesystemFolders(_ plan: GalleryFolderImport, selected: Set<String>, includeRoot: Bool) async throws {
        _ = try await GalleryFilesystemAlbumService.shared.addFolders(plan, selected: selected, includeRoot: includeRoot)
        await loadAlbums(refreshSelectedAlbumAssets: false)
    }

    func relinkFilesystemAlbum(_ album: GalleryAlbum, to url: URL) async throws {
        guard let filesystemAlbum = album.filesystemAlbum else { return }
        try await GalleryFilesystemAlbumService.shared.relink(filesystemAlbum.id, to: url)
        forgetFolderSnapshot(filesystemAlbum.id)
        NotificationCenter.default.post(name: .galleryAlbumWasDeleted, object: nil, userInfo: ["albumID": album.id])
        await loadAlbums(refreshSelectedAlbumAssets: false)
        if selectedAlbum?.id == album.id, let refreshed = albums.first(where: { $0.id == album.id }) {
            await openAlbum(refreshed)
        }
    }

    func removeFilesystemAlbum(_ album: GalleryAlbum) async throws {
        guard let filesystemAlbum = album.filesystemAlbum, !filesystemAlbum.isBuiltInPreCooked else { return }
        try await GalleryFilesystemAlbumService.shared.removeAlbum(filesystemAlbum.id)
        forgetFolderSnapshot(filesystemAlbum.id)
        NotificationCenter.default.post(name: .galleryAlbumWasDeleted, object: nil, userInfo: ["albumID": album.id])
        if selectedAlbum?.id == album.id { closeAlbum() }
        await loadAlbums(refreshSelectedAlbumAssets: false)
    }

    func refreshFilesystemAlbum(_ album: GalleryAlbum) async {
        guard let filesystemAlbum = album.filesystemAlbum else { return }
        do {
            let records = try await GalleryFilesystemAlbumService.shared.records(in: filesystemAlbum.id)
            try Task.checkCancellation()
            guard albums.contains(where: { $0.filesystemAlbum?.id == filesystemAlbum.id &&
                $0.filesystemAlbum?.bookmarkData == filesystemAlbum.bookmarkData &&
                $0.filesystemAlbum?.relativeSubpath == filesystemAlbum.relativeSubpath }) else { return }
            let previous = folderSnapshots[filesystemAlbum.id] ?? []
            let changed = previous.count != records.count || !zip(previous, records).allSatisfy {
                $0.id == $1.id && $0.modificationDate == $1.modificationDate && $0.fileSize == $1.fileSize
                    && $0.fileIdentity == $1.fileIdentity
            }
            folderSnapshots[filesystemAlbum.id] = records
            guard changed else { return }
            let removed = Set(previous.map(\.id)).subtracting(records.map(\.id))
            if !removed.isEmpty {
                NotificationCenter.default.post(name: .galleryFilesystemDidRemoveItems, object: nil,
                    userInfo: ["sourceIdentifierSet": removed])
            }
            filesystemAlbumSummaries[filesystemAlbum.id] = filesystemSummary(records)
            if let index = albums.firstIndex(where: { $0.id == album.id }) {
                let summary = filesystemAlbumSummaries[filesystemAlbum.id]!
                let updated = GalleryAlbum(id: album.id, title: album.title, assetCount: summary.total,
                    collection: nil, coverAsset: nil, photoCount: summary.photos, videoCount: summary.videos,
                    latestModificationDate: summary.latest, filesystemAlbum: filesystemAlbum)
                albums[index] = updated
                if selectedAlbum?.id == album.id { selectedAlbum = updated }
            }
            if selectedAlbum?.id == album.id || selectedAlbum?.virtualScope == .photos {
                await refreshCurrentAlbum(keepingSelection: true, showSortingProgress: false)
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            forgetFolderSnapshot(filesystemAlbum.id)
            errorMessage = error.localizedDescription
        }
    }

    func importSharpScene(_ url: URL) async throws {
        _ = try await GalleryFilesystemAlbumService.shared.importScene(url)
        await loadAlbums(refreshSelectedAlbumAssets: false)
        if let album = albums.first(where: { $0.filesystemAlbum?.isBuiltInPreCooked == true }) {
            await openAlbum(album)
        }
    }

    func deleteFilesystemItems(_ records: [GalleryFilesystemMediaRecord]) async throws {
        guard !records.isEmpty else { return }
        var removed = Set<String>()
        var failures: [String] = []
        for record in records {
            do {
                try await GalleryFilesystemAlbumService.shared.delete(record)
                removed.insert(record.id)
            } catch {
                failures.append("\(record.filename): \(error.localizedDescription)")
            }
        }
        guard !removed.isEmpty else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: failures.joined(separator: "\n")])
        }
        NotificationCenter.default.post(name: .galleryFilesystemDidRemoveItems,
            object: nil, userInfo: ["sourceIdentifierSet": removed])
        NotificationCenter.default.post(name: .galleryFilesystemDidChange, object: nil)
        if failures.isEmpty {
            showToast(.success, "Moved to Recycle Bin · \(removed.count) file\(removed.count == 1 ? "" : "s")")
        } else {
            errorMessage = failures.joined(separator: "\n")
        }
    }

    private func loadFilesystemAlbums() async throws -> [GalleryAlbum] {
        let stored = try await GalleryFilesystemAlbumService.shared.albums()
        reconciliation?.cancel()
        let available = Set(stored.filter(\.isAvailable).map(\.id))
        for id in Array(folderSnapshots.keys) where !available.contains(id) {
            forgetFolderSnapshot(id)
        }
        var result: [GalleryAlbum] = []
        for album in stored {
            if album.isAvailable {
                let cached = await GalleryFilesystemAlbumService.shared.cachedRecords(in: album.id)
                folderSnapshots[album.id] = cached
                filesystemAlbumSummaries[album.id] = filesystemSummary(cached)
            }
            let summary = album.isAvailable ? filesystemAlbumSummaries[album.id] : nil
            let photos = summary?.photos ?? 0
            let videos = summary?.videos ?? 0
            result.append(GalleryAlbum(id: "filesystem.album.\(album.id.uuidString)", title: album.name,
                assetCount: summary?.total ?? 0, collection: nil, coverAsset: nil, photoCount: photos,
                videoCount: videos, latestModificationDate: summary?.latest,
                filesystemAlbum: album))
        }
        return result
    }

    func folderCover(for id: UUID) -> GalleryFilesystemMediaRecord? {
        folderSnapshots[id]?.first { mediaFilter == .all || (mediaFilter == .videos) == ($0.mediaKind == .video) }
    }

    private func forgetFolderSnapshot(_ id: UUID) {
        Task.detached(priority: .utility) { GalleryFilesystemThumbnailCache.invalidate(albumID: id) }
        let stale = Set((folderSnapshots.removeValue(forKey: id) ?? []).map(\.id))
        filesystemAlbumSummaries[id] = nil
        if !stale.isEmpty {
            NotificationCenter.default.post(name: .galleryFilesystemDidRemoveItems, object: nil,
                userInfo: ["sourceIdentifierSet": stale])
        }
    }

    private func reconcileFolders() {
        reconciliation?.cancel()
        let folders = albums.filter { $0.filesystemAlbum?.isAvailable == true }
        reconciliation = Task(priority: .utility) { [weak self] in
            for album in folders {
                guard !Task.isCancelled else { return }
                await self?.refreshFilesystemAlbum(album)
            }
        }
    }

    private func filesystemSummary(_ records: [GalleryFilesystemMediaRecord]) -> (total: Int, photos: Int, videos: Int, latest: Date?) {
        let videos = records.count { $0.mediaKind == .video }
        return (records.count, records.count - videos, videos, records.lazy.map(\.modificationDate).max())
    }

    func canDeleteAlbum(_ album: GalleryAlbum) -> Bool {
        album.filesystemAlbum == nil && album.virtualScope == nil && !isRecycleBin(album: album)
            && album.collection?.canPerform(.delete) == true
    }

    var hasPhotoAccess: Bool {
        authorizationStatus == .authorized || authorizationStatus == .limited
    }

    var loadingMessage: String? {
        if isLoadingAlbum {
            return assetLoadingMessage
        }
        if isLoadingAlbums {
            return albumIndexingMessage
        }
        return assetLoadingMessage ?? albumIndexingMessage
    }

    var isSelectionMode: Bool {
        !selectedIndexes.isEmpty
    }

    var selectedCount: Int {
        selectedIndexes.count
    }

    /// Translate a compact grid position to its frozen snapshot position. Viewer
    /// snapshots stay stable while pending items are hidden in the grid.
    func viewerIndex(forDisplayIndex displayIndex: Int) -> Int? {
        rebuildPendingDisplayIndexIfNeeded()
        return pendingDisplayIndex.index(at: displayIndex)
    }

    // Map pending changes to display positions so the grid hides the right items.
    private func rebuildPendingDisplayIndexIfNeeded() {
        guard pendingDisplayIndexDirty else { return }
        var index = GalleryPlaylistIndex(originalCount: backingTotalAssetCount)
        var committed = IndexSet()
        let queue = GalleryDeleteQueue.shared
        var photoRequests: [String: GalleryDeleteRequest] = [:]
        for request in queue.pendingRequests {
            guard case .photos(let id, _) = request.target else { continue }
            photoRequests[id] = request
        }
        let committedRequests = committedPhotoDeletes.filter { requestAffectsCurrentGrid($0.value) }
        let shouldMapPhotos = !photoRequests.isEmpty || !committedRequests.isEmpty

        // Resolve Photos IDs against the current fetch before translating their display positions.
        if let fetch = assetFetchResult, assetFetchAlbumID == selectedAlbum?.id {
            let nativeDisplayBySource: [Int: Int]? = {
                guard shouldMapPhotos, let order = assetDisplayOrder else { return nil }
                return Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
            }()
            for (id, _) in photoRequests {
                guard let asset = queue.pendingPhotoAssets[id] else { continue }
                // While in flight, mask the exact captured item in every matching
                // grid. Once committed, retain only the source-scope behavior.
                let sourceIndex = fetch.index(of: asset)
                guard sourceIndex != NSNotFound else { continue }
                let displayIndex = nativeDisplayBySource?[sourceIndex] ?? (assetDisplayOrder == nil ? sourceIndex : nil)
                if let displayIndex, displayIndex >= 0, displayIndex < nativeAssetCount {
                    index.remove(IndexSet(integer: displayIndex))
                }
            }
            // Save only committed positions; pending deletes need rollback tracking in the viewer.
            for id in committedRequests.keys {
                guard let asset = committedPhotoAssets[id] else { continue }
                let sourceIndex = fetch.index(of: asset)
                if sourceIndex == NSNotFound { continue }
                let displayIndex = nativeDisplayBySource?[sourceIndex] ?? (assetDisplayOrder == nil ? sourceIndex : nil)
                if let displayIndex, displayIndex >= 0, displayIndex < nativeAssetCount {
                    index.remove(IndexSet(integer: displayIndex))
                    committed.insert(displayIndex)
                }
            }
        }

        committedNativeRemovals = committed

        pendingDisplayIndex = index
        pendingDisplayIndexDirty = false
    }

    private func requestAffectsCurrentGrid(_ request: GalleryDeleteRequest) -> Bool {
        guard let album = selectedAlbum, case .photos(_, let sourceAlbumID) = request.target else { return false }
        if request.action == .permanent { return true }
        switch request.action {
        case .moveToPhotos, .removeFromAlbum:
            return album.id == sourceAlbumID || (sourceAlbumID == nil && album.virtualScope == .unfiled)
        default:
            return album.id == sourceAlbumID || album.virtualScope == .photos || album.virtualScope == .unfiled
        }
    }

    var browsableAlbums: [GalleryAlbum] { albums }

    var visibleAlbums: [GalleryAlbum] {
        let realAlbums = browsableAlbums.filter { $0.virtualScope == nil }
        let visible = realAlbums
            .filter { !isRecycleBin(album: $0) && !isAlbumHidden($0) }
            .map(displayCount(for:))
        let unfiled = virtualAlbum(for: .unfiled)
        return sortedAlbums(visible + (hasPhotoAccess ? [displayCount(for: unfiled)] : []))
    }

    var hiddenAlbums: [GalleryAlbum] {
        browsableAlbums.filter { !isRecycleBin(album: $0) && $0.virtualScope == nil && isAlbumHidden($0) }
    }

    var hiddenAlbumIDs: Set<String> {
        visibilityPreferences.hiddenAlbumIDs
    }

    var autoHideEmptyAlbums: Bool {
        visibilityPreferences.autoHideEmptyAlbums
    }

    func isAlbumHidden(_ album: GalleryAlbum) -> Bool {
        guard album.filesystemAlbum == nil, album.virtualScope == nil else { return false }
        return visibilityPreferences.isHidden(albumID: album.id, assetCount: album.assetCount)
    }

    func isRecycleBin(album: GalleryAlbum) -> Bool {
        album.virtualScope == .recycleBin || GalleryRecycleBin.isRecycleBin(album)
    }

    private func displayCount(for album: GalleryAlbum) -> GalleryAlbum {
        if album.filesystemAlbum != nil {
            let summary = filesystemAlbumSummaries[album.filesystemAlbum!.id]
            let photos = summary?.photos ?? 0
            let videos = summary?.videos ?? 0
            let count = switch mediaFilter {
            case .all: summary?.total ?? 0
            case .photos: photos
            case .videos: videos
            }
            return GalleryAlbum(id: album.id, title: album.title, assetCount: count, collection: nil,
                coverAsset: nil, virtualScope: nil, photoCount: photos, videoCount: videos,
                latestModificationDate: summary?.latest, filesystemAlbum: album.filesystemAlbum)
        }
        let count: Int
        switch mediaFilter {
        case .all: count = album.assetCount
        case .photos: count = album.photoCount
        case .videos: count = album.videoCount
        }
        return GalleryAlbum(
            id: album.id,
            title: album.title,
            assetCount: count,
            collection: album.collection,
            coverAsset: album.coverAsset,
            virtualScope: album.virtualScope,
            photoCount: album.photoCount,
            videoCount: album.videoCount,
            latestModificationDate: album.latestModificationDate,
            filesystemAlbum: album.filesystemAlbum
        )
    }

    func setMediaFilter(_ filter: GalleryMediaFilter) async {
        guard mediaFilter != filter else { return }
        mediaFilter = filter
        UserDefaults.standard.set(filter.rawValue, forKey: Self.mediaFilterDefaultsKey)
        guard selectedAlbum != nil else { return }
        await refreshCurrentAlbum(keepingSelection: false, showSortingProgress: true)
    }

    func setMediaSearchQuery(_ query: String) async {
        guard !Task.isCancelled else { return }
        let changed = mediaSearchQuery != query
        mediaSearchQuery = query
        guard changed else { return }
        guard selectedAlbum != nil else { return }
        clearSelection(silent: true)
        await refreshCurrentAlbum(keepingSelection: false, showSortingProgress: false)
    }

    func setAlbumSortMode(_ mode: GalleryAlbumSortMode) {
        guard albumSortMode != mode || mode == .random else { return }
        albumSortMode = mode
        if mode == .random {
            randomAlbumOrder = (albums.filter { !isRecycleBin(album: $0) } + [virtualAlbum(for: .unfiled)])
                .map(\.id).shuffled()
            UserDefaults.standard.set(randomAlbumOrder, forKey: Self.albumRandomOrderDefaultsKey)
        }
        UserDefaults.standard.set(mode.rawValue, forKey: Self.albumSortModeDefaultsKey)
        albums = sortedAlbums(albums)
    }

    func reorderAlbum(movingID: String, beforeID: String?) {
        var order = customAlbumOrder
        let knownIDs = Set(albums.filter { !isRecycleBin(album: $0) }.map(\.id) + [GalleryVirtualScope.unfiled.virtualID])
        order = order.filter(knownIDs.contains)
        let fallbackOrder = sortedAlbums(albums.filter { !isRecycleBin(album: $0) } + [virtualAlbum(for: .unfiled)])
        var orderedIDs = Set(order)
        for album in fallbackOrder where orderedIDs.insert(album.id).inserted { order.append(album.id) }
        guard let sourceIndex = order.firstIndex(of: movingID) else { return }
        order.remove(at: sourceIndex)
        let destinationIndex = beforeID.flatMap { order.firstIndex(of: $0) } ?? order.endIndex
        order.insert(movingID, at: destinationIndex)
        customAlbumOrder = order
        albumSortMode = .custom
        UserDefaults.standard.set(order, forKey: Self.albumCustomOrderDefaultsKey)
        UserDefaults.standard.set(albumSortMode.rawValue, forKey: Self.albumSortModeDefaultsKey)
        albums = sortedAlbums(albums)
    }

    private func invalidateMediaSearchCache() {
        cachedSearchRecords = nil
        cachedSearchSignature = nil
        cachedSearchNamesByID.removeAll(keepingCapacity: true)
        isIndexingMediaSearch = false
    }

    func openLibrarySection(_ section: GalleryLibrarySection) async {
        if section == .albums {
            closeAlbum()
            librarySection = section
            return
        }

        if section == .recycleBin && hasPhotoAccess {
            let bin = GalleryRecycleBin.existingCollection().map { collection in
                albums.first(where: { $0.id == collection.localIdentifier }) ?? makeAlbum(from: collection)
            }
            if let bin {
                await openAlbum(bin)
                return
            }
        }

        let scope: GalleryVirtualScope = switch section {
        case .albums: .photos // Handled above.
        case .photos: .photos
        case .unfiled: .unfiled
        case .recycleBin: .recycleBin
        }
        let selectionGeneration = albumSelectionGeneration
        let snapshot = await GalleryVirtualLibraryIndex.shared.snapshot(for: scope, mediaFilter: scopeMediaFilter)
        guard albumSelectionGeneration == selectionGeneration else { return }
        virtualAssetCounts[scope] = snapshot.photoCount + snapshot.videoCount
        virtualPhotoCounts[scope] = snapshot.photoCount
        virtualVideoCounts[scope] = snapshot.videoCount
        await openAlbum(makeVirtualAlbum(scope: scope, snapshot: snapshot))
    }

    private var scopeMediaFilter: GalleryVirtualMediaFilter {
        switch mediaFilter {
        case .all: .all
        case .photos: .photos
        case .videos: .videos
        }
    }

    private func virtualAlbum(for scope: GalleryVirtualScope) -> GalleryAlbum {
        GalleryAlbum(
            id: scope.virtualID,
            title: scope.title,
            assetCount: virtualAssetCounts[scope] ?? 0,
            collection: nil,
            coverAsset: nil,
            virtualScope: scope,
            photoCount: virtualPhotoCounts[scope] ?? 0,
            videoCount: virtualVideoCounts[scope] ?? 0
        )
    }

    private func makeVirtualAlbum(
        scope: GalleryVirtualScope,
        snapshot: GalleryVirtualLibrarySnapshot
    ) -> GalleryAlbum {
        let cover = snapshot.displayOrder.first.flatMap { index -> PHAsset? in
            guard index >= 0, index < snapshot.fetch.count else { return nil }
            return snapshot.fetch.object(at: index)
        }
        virtualAssetCounts[scope] = snapshot.photoCount + snapshot.videoCount
        virtualPhotoCounts[scope] = snapshot.photoCount
        virtualVideoCounts[scope] = snapshot.videoCount
        return GalleryAlbum(
            id: scope.virtualID,
            title: scope.title,
            assetCount: snapshot.photoCount + snapshot.videoCount,
            collection: nil,
            coverAsset: cover,
            virtualScope: scope,
            photoCount: snapshot.photoCount,
            videoCount: snapshot.videoCount
        )
    }

    private func warmVirtualLibraryIndex() async {
        let index = GalleryVirtualLibraryIndex.shared
        for scope in [GalleryVirtualScope.photos, .unfiled, .recycleBin] {
            let snapshot = await index.snapshot(for: scope)
            virtualAssetCounts[scope] = snapshot.photoCount + snapshot.videoCount
            virtualPhotoCounts[scope] = snapshot.photoCount
            virtualVideoCounts[scope] = snapshot.videoCount
        }
    }

    private func handleVirtualLibraryRevision() async {
        guard hasPhotoAccess else { return }
        await warmVirtualLibraryIndex()
        guard let selectedAlbum, let scope = selectedAlbum.virtualScope else { return }
        let snapshot = await GalleryVirtualLibraryIndex.shared.snapshot(for: scope, mediaFilter: scopeMediaFilter)
        self.selectedAlbum = makeVirtualAlbum(scope: scope, snapshot: snapshot)
        invalidateMediaSearchCache()
        await refreshCurrentAlbum(keepingSelection: false, showSortingProgress: false)
    }

    func setAutoHideEmptyAlbums(_ enabled: Bool) {
        visibilityPreferences.setAutoHideEmptyAlbums(enabled)
    }

    var assetSortAscending: Bool {
        switch assetSortMode {
        case .name:
            return nameSortAscending
        case .date:
            return dateSortAscending
        case .size:
            return sizeSortAscending
        case .photosOrder, .random:
            return true
        }
    }

    var supportsAssetSortDirection: Bool {
        assetSortMode == .name || assetSortMode == .date || assetSortMode == .size
    }

    var availableAssetSortModes: [GalleryAssetSortMode] {
        selectedAlbum?.filesystemAlbum == nil ? GalleryAssetSortMode.allCases.filter { $0 != .size } : GalleryAssetSortMode.allCases
    }

    func hideAlbums(withIDs albumIDs: Set<String>) {
        let availableIDs = Set(albums.filter { !isRecycleBin(album: $0) }.map(\.id))
        let idsToHide = albumIDs.intersection(availableIDs)
        guard !idsToHide.isEmpty else { return }

        visibilityPreferences.hide(idsToHide)
        let albumWord = idsToHide.count == 1 ? "album" : "albums"
        showToast(.success, "Hidden \(idsToHide.count) \(albumWord)")
    }

    func unhideAlbums(withIDs albumIDs: Set<String>) {
        let idsToUnhide = albumIDs.intersection(Set(hiddenAlbums.map(\.id)))
        guard !idsToUnhide.isEmpty else { return }

        visibilityPreferences.unhide(idsToUnhide)
        let albumWord = idsToUnhide.count == 1 ? "album" : "albums"
        showToast(.success, "Restored \(idsToUnhide.count) \(albumWord)")
    }

    func setAssetSortMode(_ mode: GalleryAssetSortMode) async {
        guard mode != .size || selectedAlbum?.filesystemAlbum != nil else { return }
        guard mode != assetSortMode else {
            if mode == .random { reshuffleAssets() }
            return
        }

        assetSortMode = mode
        persistAssetSortPreferences()
        guard selectedAlbum != nil else { return }
        await refreshCurrentAlbum(keepingSelection: false, showSortingProgress: true)
    }

    func toggleAssetSortDirection() async {
        switch assetSortMode {
        case .name:
            nameSortAscending.toggle()
        case .date:
            dateSortAscending.toggle()
        case .size:
            sizeSortAscending.toggle()
        case .photosOrder, .random:
            return
        }

        persistAssetSortPreferences()
        guard selectedAlbum != nil else { return }
        await refreshCurrentAlbum(keepingSelection: false, showSortingProgress: true)
    }

    func reshuffleAssets() {
        guard assetSortMode == .random, assetFetchResult != nil, let assetDisplayOrder else { return }

        self.assetDisplayOrder = assetDisplayOrder.shuffled()
        filesystemShuffleSeed = UUID()
        clearSelection(silent: true)
        resetImagePreheating()
        selectionFeedbackSignal += 1
        showToast(.info, "Random order reshuffled")
    }

    /// Recheck after returning from Settings; don't keep media after Photos access changes.
    func refreshPhotoAuthorization() async {
        let previous = authorizationStatus
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard previous != current else { return }
        authorizationStatus = current
        await loadAlbums(refreshSelectedAlbumAssets: true)
    }

    private func clearPreviousPhotoAccess() {
        // An authorized-to-limited transition may revoke only some assets, so
        // drop the old fetch before fetching the newly permitted library.
        NotificationCenter.default.post(name: .galleryPhotosAccessDidRevoke, object: nil)
        GalleryVirtualLibraryIndex.shared.resetForAuthorizationChange()
        GalleryViewerStore.shared.revokePhotoAccess()
        invalidateAlbumLoad()
        assetLoadGeneration = UUID()
        albumSelectionGeneration = UUID()
        clearInFlightAssetFetch()
        resetImagePreheating()
        #if canImport(UIKit) || canImport(AppKit)
        thumbnailCache.removeAllObjects()
        #endif
        invalidateMediaSearchCache()
        let previousAlbum = selectedAlbum
        let filesystemAlbums = albums.filter { $0.filesystemAlbum != nil }
        albums = filesystemAlbums
        assetFetchResult = nil
        assetDisplayOrder = nil
        assetScopeIndexes = nil
        assetFetchAlbumID = nil
        clearSelection(silent: true)
        totalAssetCount = 0
        visibleAssetCount = 0
        isLoadingAlbum = false
        isSortingAssets = false
        pendingAlbumOpenIntent = nil
        pendingAssetRefreshAuthority = nil
        pendingAlbumRemovalWarning = nil
        if let album = previousAlbum, album.filesystemAlbum != nil,
           let current = filesystemAlbums.first(where: { $0.id == album.id }) {
            selectedAlbum = current
            assetFetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [], options: nil)
            assetFetchAlbumID = album.id
            assetDisplayOrder = currentFilesystemRecords.indices.map { ~$0 }
            totalAssetCount = currentFilesystemRecords.count
            visibleAssetCount = GalleryPagingPolicy.visibleCount(current: 0, total: totalAssetCount, resetsForNewAlbum: true)
        } else if let album = previousAlbum,
           album.virtualScope != nil {
            let title = album.title
            selectedAlbum = GalleryAlbum(id: album.id, title: title, assetCount: 0,
                collection: nil, coverAsset: nil, virtualScope: album.virtualScope,
                photoCount: 0, videoCount: 0)
            // An empty ID fetch does not enumerate the user's library.
            assetFetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [], options: nil)
            assetFetchAlbumID = album.id
            assetDisplayOrder = []
        } else {
            closeAlbum()
        }
    }

    func requestAuthorization() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorizationStatus = status
        if hasPhotoAccess {
            await loadAlbums()
        }
    }

    func loadAlbums(refreshSelectedAlbumAssets: Bool = true) async {
        let filesystemAlbums: [GalleryAlbum]
        do { filesystemAlbums = try await loadFilesystemAlbums() }
        catch {
            errorMessage = error.localizedDescription
            filesystemAlbums = albums.filter { $0.filesystemAlbum != nil }
        }
        guard hasPhotoAccess else {
            albums = sortedAlbums(filesystemAlbums)
            reconcileFolders()
            isLoadingAlbums = false
            albumIndexingMessage = nil
            if let selectedAlbum, let refreshed = albums.first(where: { $0.id == selectedAlbum.id }) {
                self.selectedAlbum = refreshed
                if refreshSelectedAlbumAssets {
                    await refreshCurrentAlbum(keepingSelection: true, showSortingProgress: false)
                }
            } else if selectedAlbum?.virtualScope != nil {
                if refreshSelectedAlbumAssets { await refreshCurrentAlbum(keepingSelection: true, showSortingProgress: false) }
            } else if selectedAlbum != nil {
                closeAlbum()
            }
            return
        }
        Task { @MainActor [weak self] in await self?.warmVirtualLibraryIndex() }

        let generation = UUID()
        albumLoadGeneration = generation
        inFlightAlbumFetchGeneration = nil
        inFlightAlbumFetchResult = nil
        isLoadingAlbums = true
        albumIndexingMessage = "Preparing albums..."
        loadedAlbumCount = 0
        totalAlbumCount = 0
        errorMessage = nil
        var didCommit = false
        defer {
            clearInFlightAlbumFetch(generation: generation)
            if albumLoadGeneration == generation && !didCommit {
                isLoadingAlbums = false
                albumIndexingMessage = nil
                loadedAlbumCount = 0
                totalAlbumCount = 0
            }
        }

        await Task.yield()
        guard isCurrentAlbumLoad(generation) else { return }

        let fetchResult = PHAssetCollection.fetchAssetCollections(
            with: .album,
            subtype: .albumRegular,
            options: nil
        )
        guard isCurrentAlbumLoad(generation) else { return }

        inFlightAlbumFetchGeneration = generation
        inFlightAlbumFetchResult = fetchResult
        var run = GalleryAlbumIndexingRun(generation: generation, total: fetchResult.count)
        totalAlbumCount = run.total

        var loadedAlbums: [GalleryAlbum] = []
        loadedAlbums.reserveCapacity(run.total)

        for index in 0..<run.total {
            guard isCurrentAlbumLoad(generation) else { return }

            let collection = fetchResult.object(at: index)
            loadedAlbums.append(makeAlbum(from: collection))

            if let progress = run.advance() {
                loadedAlbumCount = progress.processed
                albumIndexingMessage = "Indexed \(progress.processed) of \(progress.total) albums..."
                await Task.yield()
            }
        }

        let sortedSnapshot = sortedAlbums(loadedAlbums + filesystemAlbums)
        guard
            run.canCommit(
                currentGeneration: albumLoadGeneration,
                isCancelled: Task.isCancelled
            )
        else {
            return
        }

        let selectedAlbumID = selectedAlbum?.id
        var refreshedSelection = selectedAlbumID.flatMap { selectedID in
            sortedSnapshot.first { $0.id == selectedID }
        }
        if refreshedSelection == nil, let selectedScope = selectedAlbum?.virtualScope {
            let snapshot = await GalleryVirtualLibraryIndex.shared.snapshot(for: selectedScope)
            refreshedSelection = makeVirtualAlbum(scope: selectedScope, snapshot: snapshot)
        }
        let availableAlbumIDs = Set(sortedSnapshot.map(\.id)).union([
            GalleryVirtualScope.photos.virtualID,
            GalleryVirtualScope.unfiled.virtualID,
            GalleryVirtualScope.recycleBin.virtualID
        ])
        let commitActions = GalleryAlbumCommitActions(
            defaultAssetRefreshRequested: refreshSelectedAlbumAssets,
            pendingAssetRefresh: pendingAssetRefreshAuthority,
            removalWarning: pendingAlbumRemovalWarning,
            selectedAlbumID: selectedAlbumID,
            albumSelectionGeneration: albumSelectionGeneration,
            availableAlbumIDs: availableAlbumIDs
        )
        pendingAlbumRemovalWarning = nil

        albumFetchResult = fetchResult
        clearInFlightAlbumFetch(generation: generation)
        albums = sortedSnapshot
        reconcileFolders()
        loadedAlbumCount = run.total
        totalAlbumCount = run.total
        albumIndexingMessage = nil
        isLoadingAlbums = false
        didCommit = true

        if selectedAlbumID != nil {
            self.selectedAlbum = refreshedSelection
            if refreshedSelection == nil {
                closeAlbum()
                if commitActions.shouldWarnAboutRemoval {
                    showToast(.warning, "The album changed outside Gallery.")
                }
            } else if commitActions.shouldRefreshAssets {
                await refreshCurrentAlbum(keepingSelection: false, showSortingProgress: false)
            }
        }
    }

    func openAlbum(_ album: GalleryAlbum) async {
        pendingAssetRefreshAuthority = nil
        pendingAlbumRemovalWarning = nil
        albumSelectionGeneration = UUID()
        assetLoadGeneration = UUID()
        assetFetchResult = nil
        assetScopeIndexes = nil
        assetFetchAlbumID = nil
        clearInFlightAssetFetch()
        assetDisplayOrder = nil
        pendingDisplayIndexDirty = true
        setCurrentFilesystemRecords([])
        totalAssetCount = 0
        visibleAssetCount = 0
        isSortingAssets = false
        sortingMessage = nil
        selectedAlbum = album
        if album.filesystemAlbum == nil, assetSortMode == .size {
            assetSortMode = .photosOrder
            persistAssetSortPreferences()
        }
        if let scope = album.virtualScope {
            librarySection = switch scope {
            case .photos: .photos
            case .unfiled: .unfiled
            case .recycleBin: .recycleBin
            }
        } else if isRecycleBin(album: album) {
            librarySection = .recycleBin
        } else {
            librarySection = .albums
        }
        pendingAlbumOpenIntent = GalleryAlbumOpenIntent(
            id: UUID(),
            albumID: album.id,
            selectionGeneration: albumSelectionGeneration
        )
        isLoadingAlbum = true
        assetLoadingMessage = "Opening \(album.title)..."
        errorMessage = nil
        clearSelection(silent: true)
        resetImagePreheating()
        await Task.yield()

        await refreshCurrentAlbum(
            keepingSelection: false,
            showSortingProgress: false,
            resetPaging: true
        )
    }

    func closeAlbum() {
        pendingAssetRefreshAuthority = nil
        pendingAlbumRemovalWarning = nil
        pendingAlbumOpenIntent = nil
        albumSelectionGeneration = UUID()
        assetLoadGeneration = UUID()
        selectedAlbum = nil
        librarySection = .albums
        assetFetchResult = nil
        assetScopeIndexes = nil
        assetFetchAlbumID = nil
        clearInFlightAssetFetch()
        assetDisplayOrder = nil
        pendingDisplayIndexDirty = true
        setCurrentFilesystemRecords([])
        totalAssetCount = 0
        visibleAssetCount = 0
        isSortingAssets = false
        sortingMessage = nil
        isLoadingAlbum = false
        assetLoadingMessage = nil
        clearSelection(silent: true)
        resetImagePreheating()
    }

    #if os(visionOS)
    /// Keep the Photos fetch and copy-on-write sort order; opening is independent of album size.
    func viewerSnapshot() -> GalleryViewerSnapshot? {
        guard let album = selectedAlbum, let fetch = assetFetchResult,
              assetFetchAlbumID == album.id, !isLoadingAlbum, !isSortingAssets else { return nil }
        rebuildPendingDisplayIndexIfNeeded()
        return GalleryViewerSnapshot(id: viewerSnapshotID, album: album, fetch: fetch, displayOrder: assetDisplayOrder,
            committedNativeRemovals: committedNativeRemovals,
            filesystemRecords: currentFilesystemRecords)
    }
    #endif

    /// Drop committed overlays once the current Photos fetch no longer displays them.
    private func pruneCommittedPhotoDeletes(using fetch: PHFetchResult<PHAsset>) {
        guard !committedPhotoDeletes.isEmpty else { return }
        let visibleSources = assetDisplayOrder.map { Set($0) }
        let removed = committedPhotoDeletes.compactMap { id, request -> String? in
            guard requestAffectsCurrentGrid(request), let asset = committedPhotoAssets[id] else { return id }
            let source = fetch.index(of: asset)
            return source == NSNotFound || !(visibleSources?.contains(source) ?? true) ? id : nil
        }
        for id in removed {
            committedPhotoDeletes.removeValue(forKey: id)
            committedPhotoAssets.removeValue(forKey: id)
        }
    }

    func mediaItem(at index: Int) -> GalleryMediaItem? {
        guard let snapshotIndex = viewerIndex(forDisplayIndex: index), snapshotIndex < backingTotalAssetCount else { return nil }
        guard let source = assetDisplayOrder?[snapshotIndex], source < 0 else {
            return assetAtSnapshotIndex(snapshotIndex).map(GalleryMediaItem.photos)
        }
        let filesystemPosition = ~source
        guard currentFilesystemRecords.indices.contains(filesystemPosition) else { return nil }
        return .filesystem(currentFilesystemRecords[filesystemPosition])
    }

    func asset(at index: Int) -> PHAsset? {
        guard let snapshotIndex = viewerIndex(forDisplayIndex: index) else { return nil }
        return assetAtSnapshotIndex(snapshotIndex)
    }

    /// Resolve a snapshot position through its display order.
    private func assetAtSnapshotIndex(_ index: Int) -> PHAsset? {
        guard let assetFetchResult, index >= 0, index < nativeAssetCount else {
            return nil
        }

        let sourceIndex: Int
        if let assetDisplayOrder {
            guard assetDisplayOrder.indices.contains(index) else { return nil }
            sourceIndex = assetDisplayOrder[index]
        } else {
            sourceIndex = index
        }
        guard sourceIndex >= 0, sourceIndex < assetFetchResult.count else {
            return nil
        }
        let asset = assetFetchResult.object(at: sourceIndex)
        return asset
    }

    func loadMoreIfNeeded(appearingIndex: Int) {
        guard appearingIndex >= visibleAssetCount - 48, visibleAssetCount < totalAssetCount else {
            return
        }
        visibleAssetCount = min(totalAssetCount, visibleAssetCount + Self.pageSize)
    }

    func assetDidAppear(index: Int) {
        visibleIndexes.insert(index)
        updateImagePreheating()
        guard !currentFilesystemRecords.isEmpty, index >= 0, index < totalAssetCount else { return }
        for offset in [-4, -3, -2, -1, 1, 2, 3, 4] where filesystemThumbnailPrefetchTasks.count < 8 {
            let candidateIndex = index + offset
            guard let position = viewerIndex(forDisplayIndex: candidateIndex),
                  let source = assetDisplayOrder?[position], source < 0 else { continue }
            let record = currentFilesystemRecords[~source]
            let key = record.id
            guard filesystemThumbnailPrefetchTasks[key] == nil else { continue }
            let generation = filesystemThumbnailPrefetchGeneration
            filesystemThumbnailPrefetchTasks[key] = Task(priority: .utility) { [weak self] in
                do {
                    try await GalleryThumbnailGate.shared.acquire()
                    defer { GalleryThumbnailGate.shared.release() }
                    _ = try await GalleryFilesystemThumbnailCache.image(for: record)
                } catch { }
                guard let self, self.filesystemThumbnailPrefetchGeneration == generation else { return }
                self.filesystemThumbnailPrefetchTasks[key] = nil
            }
        }
    }

    private func cancelFilesystemThumbnailPrefetch() {
        filesystemThumbnailPrefetchGeneration += 1
        for task in filesystemThumbnailPrefetchTasks.values { task.cancel() }
        filesystemThumbnailPrefetchTasks.removeAll()
    }

    func assetDidDisappear(index: Int) {
        visibleIndexes.remove(index)
        updateImagePreheating()
    }

    func handleShortTap(index: Int) {
        guard index >= 0, index < totalAssetCount else { return }

        if selectedIndexes.contains(index) {
            selectedIndexes.remove(index)
            rangeSelectionEndpoints.removeAll { $0 == index }
            if rangeAnchorIndex == index {
                rangeAnchorIndex = nil
            }
        } else {
            selectedIndexes.insert(index)
            rangeSelectionEndpoints.append(index)
            rangeSelectionEndpoints = Array(rangeSelectionEndpoints.suffix(2))
        }
        selectionFeedbackSignal += 1

        if selectedIndexes.isEmpty {
            rangeAnchorIndex = nil
            showToast(.info, "Selection cleared")
        } else {
            showToast(.info, "\(selectedIndexes.count) selected")
        }
    }

    var canSelectBetween: Bool {
        rangeSelectionEndpoints.count == 2 && rangeSelectionEndpoints.allSatisfy {
            $0 >= 0 && $0 < totalAssetCount && selectedIndexes.contains($0)
        }
    }

    func selectBetweenEndpoints() {
        guard canSelectBetween else { return }
        insertSelectionRange(from: rangeSelectionEndpoints[0], to: rangeSelectionEndpoints[1])
        rangeSelectionEndpoints.removeAll()
        rangeAnchorIndex = nil
        selectionFeedbackSignal += 1
        showToast(.info, "Range selected. \(selectedCount) items selected")
    }

    func handleLongPinch(index: Int) {
        guard index >= 0, index < totalAssetCount else { return }
        rangeSelectionEndpoints.removeAll()

        if let anchor = rangeAnchorIndex {
            insertSelectionRange(from: anchor, to: index)
            rangeAnchorIndex = nil
            let itemWord = selectedIndexes.count == 1 ? "item" : "items"
            showToast(.info, "Range selected. \(selectedIndexes.count) \(itemWord) selected")
        } else {
            selectedIndexes.insert(index)
            rangeAnchorIndex = index
            showToast(.info, "Range start set at item \(index + 1). Long pinch the end item")
        }

        selectionFeedbackSignal += 1
    }

    func clearSelection(silent: Bool = false) {
        rangeSelectionEndpoints.removeAll()
        selectedIndexes.removeAll()
        rangeAnchorIndex = nil
        if !silent {
            selectionFeedbackSignal += 1
        }
    }

    /// Select every asset in the current PhotoKit result, including pages not yet displayed.
    func selectAllAssets() {
        guard totalAssetCount > 0, assetFetchResult != nil else { return }
        rangeSelectionEndpoints.removeAll()
        selectedIndexes = IndexSet(integersIn: 0..<totalAssetCount)
        rangeAnchorIndex = nil
        selectionFeedbackSignal += 1
        showToast(.info, "All \(totalAssetCount) items selected")
    }

    func renameAlbum(_ album: GalleryAlbum, to title: String) async {
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty else {
            showToast(.warning, "Enter an album name first.")
            return
        }
        guard let collection = album.collection, album.virtualScope == nil,
              collection.canPerform(.rename) else {
            handleOperationError(GalleryOperationError.albumNotRenamable(album.title), fallback: "Rename failed")
            return
        }
        guard newTitle != album.title else { return }

        do {
            try await runOperation(message: "Renaming \(album.title)...") {
                var staged = false
                try await PHPhotoLibrary.shared().performChanges {
                    guard let request = PHAssetCollectionChangeRequest(for: collection) else { return }
                    request.title = newTitle
                    staged = true
                }
                guard staged else { throw GalleryOperationError.changeRequestUnavailable }
            }

            let renamed = GalleryAlbum(
                id: album.id,
                title: newTitle,
                assetCount: album.assetCount,
                collection: PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album.id], options: nil).firstObject ?? collection,
                coverAsset: album.coverAsset,
                photoCount: album.photoCount,
                videoCount: album.videoCount,
                latestModificationDate: album.latestModificationDate
            )
            albums = sortedAlbums(albums.map { $0.id == album.id ? renamed : $0 })
            if selectedAlbum?.id == album.id { selectedAlbum = renamed }
            #if os(visionOS)
            GalleryViewerStore.shared.updateAlbumTitle(id: album.id, title: newTitle)
            #endif
            showToast(.success, "Renamed album to \(newTitle)")
        } catch {
            handleOperationError(error, fallback: "Rename failed")
        }
    }

    func moveSelection(to destinationAlbum: GalleryAlbum) async {
        guard let sourceAlbum = selectedAlbum else { return }
        guard destinationAlbum.id != sourceAlbum.id else {
            showToast(.warning, "Choose a different destination album.")
            return
        }

        do {
            let assets = try selectedAssets()
            guard let destination = destinationAlbum.collection,
                  destinationAlbum.virtualScope == nil,
                  destination.canPerform(.addContent) else {
                throw GalleryOperationError.destinationAlbumNotEditable(destinationAlbum.title)
            }
            let source = sourceAlbum.collection
            let sourceIsVirtual = sourceAlbum.virtualScope != nil
            guard sourceIsVirtual || source?.canPerform(.removeContent) == true else {
                throw GalleryOperationError.sourceAlbumNotEditable(sourceAlbum.title)
            }
            try await runOperation(message: "Moving \(assets.count) item\(assets.count == 1 ? "" : "s")...") {
                var didStageChange = false
                try await PHPhotoLibrary.shared().performChanges {
                    let sourceRequest = source.flatMap { PHAssetCollectionChangeRequest(for: $0) }
                    guard source == nil || sourceRequest != nil,
                          let destinationRequest = PHAssetCollectionChangeRequest(for: destination) else { return }
                    destinationRequest.addAssets(assets as NSFastEnumeration)
                    sourceRequest?.removeAssets(assets as NSFastEnumeration)
                    didStageChange = true
                }

                guard didStageChange else {
                    throw GalleryOperationError.changeRequestUnavailable
                }
                GalleryVirtualLibraryIndex.shared.applyLocalMembershipDelta(
                    assetIDs: Set(assets.map(\.localIdentifier)),
                    addedAlbumID: destination.localIdentifier,
                    removedAlbumID: sourceIsVirtual ? nil : source?.localIdentifier
                )
                #if os(visionOS)
                if !sourceIsVirtual { GalleryViewerStore.shared.removeFromAlbum(sourceAlbum.id, assets: assets) }
                GalleryViewerStore.shared.synchronizeVirtualMembershipAfterMutation(
                    assets: assets,
                    addedToAlbum: true,
                    recycling: GalleryRecycleBin.isRecycleBin(destinationAlbum),
                    removedFromSource: !sourceIsVirtual
                )
                #endif
            }
            GalleryMoveHistory.shared.recordSuccessfulMove(to: destinationAlbum.id)
            showToast(.success, "Moved \(assets.count) item\(assets.count == 1 ? "" : "s")")
        } catch {
            handleOperationError(error, fallback: "Move failed")
        }
    }

    func moveSelectionToNewAlbum(named albumName: String) async {
        let trimmedName = albumName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            showToast(.warning, "Name the new album first.")
            return
        }
        guard !GalleryRecycleBin.isRecycleBinTitle(trimmedName) else {
            showToast(.warning, "Recycle Bin is reserved. Choose another album name.")
            return
        }
        guard let sourceAlbum = selectedAlbum else { return }

        do {
            let assets = try selectedAssets()
            let source = sourceAlbum.collection
            let sourceIsVirtual = sourceAlbum.virtualScope != nil
            guard sourceIsVirtual || source?.canPerform(.removeContent) == true else {
                throw GalleryOperationError.sourceAlbumNotEditable(sourceAlbum.title)
            }
            var placeholderIdentifier: String?
            try await runOperation(message: "Creating \(trimmedName)...") {
                var didStageChange = false
                try await PHPhotoLibrary.shared().performChanges {
                    let sourceRequest = source.flatMap { PHAssetCollectionChangeRequest(for: $0) }
                    guard source == nil || sourceRequest != nil else { return }
                    let createRequest = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: trimmedName)
                    createRequest.addAssets(assets as NSFastEnumeration)
                    placeholderIdentifier = createRequest.placeholderForCreatedAssetCollection.localIdentifier
                    sourceRequest?.removeAssets(assets as NSFastEnumeration)
                    didStageChange = true
                }

                guard didStageChange, placeholderIdentifier != nil else {
                    throw GalleryOperationError.albumCreationFailed
                }
                GalleryVirtualLibraryIndex.shared.applyLocalMembershipDelta(
                    assetIDs: Set(assets.map(\.localIdentifier)),
                    addedAlbumID: placeholderIdentifier,
                    removedAlbumID: sourceIsVirtual ? nil : source?.localIdentifier
                )
                #if os(visionOS)
                if !sourceIsVirtual { GalleryViewerStore.shared.removeFromAlbum(sourceAlbum.id, assets: assets) }
                GalleryViewerStore.shared.synchronizeVirtualMembershipAfterMutation(
                    assets: assets, addedToAlbum: true, recycling: false, removedFromSource: !sourceIsVirtual
                )
                #endif
            }
            if let placeholderIdentifier {
                GalleryMoveHistory.shared.recordSuccessfulMove(to: placeholderIdentifier)
            }
            showToast(.success, "Moved \(assets.count) item\(assets.count == 1 ? "" : "s") to \(trimmedName)")
        } catch {
            handleOperationError(error, fallback: "Move failed")
        }
    }

    func removeSelectionFromCurrentAlbum() async {
        guard let selectedAlbum else {
            showToast(.warning, "Choose an album first.")
            return
        }
        guard !isRecycleBin(album: selectedAlbum) else {
            showToast(.warning, "Use Delete Permanently inside Recycle Bin.")
            return
        }
        _ = await recycleSelection()
    }

    /// Removes selected assets from the current real album while leaving them in Photos.
    func removeSelectionFromAlbum() async {
        guard let album = selectedAlbum, album.virtualScope == nil,
              let collection = album.collection else {
            showToast(.warning, "Choose a real album first.")
            return
        }
        do {
            let assets = try selectedAssets()
            guard collection.canPerform(.removeContent) else {
                throw GalleryOperationError.sourceAlbumNotEditable(album.title)
            }
            try await runOperation(message: "Removing \(assets.count) item\(assets.count == 1 ? "" : "s") from \(album.title)...") {
                var staged = false
                try await PHPhotoLibrary.shared().performChanges {
                    guard let request = PHAssetCollectionChangeRequest(for: collection) else { return }
                    request.removeAssets(assets as NSFastEnumeration)
                    staged = true
                }
                guard staged else { throw GalleryOperationError.changeRequestUnavailable }
                GalleryVirtualLibraryIndex.shared.applyLocalMembershipDelta(
                    assetIDs: Set(assets.map(\.localIdentifier)), removedAlbumID: collection.localIdentifier
                )
                #if os(visionOS)
                GalleryViewerStore.shared.removeFromAlbum(collection.localIdentifier, assets: assets)
                GalleryViewerStore.shared.synchronizeVirtualMembershipAfterMutation(
                    assets: assets, addedToAlbum: false,
                    recycling: false, removedFromSource: true
                )
                #endif
            }
        } catch {
            handleOperationError(error, fallback: "Remove failed")
        }
    }

    /// Moves the current selection to Recycle Bin, or returns a frozen deletion review in the bin.
    @discardableResult
    func recycleSelection() async -> GalleryDeletionPlan? {
        guard let sourceAlbum = selectedAlbum else { return nil }

        if isRecycleBin(album: sourceAlbum) {
            return prepareDeletionReview()
        }

        do {
            let items = try selectedMediaItems()
            let sourceID = sourceAlbum.virtualScope == nil ? sourceAlbum.id : nil
            clearSelection(silent: true)
            for item in items where item.photosAsset != nil {
                GalleryDeleteQueue.shared.enqueueRecycle(item: item, sourceAlbumID: sourceID)
            }
            try await deleteFilesystemItems(items.compactMap(\.filesystemRecord))
        } catch {
            handleOperationError(error, fallback: "Remove failed")
        }
        return nil
    }

    func restoreSelection() async {
        guard let album = selectedAlbum, isRecycleBin(album: album) else { return }
        do {
            let items = try selectedMediaItems()
            let photos = items.compactMap(\.photosAsset)
            let files = items.compactMap(\.filesystemRecord)
            if !photos.isEmpty {
                guard let collection = album.collection ?? GalleryRecycleBin.existingCollection(),
                      GalleryRecycleBin.isRecycleBinTitle(collection.localizedTitle),
                      collection.canPerform(.removeContent) else { throw GalleryOperationError.invalidDeletionSnapshot }
                let members = PHAsset.fetchAssets(in: collection, options: nil)
                guard photos.allSatisfy({ members.index(of: $0) != NSNotFound }) else {
                    throw GalleryOperationError.invalidDeletionSnapshot
                }
                var staged = false
                try await PHPhotoLibrary.shared().performChanges {
                    guard let request = PHAssetCollectionChangeRequest(for: collection) else { return }
                    request.removeAssets(photos as NSArray)
                    staged = true
                }
                guard staged else { throw GalleryOperationError.changeRequestUnavailable }
                GalleryVirtualLibraryIndex.shared.applyLocalMembershipDelta(
                    assetIDs: Set(photos.map(\.localIdentifier)), removedAlbumID: collection.localIdentifier)
                GalleryViewerStore.shared.removeFromAlbum(collection.localIdentifier, assets: photos)
            }
            await finishBinFiles(files, restoring: true)
            if selectedAlbum?.id == album.id {
                clearSelection(silent: true)
                await refreshCurrentAlbum(keepingSelection: false, showSortingProgress: false)
            }
        } catch {
            handleOperationError(error, fallback: "Restore failed")
        }
    }

    private func finishBinFiles(_ files: [GalleryFilesystemMediaRecord], restoring: Bool) async {
        guard !files.isEmpty else { return }
        var removed = Set<String>()
        var failures: [String] = []
        for file in files {
            do {
                if restoring { try await GalleryFilesystemAlbumService.shared.restore(file) }
                else { try await GalleryFilesystemAlbumService.shared.deletePermanently(file) }
                removed.insert(file.id)
            } catch {
                failures.append("\(file.filename): \(error.localizedDescription)")
            }
        }
        if !removed.isEmpty {
            NotificationCenter.default.post(name: .galleryFilesystemDidRemoveItems, object: nil,
                userInfo: ["sourceIdentifierSet": removed])
            NotificationCenter.default.post(name: .galleryFilesystemDidChange, object: nil)
        }
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }

    /// Empty Bin includes both stores, independent of grid filters.
    var canEmptyRecycleBin: Bool {
        guard let album = selectedAlbum, isRecycleBin(album: album) else { return false }
        return album.assetCount > 0 || binFileCount > 0
    }

    /// Freeze both stores before confirmation so later bin additions cannot be included.
    func prepareEntireRecycleBinDeletionReview() async -> GalleryDeletionPlan? {
        // Reject a changed album selection rather than issue a stale deletion plan.
        do {
            guard let selectedAlbum, isRecycleBin(album: selectedAlbum) else {
                throw GalleryOperationError.permanentDeleteOnlyInRecycleBin
            }
            let selectionGeneration = albumSelectionGeneration
            let collection = hasPhotoAccess ? (selectedAlbum.collection ?? GalleryRecycleBin.existingCollection()) : nil
            let files = try await GalleryFilesystemAlbumService.shared.binRecords()
            var candidates: [GalleryDeletionCandidate] = []
            if let collection {
                try requireCurrentFullPhotoAccessForDeletion(afterMutation: false)
                let fetch = PHAsset.fetchAssets(in: collection, options: nil)
                candidates.reserveCapacity(fetch.count)
                for i in 0..<fetch.count {
                    candidates.append(Self.deletionCandidate(for: fetch.object(at: i)))
                    if i.isMultiple(of: 512) { await Task.yield() }
                }
            }
            guard self.selectedAlbum?.id == selectedAlbum.id,
                  albumSelectionGeneration == selectionGeneration else {
                throw GalleryOperationError.deletionReviewExpired
            }
            guard let plan = GalleryDeletionPlan(candidates: candidates, sourceAlbumID: selectedAlbum.id, photosBinID: collection?.localIdentifier, files: files) else { return nil }
            deletionReviewAuthority.issue(plan)
            return plan
        } catch {
            deletionReviewAuthority.invalidate()
            handleOperationError(error, fallback: "Could not prepare deletion review")
            return nil
        }
    }

    /// Capture the selected Photos IDs and file records for confirmation.
    func prepareDeletionReview() -> GalleryDeletionPlan? {
        // Keep the review scoped to the current selection.
        do {
            guard let selectedAlbum, isRecycleBin(album: selectedAlbum) else {
                throw GalleryOperationError.permanentDeleteOnlyInRecycleBin
            }
            let items = try selectedMediaItems()
            let assets = items.compactMap { item -> PHAsset? in
                if case .photos(let asset) = item { return asset }; return nil
            }
            if !assets.isEmpty { try requireCurrentFullPhotoAccessForDeletion(afterMutation: false) }
            guard let plan = GalleryDeletionPlan(candidates: assets.map(Self.deletionCandidate(for:)),
                sourceAlbumID: selectedAlbum.id,
                photosBinID: assets.isEmpty ? nil : (selectedAlbum.collection ?? GalleryRecycleBin.existingCollection())?.localIdentifier,
                files: items.compactMap(\.filesystemRecord)) else {
                throw GalleryOperationError.invalidDeletionSnapshot
            }
            deletionReviewAuthority.issue(plan)
            return plan
        } catch {
            deletionReviewAuthority.invalidate()
            handleOperationError(error, fallback: "Could not prepare deletion review")
            return nil
        }
    }

    /// Revalidate the frozen review before queueing Photos deletion.
    func deleteSelectionFromLibrary(review: GalleryDeletionPlan) async {
        // Consume review authority once before queueing the destructive action.
        do {
            guard deletionReviewAuthority.consume(review) else {
                throw GalleryOperationError.deletionReviewExpired
            }
            guard let sourceAlbum = selectedAlbum, isRecycleBin(album: sourceAlbum),
                  sourceAlbum.id == review.sourceAlbumID else {
                throw GalleryOperationError.permanentDeleteOnlyInRecycleBin
            }
            let assets: [PHAsset]
            var sourceID: String? = nil
            // Recheck the Photos bin and every captured membership before queueing permanent deletion.
            if !review.candidates.isEmpty {
                try requireCurrentFullPhotoAccessForDeletion(afterMutation: false)
                guard let photosBinID = review.photosBinID,
                      let currentSource = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [photosBinID], options: nil).firstObject,
                      GalleryRecycleBin.isRecycleBinTitle(currentSource.localizedTitle) else {
                    throw GalleryOperationError.permanentDeleteOnlyInRecycleBin
                }
                sourceID = currentSource.localIdentifier
                assets = fetchAssets(withLocalIdentifiers: review.localIdentifiers)
                let liveCandidates = assets.map(Self.deletionCandidate(for:))
                guard review.matchesLiveCandidates(liveCandidates) else {
                    throw GalleryOperationError.deletionSelectionChanged(expected: review.candidates.count, found: liveCandidates.count)
                }
                let binMembership = PHAsset.fetchAssets(in: currentSource, options: nil)
                guard assets.allSatisfy({ binMembership.index(of: $0) != NSNotFound }) else {
                    throw GalleryOperationError.invalidDeletionSnapshot
                }
            } else { assets = [] }

            if assets.isEmpty {
                await finishBinFiles(review.files, restoring: false)
            } else {
                // A cancelled Photos prompt must leave the reviewed folder files intact.
                let accepted = GalleryDeleteQueue.shared.enqueuePhotos(assets, sourceAlbumID: sourceID, permanently: true) { success in
                    guard success, !review.files.isEmpty else { return }
                    Task { await self.finishBinFiles(review.files, restoring: false) }
                }
                guard accepted else { throw GalleryOperationError.invalidDeletionSnapshot }
            }
        } catch {
            handleOperationError(error, fallback: "Delete failed")
        }
    }

    #if canImport(UIKit) || canImport(AppKit)
        func requestThumbnail(
            for asset: PHAsset,
            targetSize: CGSize = GalleryManager.thumbnailTargetSize,
            completion: @escaping @MainActor (_ image: GalleryPlatformImage?, _ isFinal: Bool) -> Void
        ) -> PHImageRequestID? {
            let requestedStatus = authorizationStatus
            guard hasPhotoAccess,
                  PHPhotoLibrary.authorizationStatus(for: .readWrite) == requestedStatus else {
                completion(nil, true)
                return nil
            }
            let requestedEpoch = photoAccessEpoch
            let key = thumbnailCacheKey(for: asset, targetSize: targetSize)
            if let cachedImage = thumbnailCache.object(forKey: key) {
                completion(cachedImage, true)
                return nil
            }

            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true

            let requestID = imageManager.requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: options
            ) { [weak self] image, info in
                let delivery = GalleryThumbnailDelivery(info: info)

                Task { @MainActor in
                    guard let self, !delivery.isCancelled,
                          self.photoAccessEpoch == requestedEpoch,
                          self.authorizationStatus == requestedStatus,
                          self.hasPhotoAccess,
                          PHPhotoLibrary.authorizationStatus(for: .readWrite) == requestedStatus else {
                        completion(nil, true)
                        return
                    }

                    guard let image else {
                        completion(nil, delivery.isFinal)
                        return
                    }

                    if delivery.shouldCache {
                        self.thumbnailCache.setObject(
                            image,
                            forKey: key,
                            cost: Self.thumbnailCost(image)
                        )
                    }
                    completion(image, delivery.isFinal)
                }
            }

            return requestID
        }
    #endif

    func cancelImageRequest(_ requestID: PHImageRequestID) {
        imageManager.cancelImageRequest(requestID)
    }

    func coverAsset(for collection: PHAssetCollection) -> PHAsset? {
        let options = PHFetchOptions()
        options.fetchLimit = 1
        if mediaFilter != .all {
            let type: PHAssetMediaType = mediaFilter == .photos ? .image : .video
            options.predicate = NSPredicate(format: "mediaType == %d", type.rawValue)
        }
        return PHAsset.fetchAssets(in: collection, options: options).firstObject
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self else { return }

            await self.handlePhotoLibraryChange(changeInstance)
        }
    }

    private func isCurrentAlbumLoad(_ generation: UUID) -> Bool {
        albumLoadGeneration == generation && !Task.isCancelled
    }

    private func clearInFlightAlbumFetch(generation: UUID) {
        guard inFlightAlbumFetchGeneration == generation else { return }
        inFlightAlbumFetchGeneration = nil
        inFlightAlbumFetchResult = nil
    }

    private func clearInFlightAssetFetch(generation: UUID? = nil) {
        if let generation, inFlightAssetFetchGeneration != generation {
            return
        }
        inFlightAssetFetchGeneration = nil
        inFlightAssetFetchAlbumID = nil
        inFlightAssetFetchResult = nil
    }

    private func persistAssetSortPreferences() {
        let defaults = UserDefaults.standard
        defaults.set(assetSortMode.rawValue, forKey: Self.assetSortModeDefaultsKey)
        defaults.set(nameSortAscending, forKey: Self.nameSortAscendingDefaultsKey)
        defaults.set(dateSortAscending, forKey: Self.dateSortAscendingDefaultsKey)
        defaults.set(sizeSortAscending, forKey: Self.sizeSortAscendingDefaultsKey)
    }

    private func makeAlbum(from collection: PHAssetCollection) -> GalleryAlbum {
        let title = collection.localizedTitle ?? "Untitled"
        let photoCount = Self.assetCountEstimate(for: collection, mediaType: .image)
        let videoCount = Self.assetCountEstimate(for: collection, mediaType: .video)
        let latestOptions = PHFetchOptions()
        latestOptions.fetchLimit = 1
        latestOptions.sortDescriptors = [NSSortDescriptor(key: "modificationDate", ascending: false)]
        let latestModificationDate = PHAsset.fetchAssets(in: collection, options: latestOptions)
            .firstObject?.modificationDate
        return GalleryAlbum(
            id: collection.localIdentifier,
            title: title,
            assetCount: photoCount + videoCount,
            collection: collection,
            coverAsset: nil,
            photoCount: photoCount,
            videoCount: videoCount,
            latestModificationDate: latestModificationDate
        )
    }

    private func sortedAlbums(_ albums: [GalleryAlbum]) -> [GalleryAlbum] {
        switch albumSortMode {
        case .name:
            return albums.sorted(by: albumNamePrecedes)
        case .dateModified:
            return albums.sorted { lhs, rhs in
                let leftDate = lhs.latestModificationDate ?? .distantPast
                let rightDate = rhs.latestModificationDate ?? .distantPast
                if leftDate == rightDate { return albumNamePrecedes(lhs, rhs) }
                return leftDate > rightDate
            }
        case .random:
            let rank = Dictionary(uniqueKeysWithValues: randomAlbumOrder.enumerated().map { ($1, $0) })
            return albums.sorted { lhs, rhs in
                let leftRank = rank[lhs.id] ?? Int.max
                let rightRank = rank[rhs.id] ?? Int.max
                if leftRank == rightRank { return albumNamePrecedes(lhs, rhs) }
                return leftRank < rightRank
            }
        case .custom:
            let rank = Dictionary(uniqueKeysWithValues: customAlbumOrder.enumerated().map { ($1, $0) })
            return albums.sorted { lhs, rhs in
                let leftRank = rank[lhs.id] ?? Int.max
                let rightRank = rank[rhs.id] ?? Int.max
                if leftRank == rightRank { return albumNamePrecedes(lhs, rhs) }
                return leftRank < rightRank
            }
        }
    }

    private func albumNamePrecedes(_ lhs: GalleryAlbum, _ rhs: GalleryAlbum) -> Bool {
        GalleryUnifiedOrder.albumPrecedes(lhs.title, rhs.title)
    }

    private static func assetCountEstimate(for collection: PHAssetCollection) -> Int {
        let count = collection.estimatedAssetCount
        return count == NSNotFound ? 0 : max(0, count)
    }

    private static func assetCountEstimate(for collection: PHAssetCollection, mediaType: PHAssetMediaType) -> Int {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d", mediaType.rawValue)
        return PHAsset.fetchAssets(in: collection, options: options).count
    }

    private static func coverAsset(for collection: PHAssetCollection) -> PHAsset? {
        let options = PHFetchOptions()
        options.fetchLimit = 1
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return PHAsset.fetchAssets(in: collection, options: options).firstObject
    }

    private func insertSelectionRange(from startIndex: Int, to endIndex: Int) {
        let lowerBound = min(startIndex, endIndex)
        let upperBound = max(startIndex, endIndex)
        selectedIndexes.insert(integersIn: lowerBound..<(upperBound + 1))
    }

    func selectedAssets() throws -> [PHAsset] {
        guard assetFetchResult != nil else {
            throw GalleryOperationError.noAlbumSelected
        }

        let indexes = selectedIndexes.sorted().filter { $0 >= 0 && $0 < totalAssetCount }
        guard !indexes.isEmpty else {
            throw GalleryOperationError.noSelection
        }

        let assets = indexes.compactMap { asset(at: $0) }
        guard assets.count == indexes.count else {
            throw GalleryOperationError.containsFilesystemItems
        }
        return assets
    }

    private func requireCurrentFullPhotoAccessForDeletion(afterMutation: Bool) throws {
        let currentStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let statusChanged = authorizationStatus != currentStatus
        authorizationStatus = currentStatus
        if statusChanged && currentStatus == .limited {
            Task { @MainActor [weak self] in await self?.loadAlbums(refreshSelectedAlbumAssets: true) }
        }
        guard currentStatus == .authorized else {
            if afterMutation {
                throw GalleryOperationError.deletionVerificationAccessChanged
            }
            throw GalleryOperationError.fullPhotoAccessRequiredForDeletion
        }
    }

    private func fetchAssets(withLocalIdentifiers localIdentifiers: [String]) -> [PHAsset] {
        let fetchResult = PHAsset.fetchAssets(
            withLocalIdentifiers: localIdentifiers,
            options: nil
        )
        var assets: [PHAsset] = []
        assets.reserveCapacity(fetchResult.count)
        fetchResult.enumerateObjects { asset, _, _ in
            assets.append(asset)
        }
        return assets
    }

    private static func deletionCandidate(for asset: PHAsset) -> GalleryDeletionCandidate {
        let mediaKind: GalleryDeletionMediaKind
        switch asset.mediaType {
        case .image:
            mediaKind = .photo
        case .video:
            mediaKind = .video
        default:
            mediaKind = .other
        }
        return GalleryDeletionCandidate(
            localIdentifier: asset.localIdentifier,
            mediaKind: mediaKind
        )
    }

    private func runOperation(message: String, operation: () async throws -> Void) async throws {
        isPerformingOperation = true
        operationMessage = message
        errorMessage = nil

        do {
            try await operation()
            clearSelection(silent: true)
            await refreshAfterMutation()
            isPerformingOperation = false
            operationMessage = nil
            successFeedbackSignal += 1
        } catch {
            isPerformingOperation = false
            operationMessage = nil
            throw error
        }
    }

    private func refreshAfterMutation() async {
        guard hasPhotoAccess else { return }

        invalidateAlbumLoad()
        await loadAlbums()
    }

    private func refreshCurrentAlbum(
        keepingSelection: Bool,
        showSortingProgress: Bool,
        resetPaging: Bool = false
    ) async {
        rangeSelectionEndpoints.removeAll()
        guard let selectedAlbum else {
            closeAlbum()
            return
        }

        let retainedSelection = keepingSelection
            ? Set(selectedIndexes.compactMap { asset(at: $0)?.localIdentifier }) : []
        let retainedAnchor = keepingSelection ? rangeAnchorIndex.flatMap { asset(at: $0)?.localIdentifier } : nil
        let retainedFilesystemSelection = keepingSelection
            ? Set(selectedIndexes.compactMap { mediaItem(at: $0)?.filesystemRecord?.id }) : []
        let generation = UUID()
        let selectionGeneration = albumSelectionGeneration
        let externalRefreshAuthority = pendingAssetRefreshAuthority.flatMap { authority in
            authority.isCurrent(
                albumID: selectedAlbum.id,
                selectionGeneration: selectionGeneration
            ) ? authority : nil
        }
        assetLoadGeneration = generation
        isSortingAssets = true
        sortingMessage = showSortingProgress
            ? "Applying \(assetSortMode.title) order..."
            : nil

        if let filesystemAlbum = selectedAlbum.filesystemAlbum {
            do {
                let records: [GalleryFilesystemMediaRecord]
                guard filesystemAlbum.isAvailable else { throw GalleryFilesystemError.unavailableAlbum }
                if let cached = folderSnapshots[filesystemAlbum.id] {
                    records = cached
                } else {
                    records = try await GalleryFilesystemAlbumService.shared.records(in: filesystemAlbum.id)
                }
                guard assetLoadGeneration == generation,
                      self.selectedAlbum?.id == selectedAlbum.id,
                      albumSelectionGeneration == selectionGeneration else { return }
                filesystemAlbumSummaries[filesystemAlbum.id] = filesystemSummary(records)
                let query = mediaSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                let mode = assetSortMode, filter = mediaFilter, ascending = assetSortAscending
                let seed = filesystemShuffleSeed
                let ordered = await Task.detached(priority: .userInitiated) {
                    let filtered = Self.matchingFiles(records, query: query, filter: filter)
                    // The persistent index is already newest first.
                    if mode == .photosOrder { return filtered }
                    return Self.sortFilesystemRecords(filtered, mode: mode, ascending: ascending, seed: seed)
                }.value
                guard assetLoadGeneration == generation, albumSelectionGeneration == selectionGeneration else { return }
                let emptyFetch = PHAsset.fetchAssets(withLocalIdentifiers: [], options: nil)
                assetFetchResult = emptyFetch
                assetFetchAlbumID = selectedAlbum.id
                assetScopeIndexes = []
                assetDisplayOrder = ordered.indices.map { ~$0 }
                setCurrentFilesystemRecords(ordered)
                totalAssetCount = ordered.count
                visibleAssetCount = GalleryPagingPolicy.visibleCount(current: visibleAssetCount,
                    total: totalAssetCount, resetsForNewAlbum: resetPaging)
                if keepingSelection {
                    selectedIndexes = IndexSet(ordered.enumerated().compactMap { retainedFilesystemSelection.contains($0.element.id) ? $0.offset : nil })
                    rangeAnchorIndex = selectedIndexes.first
                } else {
                    clearSelection(silent: true)
                }
                isLoadingAlbum = false
                isSortingAssets = false
                sortingMessage = nil
                assetLoadingMessage = nil
            } catch {
                guard assetLoadGeneration == generation else { return }
                setCurrentFilesystemRecords([])
                totalAssetCount = 0
                visibleAssetCount = 0
                isLoadingAlbum = false
                isSortingAssets = false
                sortingMessage = nil
                assetLoadingMessage = nil
                errorMessage = error.localizedDescription
            }
            return
        }

        let scopedIndexes: [Int]?
        let fetchResult: PHFetchResult<PHAsset>
        if let scope = selectedAlbum.virtualScope {
            let snapshot = await GalleryVirtualLibraryIndex.shared.snapshot(for: scope, mediaFilter: scopeMediaFilter)
            guard assetLoadGeneration == generation,
                  self.selectedAlbum?.id == selectedAlbum.id,
                  albumSelectionGeneration == selectionGeneration else { return }
            fetchResult = snapshot.fetch
            scopedIndexes = snapshot.displayOrder
            virtualAssetCounts[scope] = snapshot.photoCount + snapshot.videoCount
            virtualPhotoCounts[scope] = snapshot.photoCount
            virtualVideoCounts[scope] = snapshot.videoCount
        } else if let collection = selectedAlbum.collection {
            fetchResult = PHAsset.fetchAssets(in: collection, options: assetFetchOptions())
            scopedIndexes = nil

        } else {
            closeAlbum()
            return
        }
        inFlightAssetFetchGeneration = generation
        inFlightAssetFetchAlbumID = selectedAlbum.id
        inFlightAssetFetchResult = fetchResult
        defer { clearInFlightAssetFetch(generation: generation) }
        assetScopeIndexes = scopedIndexes
        let includedIndexes = await indexesMatchingMediaSearch(
            query: mediaSearchQuery,
            albumID: selectedAlbum.id,
            fetchResult: fetchResult,
            includedIndexes: scopedIndexes,
            generation: generation
        )
        guard assetLoadGeneration == generation,
              self.selectedAlbum?.id == selectedAlbum.id,
              albumSelectionGeneration == selectionGeneration else { return }
        let allFiles: [GalleryFilesystemMediaRecord]
        if isRecycleBin(album: selectedAlbum) {
            do { allFiles = try await GalleryFilesystemAlbumService.shared.binRecords() }
            catch { errorMessage = error.localizedDescription; allFiles = [] }
            binFileCount = allFiles.count
        } else if selectedAlbum.virtualScope == .photos {
            let snapshots = albums.compactMap { album in album.filesystemAlbum.flatMap { folderSnapshots[$0.id] } }
            allFiles = await Task.detached(priority: .userInitiated) { GalleryUnifiedOrder.uniqueFiles(snapshots) }.value
        } else {
            allFiles = []
        }
        guard assetLoadGeneration == generation else { return }
        let query = mediaSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter = mediaFilter
        let files = await Task.detached(priority: .userInitiated) {
            Self.matchingFiles(allFiles, query: query, filter: filter)
        }.value
        guard assetLoadGeneration == generation else { return }
        let displayOrder: [Int]?
        if files.isEmpty {
            displayOrder = await buildAssetDisplayOrder(for: fetchResult, generation: generation,
                includedIndexes: includedIndexes)
        } else {
            let mode = assetSortMode
            let ascending = mode == .name ? nameSortAscending : mode == .date && dateSortAscending
            let names = cachedSearchNamesByID
            displayOrder = await Task.detached(priority: .userInitiated) {
                let photos = includedIndexes ?? Array(0..<fetchResult.count)
                switch mode {
                case .random:
                    return (photos + files.indices.map { ~$0 }).shuffled()
                case .name:
                    return GalleryUnifiedOrder.sorted(photos: photos, folders: files.map(\.filename), photoKey: {
                        let asset = fetchResult.object(at: $0)
                        return names[asset.localIdentifier] ?? Self.assetFilename(asset)
                    }, precedes: { $0.localizedStandardCompare($1) == (ascending ? .orderedAscending : .orderedDescending) })
                default:
                    return GalleryUnifiedOrder.sorted(photos: photos, folders: files.map(\.creationDate),
                        photoKey: { fetchResult.object(at: $0).creationDate ?? .distantPast },
                        precedes: { ascending ? $0 < $1 : $0 > $1 })
                }
            }.value
        }

        guard
            assetLoadGeneration == generation,
            self.selectedAlbum?.id == selectedAlbum.id,
            albumSelectionGeneration == selectionGeneration
        else {
            return
        }

        assetFetchResult = fetchResult
        assetFetchAlbumID = selectedAlbum.id
        clearInFlightAssetFetch(generation: generation)
        setCurrentFilesystemRecords(files)
        assetDisplayOrder = displayOrder
        pruneCommittedPhotoDeletes(using: fetchResult)
        pendingDisplayIndexDirty = true
        totalAssetCount = (displayOrder?.count ?? fetchResult.count)
        visibleAssetCount = GalleryPagingPolicy.visibleCount(
            current: visibleAssetCount,
            total: totalAssetCount,
            resetsForNewAlbum: resetPaging
        )
        if !keepingSelection {
            clearSelection(silent: true)
        } else {
            let retainedIDs = retainedSelection.union(retainedAnchor.map { [$0] } ?? [])
            let retainedAssets = PHAsset.fetchAssets(withLocalIdentifiers: Array(retainedIDs), options: nil)
            var sources = Set<Int>()
            var anchorSource: Int?
            for i in 0..<retainedAssets.count {
                let asset = retainedAssets.object(at: i)
                let sourceIndex = fetchResult.index(of: asset)
                guard sourceIndex != NSNotFound else { continue }
                if retainedSelection.contains(asset.localIdentifier) { sources.insert(sourceIndex) }
                if retainedAnchor == asset.localIdentifier { anchorSource = sourceIndex }
            }
            if let displayOrder {
                rebuildPendingDisplayIndexIfNeeded()
                selectedIndexes = IndexSet(displayOrder.indices.compactMap { index -> Int? in
                    guard !pendingDisplayIndex.removed.contains(index) else { return nil }
                    let source = displayOrder[index]
                    let selected = source < 0 ? retainedFilesystemSelection.contains(files[~source].id) : sources.contains(source)
                    return selected ? pendingDisplayIndex.position(of: index) : nil
                })
                rangeAnchorIndex = anchorSource.flatMap { displayOrder.firstIndex(of: $0) }
                    .map { pendingDisplayIndex.position(of: $0) }
            } else {
                selectedIndexes = IndexSet(sources)
                rangeAnchorIndex = anchorSource
            }
        }
        resetImagePreheating()
        isSortingAssets = false
        sortingMessage = nil
        let completesAlbumOpen =
            pendingAlbumOpenIntent?.isCurrent(
                albumID: selectedAlbum.id,
                selectionGeneration: selectionGeneration
            ) ?? false
        let completesExternalRefresh =
            externalRefreshAuthority.map { authority in
                pendingAssetRefreshAuthority?.id == authority.id
            } ?? false
        if completesExternalRefresh {
            pendingAssetRefreshAuthority = nil
        }
        if completesAlbumOpen {
            pendingAlbumOpenIntent = nil
            isLoadingAlbum = false
            assetLoadingMessage = nil
            showToast(.info, "\(selectedAlbum.title) loaded")
        } else if completesExternalRefresh {
            showToast(.info, "Album updated")
        }
    }

    nonisolated private static func matchingFiles(_ records: [GalleryFilesystemMediaRecord], query: String,
                                                  filter: GalleryMediaFilter) -> [GalleryFilesystemMediaRecord] {
        if filter == .all && query.isEmpty { return records }
        return records.filter { file in
            (filter == .all || (filter == .videos) == (file.mediaKind == .video))
                && (query.isEmpty || file.filename.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
        }
    }

    nonisolated private static func sortFilesystemRecords(_ records: [GalleryFilesystemMediaRecord],
        mode: GalleryAssetSortMode, ascending: Bool, seed: UUID) -> [GalleryFilesystemMediaRecord] {
        records.sorted { left, right in
            switch mode {
            case .name:
                let order = left.filename.localizedStandardCompare(right.filename)
                if order != .orderedSame { return ascending ? order == .orderedAscending : order == .orderedDescending }
            case .date:
                if left.creationDate != right.creationDate {
                    return ascending ? left.creationDate < right.creationDate : left.creationDate > right.creationDate
                }
            case .size:
                if left.fileSize != right.fileSize { return ascending ? left.fileSize < right.fileSize : left.fileSize > right.fileSize }
            case .random:
                var leftHasher = Hasher(), rightHasher = Hasher()
                leftHasher.combine(seed); leftHasher.combine(left.id)
                rightHasher.combine(seed); rightHasher.combine(right.id)
                let a = leftHasher.finalize(), b = rightHasher.finalize()
                if a != b { return a < b }
            case .photosOrder:
                if left.creationDate != right.creationDate { return left.creationDate > right.creationDate }
            }
            return left.id < right.id
        }
    }

    private func indexesMatchingMediaSearch(
        query: String,
        albumID: String,
        fetchResult: PHFetchResult<PHAsset>,
        includedIndexes: [Int]?,
        generation: UUID
    ) async -> [Int]? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return includedIndexes }
        let signature = "\(albumID)|\(mediaFilter.rawValue)|\(assetSortMode.rawValue)|\(assetSortAscending)|\(fetchResult.count)|\(virtualLibraryRevision)"
        let records: [GalleryNamedAssetIndex]
        if cachedSearchSignature == signature, let cachedSearchRecords {
            records = cachedSearchRecords
        } else {
            let sourceIndexes = includedIndexes ?? Array(0..<fetchResult.count)
            isIndexingMediaSearch = true
            defer { isIndexingMediaSearch = false }
            var rows: [GalleryNamedAssetIndex] = []
            rows.reserveCapacity(sourceIndexes.count)
            for (position, sourceIndex) in sourceIndexes.enumerated() {
                guard assetLoadGeneration == generation else { return [] }
                let asset = fetchResult.object(at: sourceIndex)
                let assetID = asset.localIdentifier
                let name = cachedSearchNamesByID[assetID] ?? Self.assetFilename(asset)
                cachedSearchNamesByID[assetID] = name
                rows.append(GalleryNamedAssetIndex(index: sourceIndex, name: name))
                let completed = position + 1
                if completed == 1 || completed % 250 == 0 || completed == sourceIndexes.count {
                    sortingMessage = "Indexing file names \(completed) of \(sourceIndexes.count)..."
                    await Task.yield()
                }
            }
            guard assetLoadGeneration == generation else { return [] }
            cachedSearchSignature = signature
            cachedSearchRecords = rows
            records = rows
        }
        sortingMessage = nil
        return await Task.detached(priority: .userInitiated) {
            records.filter { $0.name.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.map(\.index)
        }.value
    }

    private func assetFetchOptions() -> PHFetchOptions? {
        guard assetSortMode == .date || mediaFilter != .all else { return nil }

        let options = PHFetchOptions()
        if assetSortMode == .date {
            options.sortDescriptors = [
                NSSortDescriptor(key: "creationDate", ascending: dateSortAscending)
            ]
        }
        switch mediaFilter {
        case .all:
            break
        case .photos:
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        case .videos:
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        }
        return options
    }

    private func buildAssetDisplayOrder(
        for fetchResult: PHFetchResult<PHAsset>,
        generation: UUID,
        includedIndexes: [Int]? = nil
    ) async -> [Int]? {
        if let includedIndexes {
            switch assetSortMode {
            case .photosOrder:
                return includedIndexes
            case .random:
                return includedIndexes.shuffled()
            case .date:
                let ascending = dateSortAscending
                var datedIndexes: [(index: Int, date: Date)] = []
                datedIndexes.reserveCapacity(includedIndexes.count)
                for index in includedIndexes {
                    datedIndexes.append((index, fetchResult.object(at: index).creationDate ?? .distantPast))
                }
                return datedIndexes.sorted { lhs, rhs in
                    if lhs.date == rhs.date { return lhs.index < rhs.index }
                    return ascending ? lhs.date < rhs.date : lhs.date > rhs.date
                }.map(\.index)
            case .name:
                var records: [GalleryNamedAssetIndex] = []
                records.reserveCapacity(includedIndexes.count)
                for (offset, sourceIndex) in includedIndexes.enumerated() {
                    guard assetLoadGeneration == generation else { return nil }
                    let asset = fetchResult.object(at: sourceIndex)
                    records.append(GalleryNamedAssetIndex(
                        index: sourceIndex,
                        name: cachedSearchNamesByID[asset.localIdentifier] ?? Self.assetFilename(asset)
                    ))
                    if offset == 0 || (offset + 1) % 50 == 0 || offset + 1 == includedIndexes.count {
                        updateAssetSortingProgress("Reading names \(offset + 1) of \(includedIndexes.count)...")
                        await Task.yield()
                    }
                }
                guard assetLoadGeneration == generation else { return nil }
                let ascending = nameSortAscending
                updateAssetSortingProgress("Sorting \(records.count) names...")
                return await Task.detached(priority: .userInitiated) {
                    records.sorted { lhs, rhs in
                        let result = lhs.name.localizedStandardCompare(rhs.name)
                        if result == .orderedSame { return lhs.index < rhs.index }
                        return ascending ? result == .orderedAscending : result == .orderedDescending
                    }.map(\.index)
                }.value
            case .size:
                return nil
            }
        }
        switch assetSortMode {
        case .photosOrder, .date:
            return nil
        case .size:
            return nil
        case .random:
            return Array(0..<fetchResult.count).shuffled()
        case .name:
            var records: [GalleryNamedAssetIndex] = []
            records.reserveCapacity(fetchResult.count)

            for index in 0..<fetchResult.count {
                guard assetLoadGeneration == generation else { return nil }

                let asset = fetchResult.object(at: index)
                records.append(
                    GalleryNamedAssetIndex(
                        index: index,
                        name: cachedSearchNamesByID[asset.localIdentifier] ?? Self.assetFilename(asset)
                    )
                )

                let loadedCount = index + 1
                if loadedCount == 1 || loadedCount % 50 == 0 || loadedCount == fetchResult.count {
                    updateAssetSortingProgress(
                        "Reading names \(loadedCount) of \(fetchResult.count)..."
                    )
                    await Task.yield()
                }
            }

            guard assetLoadGeneration == generation else { return nil }
            let ascending = nameSortAscending
            updateAssetSortingProgress("Sorting \(records.count) names...")

            return await Task.detached(priority: .userInitiated) {
                records.sorted { lhs, rhs in
                    let result = lhs.name.localizedStandardCompare(rhs.name)
                    if result == .orderedSame {
                        return lhs.index < rhs.index
                    }
                    return ascending
                        ? result == .orderedAscending
                        : result == .orderedDescending
                }
                .map(\.index)
            }.value
        }
    }

    nonisolated private static func assetFilename(_ asset: PHAsset) -> String {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferredTypes: [PHAssetResourceType]

        if asset.mediaType == .video {
            preferredTypes = [.video, .fullSizeVideo]
        } else {
            preferredTypes = [.photo, .fullSizePhoto]
        }

        for type in preferredTypes {
            if let resource = resources.first(where: { $0.type == type }) {
                return resource.originalFilename
            }
        }

        return resources.first?.originalFilename ?? asset.localIdentifier
    }

    private func updateAssetSortingProgress(_ message: String) {
        if isLoadingAlbum {
            assetLoadingMessage = message
        } else {
            sortingMessage = message
        }
    }

    private func handleOperationError(_ error: Error, fallback: String) {
        let message = error.localizedDescription.isEmpty ? fallback : error.localizedDescription
        errorMessage = message
        showToast(.error, message)
        errorFeedbackSignal += 1
    }

    private func showToast(_ kind: GalleryToast.Kind, _ message: String) {
        let nextToast = GalleryToast(kind: kind, message: message)
        toast = nextToast

        switch kind {
        case .success:
            successFeedbackSignal += 1
        case .warning:
            warningFeedbackSignal += 1
        case .error:
            errorFeedbackSignal += 1
        case .info:
            break
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if self?.toast?.id == nextToast.id {
                self?.toast = nil
            }
        }
    }

    private func updateImagePreheating() {
        guard let assetFetchResult, !visibleIndexes.isEmpty else {
            resetImagePreheating()
            return
        }

        let lowerBound = max(0, (visibleIndexes.min() ?? 0) - Self.preheatPadding)
        let upperBound = min(totalAssetCount, (visibleIndexes.max() ?? 0) + Self.preheatPadding)
        let nextRange = lowerBound..<upperBound

        guard nextRange != preheatedRange else {
            return
        }

        if let preheatedRange {
            imageManager.stopCachingImages(
                for: assets(in: preheatedRange, from: assetFetchResult),
                targetSize: Self.thumbnailTargetSize,
                contentMode: .aspectFill,
                options: nil
            )
        }

        imageManager.startCachingImages(
            for: assets(in: nextRange, from: assetFetchResult),
            targetSize: Self.thumbnailTargetSize,
            contentMode: .aspectFill,
            options: nil
        )
        preheatedRange = nextRange
    }

    private func resetImagePreheating() {
        visibleIndexes.removeAll()
        imageManager.stopCachingImagesForAllAssets()
        preheatedRange = nil
    }

    private func assets(in range: Range<Int>, from fetchResult: PHFetchResult<PHAsset>) -> [PHAsset] {
        guard !range.isEmpty else {
            return []
        }

        return range.compactMap { displayIndex in
            guard displayIndex >= 0, displayIndex < totalAssetCount else {
                return nil
            }

            guard let snapshotIndex = viewerIndex(forDisplayIndex: displayIndex), snapshotIndex < nativeAssetCount else {
                return nil
            }

            let sourceIndex: Int
            if let assetDisplayOrder {
                guard assetDisplayOrder.indices.contains(snapshotIndex) else { return nil }
                sourceIndex = assetDisplayOrder[snapshotIndex]
            } else {
                sourceIndex = snapshotIndex
            }

            guard sourceIndex >= 0, sourceIndex < fetchResult.count else { return nil }
            return fetchResult.object(at: sourceIndex)
        }
    }

    private func handlePhotoLibraryChange(_ changeInstance: PHChange) async {
        let committedAlbumsChanged =
            albumFetchResult.map {
                changeInstance.changeDetails(for: $0) != nil
            } ?? false
        let inFlightAlbumsChanged =
            inFlightAlbumFetchResult.map {
                changeInstance.changeDetails(for: $0) != nil
            } ?? false
        let committedAssetFetchChanged =
            assetFetchResult.map {
                changeInstance.changeDetails(for: $0) != nil
            } ?? false
        let inFlightAssetFetchChanged =
            inFlightAssetFetchResult.map {
                changeInstance.changeDetails(for: $0) != nil
            } ?? false
        var changedAssetFetchAlbumIDs = Set<String>()
        if committedAssetFetchChanged, let assetFetchAlbumID {
            changedAssetFetchAlbumIDs.insert(assetFetchAlbumID)
        }
        if inFlightAssetFetchChanged, let inFlightAssetFetchAlbumID {
            changedAssetFetchAlbumIDs.insert(inFlightAssetFetchAlbumID)
        }
        let refreshAuthority = GalleryAssetRefreshAuthority.issue(
            selectedAlbumID: selectedAlbum?.id,
            selectionGeneration: albumSelectionGeneration,
            changedFetchAlbumIDs: changedAssetFetchAlbumIDs
        )
        let decision = GalleryAlbumChangeDecision(
            committedFetchChanged: committedAlbumsChanged,
            inFlightFetchChanged: inFlightAlbumsChanged,
            assetFetchChanged: !changedAssetFetchAlbumIDs.isEmpty
        )

        if committedAlbumsChanged || inFlightAlbumsChanged || committedAssetFetchChanged || inFlightAssetFetchChanged {
            invalidateMediaSearchCache()
        }

        if let refreshAuthority {
            pendingAssetRefreshAuthority = refreshAuthority
            assetLoadGeneration = UUID()
            clearInFlightAssetFetch()
            isSortingAssets = false
            sortingMessage = nil
        }

        if decision.shouldReloadAlbums {
            if let selectedAlbumID = refreshAuthority?.albumID ?? selectedAlbum?.id {
                pendingAlbumRemovalWarning = GalleryAlbumRemovalWarningIntent(
                    albumID: selectedAlbumID
                )
            }
            invalidateAlbumLoad()
            await loadAlbums(refreshSelectedAlbumAssets: false)
        }

        if !decision.shouldReloadAlbums,
            decision.shouldRefreshAssets,
            let refreshAuthority,
            refreshAuthority.isCurrent(
                albumID: selectedAlbum?.id,
                selectionGeneration: albumSelectionGeneration
            )
        {
            await refreshCurrentAlbum(keepingSelection: false, showSortingProgress: false)
        }
    }

    private func invalidateAlbumLoad() {
        albumLoadGeneration = UUID()
        inFlightAlbumFetchGeneration = nil
        inFlightAlbumFetchResult = nil
        albumIndexingMessage = nil
        loadedAlbumCount = 0
        totalAlbumCount = 0
        isLoadingAlbums = false
    }

    #if canImport(UIKit) || canImport(AppKit)
        private func thumbnailCacheKey(for asset: PHAsset, targetSize: CGSize) -> NSString {
            let modificationVersion = asset.modificationDate?.timeIntervalSinceReferenceDate ?? 0
            let dimensions = "\(Int(targetSize.width))x\(Int(targetSize.height))"
            return "\(asset.localIdentifier)|\(modificationVersion)|\(dimensions)" as NSString
        }

        private static func thumbnailCost(_ image: GalleryPlatformImage) -> Int {
            #if canImport(UIKit)
                if let cgImage = image.cgImage {
                    return cgImage.bytesPerRow * cgImage.height
                }

                let width = image.size.width * image.scale
                let height = image.size.height * image.scale
                return Int(width * height * 4)
            #else
                if let bitmap = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first {
                    return bitmap.bytesPerRow * bitmap.pixelsHigh
                }
                return Int(image.size.width * image.size.height * 4)
            #endif
        }
    #endif
}

private enum GalleryOperationError: LocalizedError {
    case noAlbumSelected
    case noSelection
    case containsFilesystemItems
    case albumCreationFailed
    case sourceAlbumNotEditable(String)
    case destinationAlbumNotEditable(String)
    case albumNotRenamable(String)
    case changeRequestUnavailable
    case fullPhotoAccessRequiredForDeletion
    case invalidDeletionSnapshot
    case deletionReviewExpired
    case deletionSelectionChanged(expected: Int, found: Int)
    case deletionVerificationAccessChanged
    case deletionPostconditionFailed(requested: Int, survivors: Int)
    case permanentDeleteOnlyInRecycleBin

    var errorDescription: String? {
        switch self {
        case .noAlbumSelected:
            return "Choose an album first."
        case .noSelection:
            return "Select at least one item first."
        case .containsFilesystemItems:
            return "This action works on Photos items. Use Move or Copy to transfer folder items."
        case .albumCreationFailed:
            return "Photos could not create that album."
        case .sourceAlbumNotEditable(let title):
            return "Photos does not allow removing items from \(title)."
        case .destinationAlbumNotEditable(let title):
            return "Photos does not allow adding items to \(title)."
        case .albumNotRenamable(let title):
            return "Photos does not allow renaming \(title)."
        case .changeRequestUnavailable:
            return "Photos could not prepare that album change. Nothing was changed."
        case .fullPhotoAccessRequiredForDeletion:
            return
                "Full Photos access is required for library deletion so Gallery can verify every selected item."
        case .invalidDeletionSnapshot:
            return
                "Gallery could not freeze an exact, unique list of selected items. Nothing was deleted."
        case .deletionReviewExpired:
            return
                "That deletion review is no longer current or was already used. Nothing was deleted; "
                + "review the selection again."
        case .deletionSelectionChanged(let expected, let found):
            return
                "The reviewed deletion changed before Photos opened "
                + "(expected \(expected) items, found \(found)). Nothing was deleted; "
                + "review the selection again."
        case .deletionVerificationAccessChanged:
            return
                "Photos accepted the deletion request, but full library access changed before Gallery "
                + "could verify it. Gallery will not claim completion; check Photos before retrying."
        case .deletionPostconditionFailed(let requested, let survivors):
            return
                "Photos accepted the deletion request, but \(survivors) of \(requested) items "
                + "still appear in the library. Gallery will not claim completion; "
                + "review before retrying."
        case .permanentDeleteOnlyInRecycleBin:
            return "Permanent deletion is only available for items inside Recycle Bin."
        }
    }
}
