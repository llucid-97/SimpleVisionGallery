import CryptoKit

#if os(visionOS)
import AVKit
import OSLog
@preconcurrency import Photos
import RealityKit
import SplatCore
import SwiftUI
import UIKit

enum GalleryViewerLayout {
    static let outerInsets: CGFloat = 32
    static let maximumMediaHeight: CGFloat = 1500
    // Keep the lower window edge and dock clear of forward-projected spatial media.
    static let bottomClearance: CGFloat = 64
    static let maximumWindowHeight: CGFloat = maximumMediaHeight + 2 * 160 + outerInsets + bottomClearance

    static func clearance(aspectRatio: Double?, isVideo: Bool = false) -> CGFloat {
        // Portraits and uncertain/video surfaces keep room for forward projection and transport.
        guard !isVideo, let aspectRatio, aspectRatio.isFinite, aspectRatio >= 1 else { return 160 }
        return 64
    }

    static func chromeHeight(aspectRatio: Double?, isVideo: Bool = false) -> CGFloat {
        2 * clearance(aspectRatio: aspectRatio, isVideo: isVideo) + outerInsets + bottomClearance
    }
}

/// The current pane owns one preview; changing media or cancelling drops the old image and identity.
struct GalleryMenuPreviewState<Image> {
    private(set) var image: Image?
    private(set) var itemKey: String?

    mutating func set(_ image: Image?, for key: String) {
        self.image = image
        itemKey = image == nil ? nil : key
    }

    mutating func clear() {
        image = nil
        itemKey = nil
    }
}

enum GalleryMorePreviewPolicy {
    static func canShow(sessionID: UUID, moreSessionID: UUID?, previewItemKey: String?,
        currentItemKey: String?, privacyCovered: Bool) -> Bool {
        guard !privacyCovered, moreSessionID == sessionID,
              let currentItemKey, let previewItemKey else { return false }
        return previewItemKey == currentItemKey
    }
}

struct GalleryViewerMenuPreview: View {
    let image: UIImage
    var body: some View {
        Image(uiImage: image).resizable().scaledToFit()
            .blur(radius: 10).brightness(-0.16)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct GalleryViewerWindowRoot: View {
    let value: GalleryViewerWindowValue?
    @ObservedObject private var store = GalleryViewerStore.shared
    @ObservedObject private var windows = GalleryViewerWindows.shared
    @ObservedObject private var vault = GalleryVaultService.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.pushWindow) private var pushWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @AppStorage(GalleryViewerPreferences.pairedYawKey)
    private var pairedYaw = GalleryViewerPreferences.defaultPairedYaw
    @AppStorage(GalleryViewerPreferences.pairedPitchKey)
    private var pairedPitch = GalleryViewerPreferences.defaultPairedPitch
    @State private var moreSessionID: UUID?
    @State private var morePopoverCovered = false
    @State private var moveTarget: GalleryViewerMoveTarget?
    @State private var pendingVaultMove: GalleryVaultTransferRequest?
    @State private var vaultTransfer: GalleryVaultTransferRequest?
    @State private var showingVault = false
    @State private var vaultSheetCovered = false
    @State private var vaultMessage: String?
    @State private var vaultAlbumRetryIDs: [UUID] = []

    private var privacyCovered: Bool {
        vault.isReviewingAlbumDeletion || vaultTransfer != nil || showingVault || vaultSheetCovered || pendingVaultMove != nil
    }
    private var paired: Bool { value?.sessionIDs.count == 2 }
    private var paneWidth: CGFloat { paired ? 500 : 700 }
    private var minimumMediaHeight: CGFloat { paired ? 450 : 540 }
    private var windowWidth: CGFloat { paired ? 1048 : 732 }

    private var currentItems: [GalleryMediaItem] {
        value?.sessionIDs.compactMap { store.session($0)?.currentItem } ?? []
    }

    private func itemAspect(_ item: GalleryMediaItem) -> Double? {
        guard item.pixelWidth > 0, item.pixelHeight > 0 else { return nil }
        return Double(item.pixelWidth) / Double(item.pixelHeight)
    }

    private var minimumWindowHeight: CGFloat {
        let chrome = currentItems.map {
            GalleryViewerLayout.chromeHeight(aspectRatio: itemAspect($0), isVideo: $0.mediaType == .video)
        }.max() ?? GalleryViewerLayout.chromeHeight(aspectRatio: nil)
        return minimumMediaHeight + chrome
    }

    private var preferredWindowHeight: CGFloat {
        let height = currentItems.map { item -> CGFloat in
            let ratio = itemAspect(item)
            let transport: CGFloat = item.mediaType == .video ? 160 : 0
            let mediaHeight = max(minimumMediaHeight, ratio.map { paneWidth / $0 + transport } ?? minimumMediaHeight)
            return mediaHeight + GalleryViewerLayout.chromeHeight(aspectRatio: ratio, isVideo: item.mediaType == .video)
        }.max() ?? minimumWindowHeight
        return min(height, GalleryViewerLayout.maximumWindowHeight)
    }

    var body: some View {
        Group {
            if let value {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(value.sessionIDs, id: \.self) { sessionID in
                        if let session = store.session(sessionID) {
                            GalleryViewerPane(
                                session: session,
                                moveTarget: $moveTarget,
                                moreSessionID: $moreSessionID,
                                morePopoverCovered: $morePopoverCovered,
                                vaultTransfer: $vaultTransfer,
                                showingVault: $showingVault,
                                vaultMessage: $vaultMessage,
                                vaultAlbumRetryIDs: $vaultAlbumRetryIDs,
                                vaultCovered: privacyCovered || moreSessionID != nil || morePopoverCovered,
                                privacyCovered: privacyCovered,
                                width: paneWidth,
                                minimumMediaHeight: minimumMediaHeight,
                                backingYaw: value.sessionIDs.count == 2
                                    ? (sessionID == value.sessionIDs.first ? pairedYaw : -pairedYaw) : 0,
                                backingPitch: paired ? pairedPitch : 0,
                                ornamentAnchor: value.sessionIDs.count == 2
                                    ? UnitPoint3D(x: sessionID == value.sessionIDs.first ? 0.25 : 0.75, y: 1, z: 0.5)
                                    : .bottom,
                                canArrange: windows.canArrange(value),
                                arrange: {
                                    if let pair = windows.arrange(value) {
                                        // Inherit this visible window's center; new-window placement
                                        // otherwise offsets a wide pair past the existing slideshows.
                                        pushWindow(id: GalleryViewerWindows.pairSceneID, value: pair)
                                    }
                                },
                                duplicate: {
                                    // New session retains the same album order with its own cursor.
                                    if let copy = store.duplicateSession(sessionID) {
                                        let window = windows.makeWindow(sessionIDs: [copy])
                                        openWindow(id: GalleryViewerWindows.sceneID, value: window)
                                    }
                                }
                            )
                        } else {
                            unavailableView
                                .frame(width: 500, height: 450)
                        }
                    }
                }
                .padding(16)
                // A fixed horizontal range keeps arranged slideshows aligned;
                // height remains resizable for portrait photos and videos.
                .frame(minWidth: windowWidth, idealWidth: windowWidth, maxWidth: windowWidth,
                    minHeight: minimumWindowHeight,
                    idealHeight: preferredWindowHeight, maxHeight: GalleryViewerLayout.maximumWindowHeight,
                    alignment: .top)
                .background(GalleryViewerSceneAnchor(
                    initialSize: CGSize(width: windowWidth, height: preferredWindowHeight),
                    minimumSize: CGSize(width: windowWidth, height: minimumWindowHeight),
                    maximumSize: CGSize(width: windowWidth, height: GalleryViewerLayout.maximumWindowHeight)
                ) { scene in windows.attach(value, to: scene) })
                .onAppear {
                    guard value.sessionIDs.contains(where: { store.session($0) != nil }) else {
                        dismissWindow(id: GalleryViewerWindows.sceneID(for: value), value: value)
                        windows.closed(value)
                        return
                    }
                    windows.register(value)
                    for old in windows.takeReplacements(for: value) {
                        dismissWindow(id: GalleryViewerWindows.sceneID(for: old), value: old)
                        windows.closed(old)
                    }
                }
            } else {
                unavailableView.frame(width: 500, height: 450)
            }
        }
        .sheet(item: $moveTarget, onDismiss: {
            if let pending = pendingVaultMove, vault.isUnlocked { vaultTransfer = pending }
            pendingVaultMove = nil
        }) { target in
            GalleryViewerMoveSheet(sessionID: target.sessionID, assetID: target.assetID,
                vaultRecordID: target.vaultRecordID, filesystemRecordID: target.filesystemRecordID,
                sourceAlbumID: target.sourceAlbumID) { request in
                pendingVaultMove = request
            }
        }
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked { pendingVaultMove = nil; vaultTransfer = nil }
        }
        .sheet(isPresented: $showingVault, onDismiss: { vaultSheetCovered = false }) {
            GalleryVaultView(resultMessage: $vaultMessage, albumRetryIDs: $vaultAlbumRetryIDs)
        }
        .onChange(of: showingVault) { _, showing in
            if showing { vaultSheetCovered = true }
        }
        .modifier(GalleryVaultConfirmation(request: $vaultTransfer, showingVault: $showingVault, resultMessage: $vaultMessage))
        .onReceive(NotificationCenter.default.publisher(for: .galleryViewerAlbumDeleted)) { notification in
            guard let value, let ids = notification.userInfo?["sessionIDs"] as? Set<UUID>,
                  value.sessionIDs.allSatisfy({ ids.contains($0) || store.session($0) == nil }) else { return }
            dismissWindow(id: GalleryViewerWindows.sceneID(for: value), value: value)
            windows.closed(value)
        }
        .persistentSystemOverlays(.visible)
    }

    private var unavailableView: some View {
        ContentUnavailableView {
            Label("Open an album to start", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("This slideshow is no longer open. Choose a photo or video in Gallery.")
        } actions: {
            Button("Albums", systemImage: "square.grid.2x2") {
                GalleryMainWindow.openAlbums(using: openWindow)
            }
            .accessibilityIdentifier("gallery-viewer-albums")
        }
        .galleryOrnamentBackdrop(cornerRadius: 24)
    }
}

private struct GalleryViewerSceneAnchor: UIViewRepresentable {
    let initialSize: CGSize
    let minimumSize: CGSize
    let maximumSize: CGSize
    let attach: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> AnchorView { AnchorView() }

    func updateUIView(_ view: AnchorView, context: Context) {
        view.initialSize = initialSize
        view.minimumSize = minimumSize
        view.maximumSize = maximumSize
        view.attach = attach
        view.attachToScene()
    }

    final class AnchorView: UIView {
        var initialSize = CGSize.zero
        var minimumSize = CGSize.zero
        var maximumSize = CGSize.zero
        var attach: ((UIWindowScene) -> Void)?
        private weak var configuredScene: UIWindowScene?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachToScene()
        }

        func attachToScene() {
            guard let scene = window?.windowScene else { return }
            attach?(scene)
            guard configuredScene !== scene, initialSize.width > 0 else { return }
            configuredScene = scene
            // Configure once: later swipes and layout updates must preserve the
            // height the user chose with the resize handle.
            scene.requestGeometryUpdate(.Vision(size: initialSize,
                minimumSize: minimumSize, maximumSize: maximumSize,
                resizingRestrictions: .freeform)) { [weak self] error in
                // A scene that is still opening can reject an early request.
                // Allow a later attachment update to retry instead of marking
                // that scene as permanently configured.
                self?.configuredScene = nil
                let error = error as NSError
                Logger(subsystem: "com.llucid.simplevisiongallery", category: "Gallery")
                    .error("Gallery window resize unavailable: domain=\(GalleryLogRedaction.token(error.domain), privacy: .private) code=\(error.code, privacy: .public)")
            }
        }
    }
}

private struct GalleryViewerLoadKey: Equatable {
    let assetID: String?
    let modified: Date?
    let spatial: Bool
    var sharpEnabled = false
}

private struct GallerySharpComparisonKey: Equatable {
    let presentationToken: UUID
    let photoKey: String
}

private struct GalleryViewerPane: View {
    @ObservedObject var session: GalleryViewerSession
    @Binding var moveTarget: GalleryViewerMoveTarget?
    @Binding var moreSessionID: UUID?
    @Binding var morePopoverCovered: Bool
    @Binding var vaultTransfer: GalleryVaultTransferRequest?
    @Binding var showingVault: Bool
    @Binding var vaultMessage: String?
    @Binding var vaultAlbumRetryIDs: [UUID]
    let vaultCovered: Bool
    let privacyCovered: Bool
    let width: CGFloat
    let minimumMediaHeight: CGFloat
    let backingYaw: Double
    let backingPitch: Double
    let ornamentAnchor: UnitPoint3D
    let canArrange: Bool
    let arrange: () -> Void
    let duplicate: () -> Void
    @ObservedObject private var store = GalleryViewerStore.shared
    @ObservedObject private var vault = GalleryVaultService.shared
    @ObservedObject private var deleteQueue = GalleryDeleteQueue.shared
    @Environment(\.openWindow) private var openWindow
    @State private var media = GalleryViewerMedia()
    @State private var spatialEnabled = true
    @State private var sharpDisplayActive = true
    @State private var sharpERPPhotoKey: String?
    @State private var sharpDisplayAttempt = 0
    @AppStorage(GalleryViewerPreferences.experimentalSharpViewerKey)
    private var experimentalSharpViewerEnabled = GalleryViewerPreferences.defaultExperimentalSharpViewerEnabled
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    private var sharp: ExperimentalSharpCoordinator { .shared }
    private var nativeSpatialEnabled: Bool { spatialEnabled && !experimentalSharpViewerEnabled }
    @State private var sharpComparisonKey: GallerySharpComparisonKey?
    @State private var inlineAppleComparison = false
    @State private var actionError: String?
    @StateObject private var sharing = GalleryShareController()
    @State private var pendingDelete: GalleryViewerDeleteTarget?
    @State private var loadedKey: GalleryViewerLoadKey?
    @AppStorage(GalleryViewerPreferences.prefetchWindowKey)
    private var prefetchWindow = GalleryViewerPreferences.defaultPrefetchWindow
    @AppStorage(GalleryViewerPreferences.backwardPrefetchWindowKey)
    private var backwardPrefetchWindow = GalleryViewerPreferences.defaultBackwardPrefetchWindow
    @AppStorage(GalleryViewerPreferences.loopVideosKey) private var loopVideos = false
    @Environment(\.scenePhase) private var scenePhase

    private var loadKey: GalleryViewerLoadKey {
        GalleryViewerLoadKey(assetID: session.currentItem?.localIdentifier,
            modified: session.currentItem?.modificationDate, spatial: nativeSpatialEnabled,
            sharpEnabled: experimentalSharpViewerEnabled)
    }

    private var activeSharpComparisonKey: GallerySharpComparisonKey? {
        guard experimentalSharpViewerEnabled,
              let key = sharpComparisonKey,
              key.presentationToken == sharp.presentationToken,
              key.photoKey == session.currentItem?.cacheKey else { return nil }
        return key
    }

    private var comparisonImageEntity: Entity? {
        let inlineComparison = inlineAppleComparison && sharp.portalAsset(owner: session.id,
            photoKey: session.currentItem?.cacheKey) != nil
        return activeSharpComparisonKey == nil && !inlineComparison ? nil : media.sharpComparisonEntity
    }

    private var inlinePortalAsset: BakedSharpPortal? {
        guard experimentalSharpViewerEnabled, !vaultCovered,
              session.currentItem?.mediaType == .image,
              session.currentItem?.isSharpScene != true else { return nil }
        return sharp.portalAsset(owner: session.id, photoKey: session.currentItem?.cacheKey)
    }

    private struct InlineDisplayRequest: Equatable {
        let photoKey: String
        let attempt: Int
    }

    private func wantsInlinePortal(for item: GalleryMediaItem) -> Bool {
        !item.isSharpScene && experimentalSharpViewerEnabled && sharpDisplayActive && scenePhase == .active &&
            !vaultCovered && item.mediaType == .image && session.currentItem?.cacheKey == item.cacheKey &&
            sharpERPPhotoKey != item.cacheKey
    }

    private var inlineDisplayRequest: InlineDisplayRequest? {
        guard let item = session.currentItem, wantsInlinePortal(for: item),
              !sharp.inlinePortalBlocked(for: session.id),
              loadedKey == loadKey || sharp.hasPortalPreparation(for: item) else { return nil }
        return InlineDisplayRequest(photoKey: item.cacheKey, attempt: sharpDisplayAttempt)
    }

    private func startInlinePortal(for item: GalleryMediaItem) async {
        await sharp.startInlinePortal(item: item, owner: session.id, media: media) {
            wantsInlinePortal(for: item)
        }
    }

    private var inlineComparisonPhotoKey: String? {
        inlineAppleComparison && inlinePortalAsset != nil ? session.currentItem?.cacheKey : nil
    }

    private var upcomingAssets: [GalleryMediaItem] {
        session.upcomingItems(limit: GalleryViewerPreferences.boundedPrefetchWindow(prefetchWindow))
    }

    private var precedingAssets: [GalleryMediaItem] {
        session.precedingItems(limit: min(GalleryViewerPreferences.backwardPrefetchWindowRange.upperBound,
            max(GalleryViewerPreferences.backwardPrefetchWindowRange.lowerBound, backwardPrefetchWindow)))
    }

    private var prefetchAssets: [GalleryMediaItem] {
        (upcomingAssets + precedingAssets).filter { !$0.isSharpScene }
    }

    private var sharpPrefetchItems: [GalleryMediaItem] {
        guard experimentalSharpViewerEnabled else { return [] }
        return [session.currentItem, upcomingAssets.first { $0.mediaType == .image && !$0.isSharpScene },
                precedingAssets.first { $0.mediaType == .image && !$0.isSharpScene }]
            .compactMap { $0 }.filter { $0.mediaType == .image && !$0.isSharpScene }
    }

    private var prefetchKeys: [GalleryViewerLoadKey] {
        prefetchAssets.map {
            GalleryViewerLoadKey(assetID: $0.localIdentifier, modified: $0.modificationDate, spatial: true)
        }
    }

    private func refreshPrefetch() {
        if experimentalSharpViewerEnabled { refreshSharpPrefetch() }
        guard scenePhase == .active else {
            return
        }
        // Keep a matching in-flight lookahead alive until load promotes it.
        guard loadedKey == loadKey, !media.isLoading else { return }
        media.prefetch(items: prefetchAssets)
    }

    private func refreshSharpPrefetch() {
        sharp.setViewerActive(owner: session.id, active: scenePhase == .active,
                              enabled: experimentalSharpViewerEnabled)
        guard experimentalSharpViewerEnabled, scenePhase == .active else { return }
        sharp.updatePrefetch(owner: session.id, items: sharpPrefetchItems,
                             ready: loadedKey == loadKey && !media.isLoading)
    }

    private var mediaAspectRatio: Double? {
        let assetRatio = session.currentItem.flatMap { item -> Double? in
            guard item.pixelWidth > 0, item.pixelHeight > 0 else { return nil }
            return Double(item.pixelWidth) / Double(item.pixelHeight)
        }
        return media.aspectRatio ?? assetRatio
    }

    private var mediaSurfaceCovered: Bool {
        moveTarget != nil || pendingDelete != nil || vaultCovered
    }

    private var verticalClearance: CGFloat {
        GalleryViewerLayout.clearance(aspectRatio: mediaAspectRatio, isVideo: session.currentItem?.mediaType == .video)
    }

    private var preferredMediaHeight: CGFloat {
        guard let ratio = mediaAspectRatio, ratio.isFinite, ratio > 0 else { return minimumMediaHeight }
        return min(GalleryViewerLayout.maximumMediaHeight,
            max(minimumMediaHeight, width / ratio + (media.isSpatialVideo ? 160 : 0)))
    }

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { geometry in
                mediaStage(height: geometry.size.height)
                    .frame(width: width, height: geometry.size.height)
                    .background {
                        GalleryViewerBacking(aspectRatio: media.player == nil ? media.aspectRatio : nil,
                            yawDegrees: backingYaw, pitchDegrees: backingPitch,
                            showsMatte: comparisonImageEntity == nil && media.imageEntity == nil)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .contentShape(Rectangle())
                    .simultaneousGesture(DragGesture(minimumDistance: 45).onEnded { drag in
                        if session.currentItem?.mediaType == .video && drag.startLocation.y > geometry.size.height - 100 { return }
                        guard abs(drag.translation.width) > abs(drag.translation.height) * 1.4 else { return }
                        actionError = nil
                        if drag.translation.width < 0 { store.next(session.id) }
                        else { store.previous(session.id) }
                    })
                    .accessibilityIdentifier("gallery-viewer-media")
            }
            .frame(minHeight: minimumMediaHeight, idealHeight: preferredMediaHeight, maxHeight: .infinity)
            // The matching window budget preserves media size while keeping projection clearance.
            .padding(.top, verticalClearance)
            .padding(.bottom, verticalClearance + GalleryViewerLayout.bottomClearance)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .top)
        .gallerySharing(sharing)
        .ornament(attachmentAnchor: .scene(ornamentAnchor), contentAlignment: .top) {
            GalleryViewerDock(width: width) {
                controls
            } details: {
                VStack(alignment: .leading, spacing: 4) {
                    viewerDetails
                    if deleteQueue.pendingCount + store.pendingFileTransfers > 0 {
                        Text("\(deleteQueue.pendingCount + store.pendingFileTransfers) pending")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("gallery-viewer-delete-pending-count")
                    }
                    if deleteQueue.photosUnresponsive {
                        Text("Photos hasn’t responded yet. The operation remains pending.")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("gallery-viewer-photos-pending")
                    }
                    if experimentalSharpViewerEnabled, sharp.statusOwner == session.id {
                        if let message = sharp.status {
                            ProgressView(message).font(.caption)
                                .accessibilityIdentifier("gallery-sharp-progress")
                        }
                        if let error = sharp.error {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout.bold()).foregroundStyle(.red)
                                .accessibilityIdentifier("gallery-sharp-error")
                        }
                    }
                    if let actionError {
                        Text(actionError).font(.caption).foregroundStyle(.red).lineLimit(2)
                    } else if let errorMessage = store.fileTransferError ?? deleteQueue.errorMessage {
                        Text(errorMessage).font(.caption).foregroundStyle(.red).lineLimit(2)
                    } else if (activeSharpComparisonKey != nil || inlineAppleComparison),
                              let message = media.sharpComparisonStatus {
                        Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else if inlineAppleComparison && comparisonImageEntity == nil {
                        ProgressView("Preparing Apple Spatial Scene…").font(.caption)
                    } else if let message = media.status {
                        Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    sharpControls
                }
            }
        }
        .task(id: loadKey) {
            guard !Task.isCancelled else { return }
            let requestedKey = loadKey
            loadedKey = nil
            sharp.retireForNavigation(owner: session.id, photoKey: session.currentItem?.cacheKey)
            if experimentalSharpViewerEnabled { refreshSharpPrefetch() }
            if !experimentalSharpViewerEnabled {
                clearSharpComparison()
                await sharp.cancelAndWait(owner: session.id, reason: .disabled)
                guard !Task.isCancelled, requestedKey == loadKey else { return }
            }
            media.setSpatialImagePrefetch(!experimentalSharpViewerEnabled)
            media.prefetch(items: prefetchAssets, excludingCurrent: session.currentItem,
                preserving: session.currentItem)
            if let item = session.currentItem {
                if item.isSharpScene { media.cancel() }
                else { await media.load(item: item, spatialEnabled: nativeSpatialEnabled) }
            } else { media.cancel() }
            guard !Task.isCancelled, requestedKey == loadKey else { return }
            loadedKey = requestedKey
            if inlineDisplayRequest != nil, let item = session.currentItem {
                await startInlinePortal(for: item)
            }
            guard !Task.isCancelled, requestedKey == loadKey else { return }
            refreshPrefetch()
        }
        .task(id: inlineDisplayRequest) {
            guard !Task.isCancelled, let request = inlineDisplayRequest,
                  let item = session.currentItem, item.cacheKey == request.photoKey else { return }
            sharp.setViewerActive(owner: session.id, active: true, enabled: experimentalSharpViewerEnabled)
            await startInlinePortal(for: item)
            if !Task.isCancelled { refreshSharpPrefetch() }
        }
        .task(id: sharp.memoryWarningGeneration) {
            guard experimentalSharpViewerEnabled, sharp.memoryWarningGeneration > 0 else { return }
            // Navigation can submit fresh demand sooner. An idle pane resumes once
            // pressure has settled, subject to the coordinator's unload/upload gates.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            refreshSharpPrefetch()
        }
        .task(id: activeSharpComparisonKey) {
            guard let key = activeSharpComparisonKey, let item = session.currentItem,
                  key.photoKey == item.cacheKey, !Task.isCancelled else { return }
            guard await sharp.beginComparison(owner: session.id) else { return }
            await media.loadSharpComparison(for: item)
        }
        .task(id: inlineComparisonPhotoKey) {
            guard inlineComparisonPhotoKey != nil, let item = session.currentItem, !Task.isCancelled else { return }
            guard await sharp.beginComparison(owner: session.id) else { return }
            await media.loadSharpComparison(for: item)
        }
        .onDisappear {
            sharp.unregisterViewer(owner: session.id)
            clearSharpComparison()
            sharp.closeInlinePortal(owner: session.id)
            if experimentalSharpViewerEnabled { sharp.cancel(owner: session.id, reason: .disappeared) }
            loadedKey = nil
            media.cancel()
            if moveTarget?.sessionID == session.id { moveTarget = nil }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background { sharp.backgroundViewer(owner: session.id) }
            media.setSceneActive(phase == .active)
            if phase != .active, inlineAppleComparison { clearSharpComparison() }
            refreshPrefetch()
        }
        .onChange(of: loopVideos, initial: true) { _, enabled in
            media.setVideoLooping(enabled)
        }
        .onChange(of: moveTarget != nil || pendingDelete != nil || vaultCovered, initial: true) { _, covered in
            media.setPresentationCovered(covered)
        }
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked {
                if moveTarget?.vaultRecordID != nil { moveTarget = nil }
                if let target = pendingDelete, case .vault = target.item { pendingDelete = nil }
                sharing.tearDown()
                vaultMessage = nil
                vaultAlbumRetryIDs = []
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .galleryVaultWillLock)) { _ in
            clearSharpComparison()
            sharp.closeInlinePortal(owner: session.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .galleryVaultDidHideItems)) { note in
            let ids = note.userInfo?["sourceIdentifierSet"] as? Set<String> ?? []
            if let id = session.currentItem?.localIdentifier, ids.contains(id) {
                clearSharpComparison()
                sharp.closeInlinePortal(owner: session.id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .galleryPhotosAccessDidRevoke)) { _ in
            clearSharpComparison()
            sharp.closeInlinePortal(owner: session.id)
            sharing.tearDown()
        }
        .onChange(of: prefetchKeys) { _, _ in refreshPrefetch() }
        .onChange(of: media.isLoading) { _, loading in
            if experimentalSharpViewerEnabled, !loading { refreshSharpPrefetch() }
        }
        .onChange(of: sharpPrefetchItems.map(\.cacheKey)) { _, _ in
            if experimentalSharpViewerEnabled { refreshSharpPrefetch() }
        }
        .onChange(of: experimentalSharpViewerEnabled) { _, enabled in
            if !enabled { sharpDisplayActive = false }
            refreshSharpPrefetch()
            media.setSpatialImagePrefetch(!enabled)
            if !enabled {
                clearSharpComparison()
                sharp.closeInlinePortal(owner: session.id)
                sharp.cancel(owner: session.id, reason: .disabled)
            }
        }
        .onChange(of: sharp.presentationToken) { _, token in
            if let key = sharpComparisonKey, key.presentationToken != token {
                clearSharpComparison()
            }
        }
        .onChange(of: session.currentItem?.cacheKey) { _, photoKey in
            clearSharpComparison()
            if sharpERPPhotoKey != photoKey { sharpERPPhotoKey = nil }
            sharp.retireForNavigation(owner: session.id, photoKey: photoKey)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            clearSharpComparison()
        }
        .onChange(of: session.currentItem?.localIdentifier) { _, newID in
            if let target = moveTarget, target.sessionID == session.id,
               target.assetID != newID { moveTarget = nil }
        }
        .alert(item: $pendingDelete) { target in
            switch target.item {
            case let .photos(asset):
                return Alert(title: Text("Delete permanently from Photos?"),
                    message: Text("This item will be removed from the Photos library and cannot be recovered from the Recycle Bin."),
                    primaryButton: .destructive(Text("Delete Permanently")) {
                        deleteQueue.enqueuePermanentPhotosDelete(asset: asset,
                            sourceAlbumID: target.sourceAlbumID, sessionID: target.sessionID)
                        pendingDelete = nil
                    },
                    secondaryButton: .cancel())
            case let .vault(recordID):
                return Alert(title: Text("Delete permanently from Private Vault Recycle Bin?"),
                    message: Text("This item will be permanently deleted and cannot be undone."),
                    primaryButton: .destructive(Text("Delete Permanently")) {
                        deleteQueue.enqueuePermanentVaultDelete(recordID: recordID, sessionID: target.sessionID)
                        pendingDelete = nil
                    },
                    secondaryButton: .cancel())
            case let .filesystem(record):
                return Alert(title: Text("Delete this file?"),
                    message: Text("\(record.filename) will be permanently deleted if Trash is unavailable."),
                    primaryButton: .destructive(Text("Move to Trash")) {
                        pendingDelete = nil
                        store.enqueueFileTransfer(.filesystem(record), copying: false) {
                            try await GalleryFilesystemAlbumService.shared.delete(record)
                            NotificationCenter.default.post(name: .galleryFilesystemDidRemoveItems,
                                object: nil, userInfo: ["sourceIdentifierSet": Set([record.id])])
                        }
                    }, secondaryButton: .cancel())
            }
        }
    }

    private var viewerDetails: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(session.albumTitle).font(.title3.weight(.semibold)).lineLimit(1)
                Text(session.count == 0 ? "Album is empty" : "\(session.position) of \(session.count)")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(LensLabTheme.mutedInk)
            }
            Spacer()
            Button {
                GalleryMainWindow.openAlbums(using: openWindow)
            } label: {
                GalleryViewerActionLabel(title: "Albums", symbol: "square.grid.2x2")
            }
            .buttonStyle(.plain)
            .galleryHoverLabel("Open albums")
            .accessibilityIdentifier("gallery-viewer-albums")
            GalleryVaultSessionButton()
            Button {
                // Raised native media can cover even an ordinary SwiftUI menu.
                media.setPresentationCovered(true)
                morePopoverCovered = true
                moreSessionID = session.id
            } label: {
                Label("More slideshow actions", systemImage: "ellipsis")
            }
            .labelStyle(.iconOnly)
            .galleryHoverLabel("More")
            .accessibilityIdentifier("gallery-viewer-more")
            .popover(isPresented: Binding(
                get: { moreSessionID == session.id },
                set: { if !$0 { moreSessionID = nil } }
            )) {
                VStack(alignment: .leading, spacing: 12) {
                    Button("Shuffle", systemImage: "shuffle") {
                        store.shuffle(session.id)
                        moreSessionID = nil
                    }
                    .disabled(session.count < 2)
                    if let record = session.currentItem?.filesystemRecord {
                        GalleryFilesystemInfoButton(record: record)
                    }
                    if let asset = session.currentAsset {
                        Button("Move to Private Vault", systemImage: "lock") {
                            moreSessionID = nil
                            vaultTransfer = .queuedItem(asset, destination: nil,
                                sourceAlbumID: session.sourceAlbumID, sessionID: session.id)
                        }
                    }
                    if let record = session.currentItem?.vaultRecord {
                        if GalleryVaultRecycleBin.contains(record) {
                            Button("Put Back", systemImage: "arrow.uturn.backward") {
                                moreSessionID = nil
                                performVaultPutBack(recordID: record.id)
                            }
                        }
                        Button("Restore to Photos", systemImage: "lock.open") {
                            moreSessionID = nil
                            let id = record.id
                            showingVault = true
                            vaultMessage = nil
                            vaultAlbumRetryIDs = []
                            Task { @MainActor in
                                do {
                                    try await vault.restore(recordID: id)
                                    vaultMessage = "Restored to Photos."
                                } catch {
                                    if vault.isUnlocked {
                                        vaultMessage = error.localizedDescription
                                        if let failure = error as? GalleryVaultTransferError,
                                           case .albumUnavailable = failure { vaultAlbumRetryIDs = [id] }
                                    }
                                }
                            }
                        }
                        .disabled(vault.isBusy)
                    }
                    Button("Private Vault", systemImage: "lock") { moreSessionID = nil; showingVault = true }
                    Button("Share", systemImage: "square.and.arrow.up") {
                        moreSessionID = nil
                        if let asset = session.currentAsset { sharing.start(assets: [asset]) }
                    }
                    .disabled(session.currentAsset == nil || sharing.isPreparing)
                }
                .labelStyle(.titleAndIcon)
                .padding(20)
                .galleryLightBackdrop(cornerRadius: 24)
                .onDisappear { morePopoverCovered = false }
            }
            Button(action: duplicate) {
                GalleryViewerActionLabel(title: "New", symbol: "rectangle.on.rectangle")
            }
            .labelStyle(.iconOnly)
            .disabled(session.currentItem == nil)
            .buttonStyle(.plain)
            .accessibilityLabel("Open another slideshow")
            .galleryHoverLabel("Open another slideshow")
            .accessibilityIdentifier("gallery-viewer-duplicate")
            Button(action: arrange) {
                GalleryViewerActionLabel(title: "Pair", symbol: "rectangle.split.2x1")
            }
            .labelStyle(.iconOnly)
            .disabled(!canArrange)
            .buttonStyle(.plain)
            .accessibilityLabel("Arrange side by side")
            .galleryHoverLabel("Arrange side by side")
            .accessibilityIdentifier("gallery-viewer-arrange")
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private func mediaStage(height: CGFloat) -> some View {
        ZStack {
            // Two overlapping RealityViews hide native photos on visionOS.
            // Keep the video host stable across videos, and unmount it for images.
            if session.currentItem?.mediaType == .video {
                GallerySpatialVideoView(
                    player: media.isSpatialVideo ? media.player : nil,
                    component: media.isSpatialVideo ? media.spatialVideoComponent : nil,
                    currentCovered: mediaSurfaceCovered,
                    lookahead: media.spatialVideoLookahead,
                    isCurrentPlayer: media.ownsSpatialVideoSurface,
                    onLookaheadDidAttach: media.spatialVideoLookaheadDidAttach,
                    onLookaheadDidFit: media.spatialVideoLookaheadDidFit,
                    onLookaheadDidDetach: { [weak media] lookahead, entity in
                        media?.spatialVideoLookaheadDidDetach(lookahead, entity: entity)
                    },
                    onSurfaceAttached: media.videoSurfaceDidAttach,
                    onSurfaceDetached: media.videoSurfaceDidDetach,
                    onPlaybackRequest: media.requestVideoPlayback,
                    registerHostCleanup: media.registerSpatialVideoHost,
                    unregisterHostCleanup: media.unregisterSpatialVideoHost,
                    initialYawDegrees: Float(backingYaw), initialPitchDegrees: Float(backingPitch))
                    .allowsHitTesting(!mediaSurfaceCovered && media.isSpatialVideo && media.player != nil)
                    .accessibilityHidden(!(media.isSpatialVideo && media.player != nil))
            }

            mediaStageContent(height: height)
        }
    }

    @ViewBuilder
    private func mediaStageContent(height: CGFloat) -> some View {
        if moveTarget != nil || pendingDelete != nil || vaultCovered {
            // Only More may retain flat context; privacy and mutation covers always stay blank.
            if GalleryMorePreviewPolicy.canShow(sessionID: session.id, moreSessionID: moreSessionID,
                previewItemKey: media.menuPreviewKey, currentItemKey: session.currentItem?.cacheKey,
                privacyCovered: privacyCovered || moveTarget != nil || pendingDelete != nil),
               let preview = media.menuPreview {
                GalleryViewerMenuPreview(image: preview)
            } else { Color.black }
        } else if session.currentItem == nil {
            ContentUnavailableView("No items left", systemImage: "photo",
                description: Text("Moved items stay in their destination album."))
        } else if let record = session.currentItem?.filesystemRecord, record.mediaKind == .sharpScene {
            SharpSceneArchivePreview(record: record, owner: session.id, media: media)
        } else if inlinePortalAsset != nil, inlineAppleComparison,
                  let entity = comparisonImageEntity {
            GalleryRealityImage(entity: entity, initialYawDegrees: Float(backingYaw),
                initialPitchDegrees: Float(backingPitch))
        } else if let portal = inlinePortalAsset,
                  let token = sharp.portalToken(owner: session.id, photoKey: session.currentItem?.cacheKey) {
            SharpPortalRealityView(portal: portal, initialYawDegrees: Float(backingYaw),
                initialPitchDegrees: Float(backingPitch),
                beforeUpload: { try sharp.beginPortalUpload(token: token) },
                onFinish: { sharp.portalReady(token: token, result: $0, uploadMs: $1) },
                onFailure: { sharp.inlinePortalFailed(owner: session.id, token: token, message: $0) })
                .id(token)
        } else if media.isLoading {
            ProgressView("\(session.currentItem?.mediaType == .video ? "Loading video" : "Preparing photo")…")
                .tint(.white).foregroundStyle(.white)
        } else if let player = media.player, media.error == nil {
            if media.isSpatialVideo {
                if media.spatialVideoComponent?.avPlayer === player {
                    Color.clear
                } else {
                    ProgressView("Preparing video…").tint(.white).foregroundStyle(.white)
                }
            } else {
                GalleryNativeVideoPlayer(player: player,
                    onSurfaceAttached: media.videoSurfaceDidAttach,
                    onSurfaceDetached: media.videoSurfaceDidDetach)
            }
        } else if comparisonImageEntity == nil, let image = media.fallbackImage {
            Image(uiImage: image).resizable().scaledToFit()
                .frame(width: width, height: height)
        } else if let entity = comparisonImageEntity ?? media.imageEntity {
            GalleryRealityImage(entity: entity, initialYawDegrees: Float(backingYaw),
                initialPitchDegrees: Float(backingPitch))
        } else {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                Text(media.error ?? "Unable to load this item.")
                    .multilineTextAlignment(.center).font(.callout)
                Button("Retry") {
                    Task {
                        if let item = session.currentItem {
                            await media.load(item: item, spatialEnabled: nativeSpatialEnabled)
                        }
                    }
                }
            }
            .padding(24).foregroundStyle(.white)
        }
    }

    private var controls: some View {
        return GalleryViewerControlBar(presentsBackdrop: false) {
            Button {
                actionError = nil
                store.previous(session.id)
            } label: {
                Label("Previous", systemImage: "chevron.left")
            }
            .disabled(!session.canGoPrevious)
            .accessibilityIdentifier("gallery-viewer-previous")

            if session.currentItem?.mediaType == .image, session.currentItem?.isSharpScene != true {
                if experimentalSharpViewerEnabled {
                    Button { toggleInlineSharp() } label: {
                        let showingSharp = sharpDisplayActive && sharpERPPhotoKey == nil
                        GalleryViewerActionLabel(title: showingSharp ? "Original" : "Spatial Scene",
                            symbol: showingSharp ? "photo" : "cube")
                    }
                    .accessibilityLabel(sharpDisplayActive && sharpERPPhotoKey == nil ? "Show original" : "Show spatial scene")
                    .accessibilityIdentifier("gallery-viewer-spatial")
                    .accessibilityValue(inlinePortalAsset == nil ? "Original" :
                        (inlineAppleComparison ? "Apple Spatial Scene" : "SHARP Portal"))
                    .contextMenu {
                        Button("Normal 2D Spatial Scene (SHARP)") { startSharp(.portal) }
                        Button("Treat as 180° Equirectangular (ERP)") { startSharp(.immersive, preset: .highPPD) }
                    }
                } else {
                    Button { spatialEnabled.toggle() } label: {
                        GalleryViewerActionLabel(title: spatialEnabled ? "Original" : "Spatial Scene",
                            symbol: spatialEnabled ? "photo" : "cube")
                    }
                    .accessibilityLabel(spatialEnabled ? "Show original" : "Show spatial scene")
                    .accessibilityIdentifier("gallery-viewer-spatial")
                    .accessibilityValue(media.isShowingSpatial ? "Spatial Scene" : "Original")
                }
            }
            if session.currentItem?.mediaType == .video {
                Button { loopVideos.toggle() } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "repeat")
                            .font(.system(size: 21, weight: .semibold))
                        Text(loopVideos ? "ON" : "OFF")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .frame(width: 52, height: 56)
                    .foregroundStyle(loopVideos ? Color.black : Color.white)
                    .background(loopVideos ? Color.white : Color.black.opacity(0.25),
                        in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.white.opacity(loopVideos ? 1 : 0.45), lineWidth: 1)
                    }
                }
                .accessibilityLabel("Loop video")
                .accessibilityIdentifier("gallery-viewer-loop")
                .accessibilityValue(loopVideos ? "On" : "Off")
                .accessibilityAddTraits(loopVideos ? .isSelected : [])
            }

            if !isVaultItemInRecycleBin {
                Button {
                    if let record = session.currentItem?.vaultRecord {
                        actionError = nil
                        media.setPresentationCovered(true)
                        moveTarget = GalleryViewerMoveTarget(sessionID: session.id,
                            assetID: session.currentItem?.localIdentifier ?? "vault:\(record.id.uuidString)",
                            vaultRecordID: record.id, sourceAlbumID: session.sourceAlbumID)
                    } else if let assetID = session.currentAsset?.localIdentifier {
                        actionError = nil
                        // Capture playback intent before dismantling the media surface.
                        media.setPresentationCovered(true)
                        moveTarget = GalleryViewerMoveTarget(sessionID: session.id, assetID: assetID,
                            sourceAlbumID: session.sourceAlbumID)
                    } else if let record = session.currentItem?.filesystemRecord {
                        actionError = nil
                        media.setPresentationCovered(true)
                        moveTarget = GalleryViewerMoveTarget(sessionID: session.id, assetID: record.id,
                            filesystemRecordID: record.id, sourceAlbumID: session.sourceAlbumID)
                    }
                } label: { Label("Move", systemImage: "arrowshape.turn.up.right") }
                .disabled(session.currentItem == nil)
                .accessibilityIdentifier("gallery-viewer-move")
            }

            Button {
                actionError = nil
                if let record = session.currentItem?.vaultRecord {
                    if GalleryVaultRecycleBin.contains(record) {
                        media.setPresentationCovered(true)
                        pendingDelete = GalleryViewerDeleteTarget(item: .vault(record.id), sessionID: session.id)
                    } else {
                        deleteQueue.enqueueVaultRecycle(recordID: record.id, sessionID: session.id)
                    }
                    return
                }
                if let record = session.currentItem?.filesystemRecord {
                    media.setPresentationCovered(true)
                    pendingDelete = GalleryViewerDeleteTarget(item: .filesystem(record), sessionID: session.id)
                    return
                }
                guard let item = session.currentItem, let asset = item.photosAsset else { return }
                if isInRecycleBin {
                    media.setPresentationCovered(true)
                    pendingDelete = GalleryViewerDeleteTarget(item: .photos(asset),
                        sessionID: session.id, sourceAlbumID: session.albumID)
                    return
                }
                deleteQueue.enqueueRecycle(item: item, sourceAlbumID: session.sourceAlbumID, sessionID: session.id)
            } label: {
                Label(isFilesystemItem ? "Delete File" : (isPermanentDelete ? "Delete Permanently" : "Move to Recycle Bin"),
                    systemImage: isFilesystemItem ? "trash" : (isPermanentDelete ? "trash.slash" : "trash"))
            }
            .disabled(session.currentItem == nil)
            .accessibilityLabel(isFilesystemItem ? "Delete File" : (isPermanentDelete ? "Delete Permanently" : "Move to Recycle Bin"))
            .accessibilityIdentifier("gallery-viewer-recycle")
            .accessibilityHint(isFilesystemItem ? "Moves this file to Trash after confirmation." : (isPermanentDelete ? "Permanently deletes this item after confirmation." : "Moves this item to the Recycle Bin."))

            Button {
                actionError = nil
                store.next(session.id)
            } label: {
                Label("Next", systemImage: "chevron.right")
            }
            .disabled(session.currentItem == nil)
            .accessibilityIdentifier("gallery-viewer-next")
        }

    }

    private var isInRecycleBin: Bool {
        GalleryRecycleBin.isRecycleBinTitle(session.albumTitle)
    }

    @ViewBuilder
    private var sharpControls: some View {
        if experimentalSharpViewerEnabled, inlinePortalAsset != nil {
            Divider()
            HStack(spacing: 8) {
                Button(inlineAppleComparison ? "Show SHARP" : "Compare Apple") {
                    if inlineAppleComparison {
                        clearSharpComparison()
                    } else {
                        inlineAppleComparison = true
                    }
                }
                .hoverEffect(.highlight)
                .accessibilityIdentifier("gallery-sharp-inline-compare")
                Button("Original") { toggleInlineSharp() }
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("gallery-sharp-inline-close")
            }
        } else if experimentalSharpViewerEnabled, let token = sharp.presentationToken,
           let placement = sharp.controls(owner: session.id, photoKey: session.currentItem?.cacheKey) {
            Divider()
            GallerySharpControlBar(
                placement: placement,
                isComparing: activeSharpComparisonKey != nil,
                compare: toggleSharpComparison,
                close: {
                    clearSharpComparison()
                    sharp.close()
                })
                .id(token)
        }
    }

    private func startSharp(_ mode: SplatViewingMode, preset: ERP180RigPreset = .standard) {
        guard let item = session.currentItem, item.mediaType == .image, !item.isSharpScene, !vaultCovered else { return }
        clearSharpComparison()
        if mode == .portal {
            sharpERPPhotoKey = nil
            sharpDisplayActive = true
            sharpDisplayAttempt += 1
        } else if sharp.start(item: item, owner: session.id, mode: mode, preset: preset,
                             open: openImmersiveSpace, dismiss: dismissImmersiveSpace, media: media) {
            sharpERPPhotoKey = item.cacheKey
        }
    }

    private func toggleInlineSharp() {
        if sharpDisplayActive, sharpERPPhotoKey == nil {
            sharpDisplayActive = false
            clearSharpComparison()
            sharp.closeInlinePortal(owner: session.id)
        } else {
            startSharp(.portal)
        }
    }

    private func toggleSharpComparison() {
        if activeSharpComparisonKey != nil {
            clearSharpComparison()
        } else if let token = sharp.presentationToken,
                  let item = session.currentItem, item.mediaType == .image, !item.isSharpScene, !vaultCovered,
                  sharp.controls(owner: session.id, photoKey: item.cacheKey) != nil {
            sharpComparisonKey = GallerySharpComparisonKey(presentationToken: token, photoKey: item.cacheKey)
        }
    }

    private func clearSharpComparison() {
        inlineAppleComparison = false
        sharpComparisonKey = nil
        media.clearSharpComparison()
        sharp.endComparison(owner: session.id, media: media)
    }

    private var isVaultItem: Bool { session.currentItem?.vaultRecord != nil }
    private var isFilesystemItem: Bool { session.currentItem?.filesystemRecord != nil }
    private var isVaultItemInRecycleBin: Bool {
        session.currentItem?.vaultRecord.map(GalleryVaultRecycleBin.contains) ?? false
    }
    private var isPermanentDelete: Bool { isVaultItem ? isVaultItemInRecycleBin : isInRecycleBin }

    private func performVaultPutBack(recordID: UUID) {
        deleteQueue.enqueueVaultPutBack(recordID: recordID, sessionID: session.id)
    }
}

private struct GallerySharpControlBar: View {
    let placement: SharpHemispherePresentation
    let isComparing: Bool
    let compare: () -> Void
    let close: () -> Void

    private var scale: Float { placement.scaleMultiplier }
    private var distance: Float { placement.distanceOffsetMeters }
    @State private var showingScaleOptions = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                scaleControls
                sceneControls
            }
            VStack(spacing: 4) {
                scaleControls
                sceneControls
            }
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }

    private var scaleControls: some View {
        HStack(spacing: 2) {
            scaleStep("Decrease scale", symbol: "minus", amount: -0.25, atLimit: scale <= 0.25)
            Button {
                showingScaleOptions.toggle()
            } label: {
                Text(scaleTitle(scale))
                    .font(.callout.monospacedDigit())
                    .frame(minWidth: 54, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .hoverEffect(.highlight)
            .accessibilityLabel("Scale")
            .accessibilityValue(scaleTitle(scale))
            .accessibilityIdentifier("gallery-sharp-scale")
            .popover(isPresented: $showingScaleOptions) {
                VStack(spacing: 12) {
                    Slider(value: Binding(get: { scale }, set: setScale), in: 0.25...4) {
                        Text("Scale")
                    }
                    .accessibilityValue(scaleTitle(scale))
                    .frame(minHeight: 44)
                    HStack(spacing: 4) {
                        ForEach([Float(0.5), 1, 1.5, 2], id: \.self) { preset in
                            Button(scaleTitle(preset)) { setScale(preset) }
                        }
                        Button("Reset") { resetPlacement() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                .padding(16)
                .frame(width: 380)
                .galleryLightBackdrop(cornerRadius: 22)
            }
            scaleStep("Increase scale", symbol: "plus", amount: 0.25, atLimit: scale >= 4)
        }
    }

    private var sceneControls: some View {
        HStack(spacing: 4) {
            Button {
                adjustDistance(by: -0.25)
            } label: {
                GalleryViewerActionLabel(title: "Closer", symbol: "arrow.down.to.line")
            }
            .disabled(distance <= -0.25)
            .hoverEffect(.highlight)
            .accessibilityIdentifier("gallery-sharp-closer")

            Text(distanceTitle(distance))
                .font(.callout.monospacedDigit())
                .frame(minWidth: 56, minHeight: 44)
                .accessibilityLabel("Distance offset")
                .accessibilityValue(distanceTitle(distance))
                .accessibilityIdentifier("gallery-sharp-distance")

            Button {
                adjustDistance(by: 0.25)
            } label: {
                GalleryViewerActionLabel(title: "Farther", symbol: "arrow.up.to.line")
            }
            .disabled(distance >= 3)
            .hoverEffect(.highlight)
            .accessibilityIdentifier("gallery-sharp-farther")

            Button {
                placement.recenter(resetDistance: false)
            } label: {
                GalleryViewerActionLabel(title: "Recenter", symbol: "scope")
            }
            .hoverEffect(.highlight)
            .accessibilityIdentifier("gallery-sharp-recenter")

            Button(action: compare) {
                GalleryViewerActionLabel(title: isComparing ? "Show Original" : "Compare Apple",
                    symbol: isComparing ? "photo" : "cube.transparent")
            }
            .hoverEffect(.highlight)
            .accessibilityIdentifier("gallery-sharp-compare")

            Button(action: close) {
                GalleryViewerActionLabel(title: "Close", symbol: "xmark")
            }
            .hoverEffect(.highlight)
            .accessibilityIdentifier("gallery-sharp-close")
        }
    }

    private func scaleStep(_ title: String, symbol: String, amount: Float, atLimit: Bool) -> some View {
        Button {
            setScale(scale + amount)
        } label: {
            Image(systemName: symbol)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(atLimit)
        .hoverEffect(.highlight)
        .accessibilityLabel(title)
    }

    private func scaleTitle(_ value: Float) -> String {
        "\(value.formatted(.number.precision(.fractionLength(1...2))))×"
    }

    private func distanceTitle(_ value: Float) -> String {
        let rounded = (value * 100).rounded() / 100
        let sign = rounded > 0 ? "+" : ""
        return "\(sign)\(rounded.formatted(.number.precision(.fractionLength(1...2))))m"
    }

    private func setScale(_ value: Float) {
        placement.scaleMultiplier = value
    }

    private func adjustDistance(by amount: Float) {
        placement.distanceOffsetMeters += amount
    }

    private func resetPlacement() {
        placement.reset()
    }
}

private struct GalleryViewerMoveTarget: Identifiable {
    let sessionID: UUID
    let assetID: String
    var vaultRecordID: UUID? = nil
    var filesystemRecordID: String? = nil
    var sourceAlbumID: String? = nil
    var id: String { "\(sessionID.uuidString):\(assetID)" }
}

// Bind a confirmation to the originally displayed item even if the cursor moves.
private struct GalleryViewerDeleteTarget: Identifiable {
    enum Item {
        case photos(PHAsset)
        case vault(UUID)
        case filesystem(GalleryFilesystemMediaRecord)
    }
    let item: Item
    let sessionID: UUID
    var sourceAlbumID: String? = nil
    var id: String {
        switch item {
        case let .photos(asset): asset.localIdentifier
        case let .vault(id): "vault:\(id.uuidString)"
        case let .filesystem(record): record.id
        }
    }
}

private struct GalleryViewerMoveSheet: View {
    let sessionID: UUID
    let assetID: String
    let vaultRecordID: UUID?
    let filesystemRecordID: String?
    let sourceAlbumID: String?
    let moveToVault: (GalleryVaultTransferRequest) -> Void
    @ObservedObject private var store = GalleryViewerStore.shared
    @ObservedObject private var albumEmptiness = GalleryVirtualLibraryIndex.shared
    @ObservedObject private var vault = GalleryVaultService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var copyMode = false
    @State private var vaultAlbums = false
    @State private var vaultDestinations: [GalleryVaultAlbum] = []
    @State private var newAlbumName = ""
    @State private var error: String?

    private var availableAlbums: [GalleryAlbum] {
        store.albums.filter { vault.isUnlocked || $0.visibleWithLockedVault(emptyAlbumIDs: albumEmptiness.emptyAlbumIDs) }
    }

    private var showingVaultDestinations: Bool { vaultAlbums }

    private var destinations: [GalleryAlbum] {
        let recentIDs = Set(query.isEmpty ? recentDestinations.map(\.id) : [])
        let currentItem = store.session(sessionID)?.currentItem
        return GalleryAlbumSearch.filter(availableAlbums.filter {
            $0.id != store.session(sessionID)?.albumID
                && ($0.filesystemAlbum?.isAvailable == true || $0.collection?.canPerform(.addContent) == true)
                && (currentItem?.isSharpScene != true || $0.filesystemAlbum != nil)
                && !GalleryRecycleBin.isRecycleBin($0)
                && !recentIDs.contains($0.id)
        }, query: query)
    }

    private var recentDestinations: [GalleryAlbum] {
        let item = store.session(sessionID)?.currentItem
        return GalleryMoveHistory.shared.recentAlbums(from: availableAlbums,
            excluding: store.session(sessionID)?.albumID)
            .filter {
                !GalleryRecycleBin.isRecycleBin($0)
                    && ($0.filesystemAlbum?.isAvailable == true || $0.collection?.canPerform(.addContent) == true)
                    && (item?.isSharpScene != true || $0.filesystemAlbum != nil)
            }
    }

    private var recentVaultDestinations: [GalleryVaultAlbum] {
        GalleryMoveHistory.shared.recentVaultAlbums(from: vaultDestinations, excluding: sourceAlbumID)
    }

    var body: some View {
        NavigationStack {
            List {
                GalleryVaultAlbumsToggle(isOn: $vaultAlbums)
                    .disabled(store.session(sessionID)?.currentItem?.isSharpScene == true)
                if store.session(sessionID)?.currentItem?.isSharpScene == true {
                    Text("SHARP scenes can only move or copy between filesystem albums.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Copy", isOn: $copyMode)
                Section(showingVaultDestinations ? "Create a Private Vault album" : "Create an album") {
                    TextField("Album name", text: $newAlbumName)
                    Button(copyMode ? "Create and Copy" : "Create and Move") {
                        let name = newAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if showingVaultDestinations {
                            chooseVaultAlbum(vaultDestinations.first { $0.title == name }
                                ?? GalleryVaultAlbum(id: "vault-album:" + UUID().uuidString, title: name, position: nil))
                        } else if copyMode || filesystemRecordID != nil || vaultRecordID != nil {
                            Task {
                                do { chooseAlbum(try await GalleryFilesystemTransfer.createPhotosAlbum(named: name)) }
                                catch { self.error = error.localizedDescription }
                            }
                        } else {
                            queueMove(.moveToPhotos(destinationID: nil, newName: name))
                        }
                    }
                    .accessibilityIdentifier("gallery-viewer-create-vault-album")
                    .disabled(newAlbumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || GalleryRecycleBin.isRecycleBinTitle(newAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)))
                    .disabled(store.session(sessionID)?.currentItem?.isSharpScene == true)
                }
                if !showingVaultDestinations, query.isEmpty, !recentDestinations.isEmpty {
                    Section("Recent destinations") {
                        ForEach(recentDestinations) { album in
                            Button(album.title) {
                                chooseAlbum(album)
                            }
                        }
                    }
                }
                if showingVaultDestinations, query.isEmpty, !recentVaultDestinations.isEmpty {
                    Section("Recent destinations") {
                        ForEach(recentVaultDestinations, id: \.id) { album in
                            Button { chooseVaultAlbum(album) } label: { Label(album.title, systemImage: "lock.fill") }
                        }
                    }
                }
                Section(copyMode ? "Copy to album" : "Move to album") {
                    if showingVaultDestinations {
                        if vault.isUnlocked {
                            ForEach(vaultDestinations.filter { album in
                                album.id != sourceAlbumID && (query.isEmpty ? !recentVaultDestinations.contains(where: { $0.id == album.id }) : album.title.localizedStandardContains(query))
                            }, id: \.id) { album in
                                Button { chooseVaultAlbum(album) } label: { Label(album.title, systemImage: "lock.fill") }
                                    .accessibilityIdentifier("gallery-viewer-move-vault-destination-" + album.id)
                            }
                            if vaultDestinations.isEmpty { Text("Create a Private Vault album above.") }
                        } else {
                            Text("Unlock Private Vault to choose a destination.")
                        }
                    } else { ForEach(destinations) { album in
                        Button(album.title) {
                            chooseAlbum(album)
                        }
                    }
                }
                }
                if !showingVaultDestinations, !copyMode, canRemoveFromSource { Section("Current album") {
                    Button("Remove from Album", systemImage: "minus.circle") {
                        queueMove(.removeFromAlbum)
                    }
                    .disabled(!canRemoveFromSource)
                    .accessibilityIdentifier("gallery-viewer-remove-from-album")
                }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .searchable(text: $query, prompt: "Find an album")
            .navigationTitle(copyMode ? "Copy Item" : "Move Item")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .frame(width: 500, height: 550)
        .task { await store.refreshAlbums() }
        .task(id: vault.isUnlocked) {
            guard vault.isUnlocked else { return }
            let destinations = await vault.albumDestinations()
            guard vault.isUnlocked, !Task.isCancelled else { return }
            vaultDestinations = destinations
        }
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked { vaultDestinations = []; vaultAlbums = false; query = ""; newAlbumName = ""; error = nil }
        }
    }

    private func chooseVaultAlbum(_ album: GalleryVaultAlbum) {
        guard vault.isUnlocked else { return }
        if let item = store.session(sessionID)?.currentItem, item.localIdentifier == assetID,
           item.filesystemRecord != nil || copyMode {
            let copying = copyMode
            let epoch = vault.authEpoch
            store.enqueueFileTransfer(item, copying: copying) {
                guard GalleryVaultService.shared.authEpoch == epoch else { throw GalleryVaultTransferError.locked }
                if copying { try await GalleryFilesystemTransfer.copy(item: item, to: album) }
                else { try await GalleryFilesystemTransfer.move(item: item, to: album) }
            }
            dismiss()
            return
        }
        if vaultRecordID != nil {
            queueMove(.moveToVault(id: album.id, epoch: vault.authEpoch, sourceAlbumID: sourceAlbumID), vaultDestination: album)
            return
        }
        guard let session = store.session(sessionID),
              let asset = session.currentAsset, asset.localIdentifier == assetID else { return }
        moveToVault(.queuedItem(asset, destination: album, sourceAlbumID: sourceAlbumID, sessionID: sessionID))
        dismiss()
    }

    private func chooseAlbum(_ album: GalleryAlbum) {
        guard let item = store.session(sessionID)?.currentItem, item.localIdentifier == assetID else {
            error = "This item is no longer available."
            return
        }
        if item.filesystemRecord != nil || item.vaultRecord != nil || album.filesystemAlbum != nil || copyMode {
            let copying = copyMode
            store.enqueueFileTransfer(item, copying: copying) {
                if copying { try await GalleryFilesystemTransfer.copy(item: item, to: album) }
                else { try await GalleryFilesystemTransfer.move(item: item, to: album) }
            }
            dismiss()
            return
        }
        queueMove(.moveToPhotos(destinationID: album.id, newName: nil))
    }

    private func queueMove(_ action: GalleryDeleteAction, vaultDestination: GalleryVaultAlbum? = nil) {
        guard let item = store.session(sessionID)?.currentItem, item.localIdentifier == assetID else {
            error = "This item is no longer available."
            return
        }
        GalleryDeleteQueue.shared.enqueueMove(item: item, sourceAlbumID: sourceAlbumID, sessionID: sessionID, action: action, vaultDestination: vaultDestination)
        dismiss()
    }

    private var canRemoveFromSource: Bool {
        store.session(sessionID)?.canRemoveFromSourceAlbum == true
    }
}

private struct GalleryNativeVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let onSurfaceAttached: (AVPlayer, UUID) -> Void
    let onSurfaceDetached: (AVPlayer, UUID) -> Void

    @MainActor
    final class Coordinator {
        var onSurfaceAttached: (AVPlayer, UUID) -> Void
        var onSurfaceDetached: (AVPlayer, UUID) -> Void
        private let surfaceID = UUID()
        private var attachedPlayerID: ObjectIdentifier?
        private var pendingAttachTask: Task<Void, Never>?
        private var isDismantled = false

        init(onSurfaceAttached: @escaping (AVPlayer, UUID) -> Void,
             onSurfaceDetached: @escaping (AVPlayer, UUID) -> Void) {
            self.onSurfaceAttached = onSurfaceAttached
            self.onSurfaceDetached = onSurfaceDetached
        }

        func attach(_ player: AVPlayer) {
            guard !isDismantled, attachedPlayerID != ObjectIdentifier(player) else { return }
            pendingAttachTask = nil
            attachedPlayerID = ObjectIdentifier(player)
            onSurfaceAttached(player, surfaceID)
        }

        func detach(_ player: AVPlayer) {
            pendingAttachTask?.cancel()
            pendingAttachTask = nil
            guard attachedPlayerID == ObjectIdentifier(player) else { return }
            attachedPlayerID = nil
            onSurfaceDetached(player, surfaceID)
        }

        func scheduleAttachment(to controller: AVPlayerViewController, player: AVPlayer) {
            guard !isDismantled, attachedPlayerID != ObjectIdentifier(player), pendingAttachTask == nil else { return }
            pendingAttachTask = Task { @MainActor [weak self, weak controller] in
                while !Task.isCancelled, let self, let controller, !self.isDismantled,
                      controller.player === player, controller.viewIfLoaded?.window == nil {
                    do { try await Task.sleep(for: .milliseconds(16)) }
                    catch { return }
                }
                guard !Task.isCancelled, let self, let controller, !self.isDismantled,
                      controller.player === player, controller.viewIfLoaded?.window != nil else { return }
                self.attach(player)
            }
        }

        func dismantle() {
            isDismantled = true
            pendingAttachTask?.cancel()
            pendingAttachTask = nil
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSurfaceAttached: onSurfaceAttached, onSurfaceDetached: onSurfaceDetached)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.videoGravity = .resizeAspect
        controller.showsPlaybackControls = true
        _ = controller.view
        context.coordinator.scheduleAttachment(to: controller, player: player)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onSurfaceAttached = onSurfaceAttached
        context.coordinator.onSurfaceDetached = onSurfaceDetached
        if controller.player !== player {
            if let previous = controller.player {
                context.coordinator.detach(previous)
                previous.pause()
            }
            controller.player = player
        }
        controller.videoGravity = .resizeAspect
        controller.showsPlaybackControls = true
        _ = controller.view
        context.coordinator.scheduleAttachment(to: controller, player: player)
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        if let player = controller.player {
            coordinator.detach(player)
            player.pause()
        }
        coordinator.dismantle()
        controller.player = nil
    }

}

struct GalleryRealityImage: View {
    let entity: Entity
    var initialYawDegrees: Float = 0
    var initialPitchDegrees: Float = 0

    var body: some View {
        GeometryReader3D { geometry in
            RealityView { content in
                // Keep orientation fixed between explicit calibration changes.
                entity.components.remove(BillboardComponent.self)
                applyOrientation()
                content.add(entity)
                fit(content: content, geometry: geometry)
            } update: { content in
                fit(content: content, geometry: geometry)
            }
            .id(entity.id)
            .onChange(of: initialYawDegrees) { _, _ in applyOrientation() }
            .onChange(of: initialPitchDegrees) { _, _ in applyOrientation() }
        }
        // A surrounding 2D GeometryReader proposes zero depth. Retain the
        // native media volume so its surface stays in front of the backing.
        .frame(depth: 540)
        .onDisappear { entity.removeFromParent() }
    }

    private func applyOrientation() {
        entity.orientation = GalleryViewerPreferences.pairedOrientation(
            yawDegrees: initialYawDegrees, pitchDegrees: initialPitchDegrees)
    }

    private func fit(content: RealityViewContent, geometry: GeometryProxy3D) {
        guard let screen = entity.observable.components[ImagePresentationComponent.self]?.presentationScreenSize,
            screen.x > 0, screen.y > 0 else { return }
        let bounds = content.convert(geometry.frame(in: .local), from: .local, to: content)
        let scale = min(bounds.extents.x / screen.x, bounds.extents.y / screen.y)
        entity.scale = SIMD3<Float>(scale, scale, 1)
        // Content coordinates avoid applying the pane offset twice and retain
        // the native surface's forward depth above the window backing.
        entity.position = SIMD3<Float>(bounds.center.x, bounds.center.y, 0)
    }
}
#endif

enum GalleryLogRedaction {
    private static let salt = SymmetricKey(size: .bits256)

    static func token(_ value: String) -> String {
        let saltBytes = salt.withUnsafeBytes { Array($0) }
        let digest = SHA256.hash(data: Data(saltBytes) + Data(value.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
