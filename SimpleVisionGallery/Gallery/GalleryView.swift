//
//  GalleryView.swift
//  simple_vision_tools
//
//  Created by Codex Vector on 24/05/2026.
//

@preconcurrency import Photos
import SwiftUI
import Combine
import UniformTypeIdentifiers
import UIKit

private enum GalleryAlbumVisibility: String, CaseIterable, Identifiable {
    case visible
    case hidden

    var id: String { rawValue }
}

private struct GalleryVisibilityToggle: View {
    @Binding var selection: GalleryAlbumVisibility
    let visibleCount: Int
    let hiddenCount: Int

    private var actionTitle: String { selection == .visible ? "Show Hidden Albums" : "Show Albums" }

    var body: some View {
        Button {
            selection = selection == .visible ? .hidden : .visible
        } label: {
            Label(actionTitle, systemImage: selection == .visible ? "eye.slash" : "eye")
        }
        .accessibilityIdentifier("svt-gallery-visibility")
        .help(selection == .visible
            ? "Showing \(visibleCount) albums. Switch to hidden albums."
            : "Showing \(hiddenCount) hidden albums. Switch to albums.")
    }
}

struct GalleryView: View {
    @Binding var isPresented: Bool
    @StateObject private var manager = GalleryManager()
    @State private var showingMoveSheet = false
    @State private var moveAssets: [PHAsset] = []
    @State private var moveSourceAlbumID: String?
    @State private var pendingVaultMove: GalleryVaultTransferRequest?
    @State private var showingSettings = false
    @AppStorage(GalleryAppearance.accentColorKey) private var accentRGB = GalleryAppearance.defaultAccentRGB
    @State private var showingThumbnailSize = false
    @State private var albumToRename: GalleryAlbum?
    @State private var albumDeletion: GalleryAlbumDeletionPlan?
    @State private var albumDeletionError: String?
    @State private var albumVisibility: GalleryAlbumVisibility = .visible
    @State private var albumSearch = ""
    @State private var mediaSearch = ""
    @State private var reorderAlbumID: String?
    @State private var isSelectingAlbums = false
    @State private var selectedAlbumIDs: Set<String> = []
    @State private var deletionReview: GalleryDeletionPlan?
    @StateObject private var sharing = GalleryShareController()
    @ObservedObject private var vault = GalleryVaultService.shared
    @ObservedObject private var deleteQueue = GalleryDeleteQueue.shared
    @State private var showingVault = false
    @State private var vaultTransfer: GalleryVaultTransferRequest?
    @State private var vaultMessage: String?
    @State private var vaultAlbumRetryIDs: [UUID] = []
    @State private var isChoosingFilesystemFolder = false
    @State private var isImportingSharpScene = false
    @State private var isRelinkingFilesystemFolder = false
    @State private var filesystemAlbumToRelink: GalleryAlbum?
    @State private var filesystemError: String?
    @State private var filesystemDeletionReview: [GalleryFilesystemMediaRecord]?
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("gallery.thumbnailSize.v1") private var thumbnailSize = GalleryMediaGridLayout.defaultThumbnailSize
    #if os(visionOS)
        @Environment(\.openWindow) private var openWindow
        @State private var isSelectingMedia = false
    #endif

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            content
                .blur(radius: showingMoveSheet || showingSettings || showingVault || albumToRename != nil || albumDeletion != nil ? 9 : 0)

            if let toast = manager.toast {
                GalleryToastBanner(toast: toast)
                    .padding(20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(10)
            }
        }
        .sheet(isPresented: $showingMoveSheet, onDismiss: {
            if let pending = pendingVaultMove, vault.isUnlocked { vaultTransfer = pending }
            pendingVaultMove = nil
            moveAssets = []
        }) {
            GalleryMoveSheet(manager: manager, isPresented: $showingMoveSheet,
                canMoveToVault: (try? manager.selectedMediaItems().contains(where: \.isSharpScene)) == false) { destination in
                pendingVaultMove = .items(moveAssets, destination: destination, sourceAlbumID: moveSourceAlbumID)
            }
        }
        .gallerySharing(sharing)
        .preferredColorScheme(.dark)
        .tint(GalleryAppearance.accent(for: accentRGB))
        .sheet(isPresented: $showingSettings) {
            GallerySettingsView(manager: manager)
        }
        .sheet(isPresented: $showingVault) {
            GalleryVaultView(resultMessage: $vaultMessage, albumRetryIDs: $vaultAlbumRetryIDs)
        }
        .modifier(GalleryVaultConfirmation(request: $vaultTransfer, showingVault: $showingVault, resultMessage: $vaultMessage))
        .sheet(item: $albumDeletion, onDismiss: { vault.isReviewingAlbumDeletion = false }) { plan in
            GalleryAlbumDeletionSheet(plan: plan) { Task { await manager.loadAlbums() } }
        }
        .alert("Album deletion", isPresented: Binding(get: { albumDeletionError != nil }, set: { if !$0 { albumDeletionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(albumDeletionError ?? "") }
        .alert("Filesystem Album", isPresented: Binding(get: { filesystemError != nil }, set: { if !$0 { filesystemError = nil } })) {
            Button("OK", role: .cancel) { filesystemError = nil }
        } message: { Text(filesystemError ?? "") }
        .fileImporter(isPresented: $isChoosingFilesystemFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            handleFilesystemFolderImport(result)
        }
        .fileImporter(isPresented: $isImportingSharpScene, allowedContentTypes: [.sharpScene], allowsMultipleSelection: false) { result in
            handleSharpSceneImport(result)
        }
        .fileImporter(isPresented: $isRelinkingFilesystemFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard let album = filesystemAlbumToRelink else { return }
            filesystemAlbumToRelink = nil
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task { do { try await manager.relinkFilesystemAlbum(album, to: url) } catch { filesystemError = error.localizedDescription } }
            case .failure(let error): filesystemError = error.localizedDescription
            }
        }
        .sheet(item: $albumToRename) { album in
            GalleryRenameAlbumSheet(album: album, manager: manager)
        }
        .alert(item: $deletionReview) { review in
            Alert(
                title: Text("Delete \(review.totalCount) item\(review.totalCount == 1 ? "" : "s")?"),
                message: Text(deletionConfirmationMessage(for: review)),
                primaryButton: .destructive(Text(review.candidates.isEmpty ? "Delete Permanently" : "Continue to Photos")) {
                    Task {
                        await manager.deleteSelectionFromLibrary(review: review)
                    }
                },
                secondaryButton: .cancel()
            )
        }
        .alert("Move selected files to Trash?", isPresented: Binding(
            get: { filesystemDeletionReview != nil }, set: { if !$0 { filesystemDeletionReview = nil } }
        )) {
            Button("Cancel", role: .cancel) { filesystemDeletionReview = nil }
            Button("Move to Trash", role: .destructive) {
                let records = filesystemDeletionReview ?? []
                filesystemDeletionReview = nil
                Task { do { try await manager.deleteFilesystemItems(records) } catch { manager.errorMessage = error.localizedDescription } }
            }
        } message: {
            Text("\(filesystemDeletionReview?.count ?? 0) selected. Files are deleted permanently if Trash is unavailable.")
        }
        .sensoryFeedback(.selection, trigger: manager.selectionFeedbackSignal)
        .sensoryFeedback(.success, trigger: manager.successFeedbackSignal)
        .sensoryFeedback(.warning, trigger: manager.warningFeedbackSignal)
        .sensoryFeedback(.error, trigger: manager.errorFeedbackSignal)
        .animation(.easeInOut(duration: 0.18), value: manager.toast)
        .task(id: mediaSearch) {
            guard manager.selectedAlbum != nil else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            await manager.setMediaSearchQuery(mediaSearch)
        }
        .onChange(of: albumVisibility) {
            clearAlbumSelection()
        }
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked {
                sharing.tearDown()
                deletionReview = nil
                vaultMessage = nil
                vaultAlbumRetryIDs = []
                pendingVaultMove = nil
                vaultTransfer = nil
                albumDeletion = nil
                albumDeletionError = nil
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                vault.receiveSharedItemsOnActivation()
                Task {
                    let previous = manager.authorizationStatus
                    await manager.refreshPhotoAuthorization()
                    if previous == manager.authorizationStatus || !manager.hasPhotoAccess { await manager.loadAlbums() }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard let album = manager.selectedAlbum, album.filesystemAlbum != nil else { return }
            Task { await manager.refreshFilesystemAlbum(album) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .galleryPhotosAccessDidRevoke)) { _ in
            sharing.tearDown()
        }
        .onOpenURL { url in
            guard url.pathExtension.lowercased() == "sharpscene" else { return }
            Task { do { try await manager.importSharpScene(url) } catch { filesystemError = error.localizedDescription } }
        }
        .onReceive(NotificationCenter.default.publisher(for: GalleryMainWindow.showAlbums)) { _ in
            clearAlbumSelection()
            manager.closeAlbum()
        }
        .onChange(of: manager.selectedAlbum?.id) {
            showingThumbnailSize = false
            mediaSearch = ""
            #if os(visionOS)
                isSelectingMedia = false
            #endif
        }
        .onChange(of: displayedAlbums.map(\.id)) {
            selectedAlbumIDs.formIntersection(Set(displayedAlbums.map(\.id)))
        }
    }

    @ViewBuilder
    private var content: some View {
        if manager.hasPhotoAccess || vault.isUnlocked || manager.selectedAlbum?.filesystemAlbum != nil {
            GalleryCinemaDesign(context: designContext, photosUseOrnaments: usesLibraryOrnaments)
        } else {
            classicContent
        }
    }

    private var usesLibraryOrnaments: Bool {
        #if DEBUG
        !ProcessInfo.processInfo.arguments.contains("-gallery-classic-sidebar")
        #else
        true
        #endif
    }

    private var isMediaSelectionActive: Bool {
        #if os(visionOS)
        isSelectingMedia || manager.isSelectionMode
        #else
        manager.isSelectionMode
        #endif
    }

    @ViewBuilder private var ornamentMediaToolbar: some View {
        if let album = manager.selectedAlbum {
            mediaHeaderRow(album: album, compact: true, searchMaxWidth: 320)
                .popover(isPresented: $showingThumbnailSize, arrowEdge: .top) {
                    thumbnailSizePopover.presentationCompactAdaptation(.popover)
                }
        } else {
            HStack(spacing: 12) {
                GalleryDesignSearchField(query: $albumSearch).frame(width: 300)
                albumSortMenu.labelStyle(.titleAndIcon)
                albumSelectionButton.labelStyle(.titleAndIcon)
                if isSelectingAlbums { albumVisibilityAction }
                mediaFilterMenu
                overflowMenu(compact: true)
            }
        }
    }

    private var designContext: GalleryDesignContext {
        GalleryDesignContext(
            manager: manager, albums: filteredDisplayedAlbums, query: $albumSearch,
            isSelectingAlbums: isSelectingAlbums, selectedAlbumIDs: selectedAlbumIDs,
            actions: AnyView(designActions),
            albumToolbar: AnyView(pageHeader), ornamentToolbar: AnyView(ornamentMediaToolbar), mediaContent: AnyView(albumDetailView),
            emptyContent: AnyView(designEmptyContent),
            cover: { AnyView(GalleryAlbumCover(album: $0, manager: manager)) },
            openAlbum: { album in
                if isSelectingAlbums && album.collection != nil { toggleAlbumSelection(album.id) }
                else { Task { await manager.openAlbum(album) } }
            },
            renameAlbum: { albumToRename = $0 },
            deleteAlbum: prepareAlbumDeletion,
            toggleVisibility: { album in
                clearAlbumSelection()
                if manager.isAlbumHidden(album) { manager.unhideAlbums(withIDs: [album.id]) }
                else { manager.hideAlbums(withIDs: [album.id]) }
            },
            moveAlbumToVault: prepareAlbumVaultTransfer,
            restoreAlbumFromVault: restoreAlbumFromVault,
            selectSection: { section in
                clearAlbumSelection()
                Task { await manager.openLibrarySection(section) }
            },
            reorderAlbumID: reorderAlbumID,
            beginReordering: { reorderAlbumID = $0.id },
            cancelReordering: { reorderAlbumID = nil },
            reorderAlbum: { movingID, targetID, after in
                let others = filteredDisplayedAlbums.filter { $0.id != movingID }
                let beforeID: String?
                if after, let targetIndex = others.firstIndex(where: { $0.id == targetID }) {
                    beforeID = targetIndex + 1 < others.count ? others[targetIndex + 1].id : nil
                } else { beforeID = targetID }
                manager.reorderAlbum(movingID: movingID, beforeID: beforeID)
                reorderAlbumID = nil
            },
            showSettings: { showingSettings = true },
            showVault: { showingVault = true },
            addFolder: { isChoosingFilesystemFolder = true },
            importScene: { isImportingSharpScene = true },
            relinkFolder: { filesystemAlbumToRelink = $0; isRelinkingFilesystemFolder = true },
            removeFolder: { album in
                Task { do { try await manager.removeFilesystemAlbum(album) } catch { filesystemError = error.localizedDescription } }
            }
        )
    }

    private var designActions: some View {
        HStack(spacing: 16) {
            GalleryVaultSessionButton()
            albumSortMenu.labelStyle(.iconOnly).galleryHoverLabel("Sort")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    albumSelectionButton
                    if isSelectingAlbums { albumVisibilityAction }
                    mediaFilterMenu
                    overflowMenu(compact: false)
                }.fixedSize(horizontal: true, vertical: false)
                Menu {
                    visibilityMenu
                    albumSelectionButton
                    if isSelectingAlbums { albumVisibilityAction }
                    Divider()
                    Button("Private Vault", systemImage: "lock") { showingVault = true }
                    filesystemActions
                    Button("Gallery Settings", systemImage: "gearshape") { showingSettings = true }
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await manager.loadAlbums() } }
                } label: { Image(systemName: "ellipsis").frame(width: 40, height: 40) }
                .buttonStyle(LensLabSecondaryButtonStyle())
            }
        }
    }

    @ViewBuilder private var filesystemActions: some View {
        Button("Add Folder…", systemImage: "folder.badge.plus") { isChoosingFilesystemFolder = true }
        Button("Import .sharpscene…", systemImage: "shippingbox") { isImportingSharpScene = true }
        Button("Refresh Filesystem Albums", systemImage: "arrow.clockwise") { Task { await manager.loadAlbums() } }
    }

    private func handleFilesystemFolderImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task { do { try await manager.addFilesystemFolder(url) } catch { filesystemError = error.localizedDescription } }
        case .failure(let error): filesystemError = error.localizedDescription
        }
    }

    private func handleSharpSceneImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task { do { try await manager.importSharpScene(url) } catch { filesystemError = error.localizedDescription } }
        case .failure(let error): filesystemError = error.localizedDescription
        }
    }

    @ViewBuilder
    private var designEmptyContent: some View {
        if manager.isLoadingAlbums && manager.albums.isEmpty {
            ProgressView("Loading Albums").frame(maxWidth: .infinity, minHeight: 240)
        } else if !albumSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: albumSearch)
        } else {
            albumEmptyState
        }
    }

    private var classicContent: some View {
        VStack(spacing: 0) {
            pageHeader
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 10)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 12) {
                    switch manager.authorizationStatus {
                    case .notDetermined:
                        if manager.selectedAlbum?.filesystemAlbum != nil { albumDetailView }
                        else { VStack(spacing: 14) { requestAccessView; filesystemActionsPanel } }
                    case .authorized, .limited:
                        mainContent
                    case .denied, .restricted:
                        if manager.selectedAlbum?.filesystemAlbum != nil { albumDetailView }
                        else { VStack(spacing: 14) { deniedAccessView; filesystemActionsPanel } }
                    @unknown default:
                        deniedAccessView
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .accessibilityIdentifier("svt-gallery")
        .accessibilityElement(children: .contain)
    }

    private var filesystemActionsPanel: some View {
        LensLabSection(title: "Filesystem Albums", subtitle: "Browse linked folders and import SHARP scenes without Photos access.") {
            HStack(spacing: 10) {
                Button("Add Folder…", systemImage: "folder.badge.plus") { isChoosingFilesystemFolder = true }
                    .buttonStyle(LensLabSecondaryButtonStyle())
                Button("Import .sharpscene…", systemImage: "shippingbox") { isImportingSharpScene = true }
                    .buttonStyle(LensLabSecondaryButtonStyle())
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await manager.loadAlbums() } }
                    .buttonStyle(LensLabSecondaryButtonStyle())
            }
            if !manager.albums.filter({ $0.filesystemAlbum != nil }).isEmpty {
                ForEach(manager.albums.filter({ $0.filesystemAlbum != nil })) { album in
                    Button {
                        Task { await manager.openAlbum(album) }
                    } label: {
                        Label("\(album.title) · \(album.assetCount)", systemImage: album.filesystemAlbum?.isAvailable == true ? "folder" : "exclamationmark.folder")
                    }
                    .buttonStyle(LensLabSecondaryButtonStyle())
                    .contextMenu {
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await manager.refreshFilesystemAlbum(album) } }
                        if album.filesystemAlbum?.isAvailable == false, album.filesystemAlbum?.isBuiltInPreCooked == false {
                            Button("Relink Folder…", systemImage: "link") { filesystemAlbumToRelink = album; isRelinkingFilesystemFolder = true }
                        }
                        if album.filesystemAlbum?.isBuiltInPreCooked == true {
                            Button("Import .sharpscene…", systemImage: "shippingbox") { isImportingSharpScene = true }
                        }
                        if album.filesystemAlbum?.isBuiltInPreCooked == false {
                            Button("Remove Album", systemImage: "folder.badge.minus", role: .destructive) {
                                Task { do { try await manager.removeFilesystemAlbum(album) } catch { filesystemError = error.localizedDescription } }
                            }
                        }
                    }
                }
            }
        }
    }

    private var pageHeader: some View {
        Group {
            if let album = manager.selectedAlbum {
                mediaHeader(album: album)
            } else {
                ViewThatFits(in: .horizontal) {
                    headerContents(compact: false)
                    headerContents(compact: true)
                }
            }
        }
        .popover(isPresented: $showingThumbnailSize, arrowEdge: .top) {
            thumbnailSizePopover
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityElement(children: .contain)
    }

    private func mediaHeader(album: GalleryAlbum) -> some View {
        ViewThatFits(in: .horizontal) {
            mediaHeaderRow(album: album, compact: false)
            mediaHeaderRow(album: album, compact: true)
        }
    }

    private func mediaHeaderRow(album: GalleryAlbum, compact: Bool, showsBackButton: Bool = true, searchMaxWidth: CGFloat? = nil) -> some View {
        GalleryMediaToolbar(query: $mediaSearch, placeholder: "Search in \(album.title)",
            isSearching: manager.isIndexingMediaSearch, showsBackButton: showsBackButton && manager.librarySection != .photos,
            searchMaxWidth: searchMaxWidth, back: { manager.closeAlbum() }) {
            GalleryVaultSessionButton()
            if album.filesystemAlbum?.isAvailable == false, album.filesystemAlbum?.isBuiltInPreCooked == false {
                Button("Unavailable — Relink Folder") {
                    filesystemAlbumToRelink = album
                    isRelinkingFilesystemFolder = true
                }
                .buttonStyle(LensLabSecondaryButtonStyle())
                .accessibilityIdentifier("gallery-filesystem-relink")
            }
            if album.filesystemAlbum?.isBuiltInPreCooked == true {
                Button("Import .sharpscene…", systemImage: "shippingbox") { isImportingSharpScene = true }
                    .buttonStyle(LensLabSecondaryButtonStyle())
            }
            if !compact || !isMediaSelectionActive {
                sortMenu.labelStyle(.titleAndIcon).galleryHoverLabel("Sort")
            }
            if !compact {
                thumbnailSizeButton.labelStyle(.iconOnly).galleryHoverLabel("Thumbnail size")
            }
            #if os(visionOS)
            mediaSelectionButton.labelStyle(.titleAndIcon).galleryHoverLabel(isSelectingMedia ? "Cancel selection" : "Select")
            if isMediaSelectionActive {
                selectAllMenuButton.buttonStyle(LensLabSecondaryButtonStyle())
            }
            #endif
            if manager.selectedCount > 0 {
                moveSelectionButton.labelStyle(.iconOnly).galleryHoverLabel("Move")
            }
            if !compact || !isMediaSelectionActive {
                mediaFilterMenu
            }
            if manager.isRecycleBin(album: album) {
                GalleryHoverIcon(symbol: "trash", title: "Empty Recycle Bin", identifier: "gallery-empty-recycle-bin") {
                    Task { deletionReview = await manager.prepareEntireRecycleBinDeletionReview() }
                }
                .disabled(!manager.canEmptyRecycleBin || manager.isPerformingOperation)
            }
            overflowMenu(compact: compact)
        }
    }

    private var mediaFilterMenu: some View {
        Menu {
            Picker("Media", selection: Binding(get: { manager.mediaFilter }, set: { filter in
                Task { await manager.setMediaFilter(filter) }
            })) {
                ForEach(GalleryMediaFilter.allCases, id: \.self) { filter in
                    Text(filter.title).tag(filter)
                }
            }.pickerStyle(.inline)
        } label: {
            Label("Filter", systemImage: manager.mediaFilter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .labelStyle(.titleAndIcon)
                .frame(minHeight: 40)
        }
        .buttonStyle(LensLabSecondaryButtonStyle())
        .galleryHoverLabel("Filter media")
        .accessibilityLabel("Filter media")
        .accessibilityIdentifier("gallery-media-filter")
    }

    private func headerContents(compact: Bool) -> some View {
        HStack(spacing: 10) {
            if manager.selectedAlbum != nil {
                Button {
                    manager.closeAlbum()
                } label: {
                    if compact {
                        Image(systemName: "chevron.left")
                            .frame(minHeight: 26)
                    } else {
                        Label("Albums", systemImage: "chevron.left")
                            .frame(minHeight: 26)
                    }
                }
                .buttonStyle(LensLabSecondaryButtonStyle())
                .accessibilityLabel("Back to Albums")
                .accessibilityIdentifier("svt-gallery-back-to-albums")
                .help("Back to Albums")
            } else {
                Image(systemName: "square.grid.3x3")
                    .font(.title2)
                    .foregroundStyle(LensLabTheme.cyan)
                    .frame(width: 36, height: 36)
                    .background(LensLabTheme.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(manager.selectedAlbum?.title ?? "Simple Vision Gallery")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(LensLabTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(toolbarSubtitle)
                    .font(.caption)
                    .foregroundStyle(LensLabTheme.mutedInk)
                    .lineLimit(1)
            }
            .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)

            if manager.isLoadingAlbums || manager.isLoadingAlbum || manager.isSortingAssets || manager.isPerformingOperation {
                ProgressView()
                    .controlSize(.small)
            }

            HStack(spacing: 16) {
                if let album = manager.selectedAlbum, manager.isRecycleBin(album: album) {
                    Button(role: .destructive) {
                        Task { deletionReview = await manager.prepareEntireRecycleBinDeletionReview() }
                    } label: {
                        Label("Empty Recycle Bin", systemImage: "trash")
                            .labelStyle(.iconOnly).frame(width: 40, height: 40)
                    }
                    .buttonStyle(LensLabSecondaryButtonStyle())
                    .galleryHoverLabel("Empty Recycle Bin")
                    .accessibilityIdentifier("gallery-empty-recycle-bin")
                    .disabled(!manager.canEmptyRecycleBin || manager.isPerformingOperation)
                }
                if manager.hasPhotoAccess && !compact {
                    if manager.selectedAlbum != nil {
                        sortMenu
                        thumbnailSizeButton
                        #if os(visionOS)
                            mediaSelectionButton
                        #endif
                        if manager.selectedCount > 0 {
                            moveSelectionButton
                        }
                    } else {
                        albumSelectionButton
                        if isSelectingAlbums {
                            albumVisibilityAction
                        }
                    }
                }
                overflowMenu(compact: compact)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var toolbarSubtitle: String {
        if deleteQueue.pendingCount > 0 {
            let count = "\(deleteQueue.pendingCount) pending"
            return deleteQueue.photosUnresponsive ? "\(count) · Photos hasn’t responded yet" : count
        }
        if let message = deleteQueue.errorMessage { return message }
        guard manager.hasPhotoAccess else { return pageStatus }
        if manager.isPerformingOperation, let message = manager.operationMessage {
            return message
        }
        if manager.isSortingAssets {
            return manager.sortingMessage ?? "Sorting media..."
        }
        if manager.isLoadingAlbum || manager.isLoadingAlbums {
            return manager.loadingMessage ?? pageStatus
        }
        if manager.selectedAlbum != nil {
            let loaded = "\(manager.visibleAssetCount) of \(manager.totalAssetCount) loaded"
            if manager.selectedCount > 0 {
                if let anchor = manager.rangeAnchorIndex {
                    return "\(manager.selectedCount) selected · Range starts at item \(anchor + 1)"
                }
                return "\(manager.selectedCount) selected · \(loaded)"
            }
            return "\(loaded) · \(mediaInteractionHint)"
        }
        return isSelectingAlbums
            ? "\(selectedAlbumIDs.count) selected · \(pageStatus)"
            : "\(pageStatus) · \(albumsSubtitle)"
    }

    private var visibilityMenu: some View {
        GalleryVisibilityToggle(
            selection: $albumVisibility,
            visibleCount: manager.visibleAlbums.count,
            hiddenCount: manager.hiddenAlbums.count
        )
    }

    private var albumSelectionButton: some View {
        Button {
            if isSelectingAlbums {
                clearAlbumSelection()
            } else {
                isSelectingAlbums = true
            }
        } label: {
            Label(isSelectingAlbums ? "Cancel" : "Select", systemImage: isSelectingAlbums ? "xmark" : "checkmark.circle")
                .frame(minWidth: 40, minHeight: 40)
        }
        .buttonStyle(LensLabSecondaryButtonStyle())
        .disabled(displayedAlbums.isEmpty && !isSelectingAlbums)
        .accessibilityIdentifier("svt-gallery-select-albums")
        .galleryHoverLabel(isSelectingAlbums ? "Cancel" : "Select")
    }

    private var albumVisibilityAction: some View {
        Button {
            applyAlbumVisibilityChange()
        } label: {
            Label(
                albumVisibility == .visible ? "Hide Selected" : "Unhide Selected",
                systemImage: albumVisibility == .visible ? "eye.slash" : "eye"
            )
            .frame(minHeight: 26)
        }
        .buttonStyle(LensLabPrimaryButtonStyle())
        .disabled(selectedAlbumIDs.isEmpty)
    }

    private var albumSortMenu: some View {
        Menu {
            ForEach(GalleryAlbumSortMode.allCases, id: \.self) { mode in
                Button {
                    manager.setAlbumSortMode(mode)
                } label: {
                    if manager.albumSortMode == mode { Label(mode.title, systemImage: "checkmark") }
                    else { Text(mode.title) }
                }
                .accessibilityAddTraits(manager.albumSortMode == mode ? .isSelected : [])
            }
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
                .frame(minHeight: 26)
        }
        .buttonStyle(LensLabSecondaryButtonStyle())
        .accessibilityIdentifier("gallery-album-sort")
        .help("Sort")
    }

    private var sortMenu: some View {
        Menu {
            sortMenuOptions
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
                .frame(minHeight: 26)
        }
        .buttonStyle(LensLabSecondaryButtonStyle())
        .disabled(manager.isSortingAssets || manager.isPerformingOperation)
        .accessibilityIdentifier("svt-gallery-sort")
        .help("Sort media")
    }

    @ViewBuilder
    private var sortMenuOptions: some View {
        ForEach(manager.availableAssetSortModes) { mode in
            Button {
                Task { await manager.setAssetSortMode(mode) }
            } label: {
                Label(mode.title, systemImage: manager.assetSortMode == mode ? "checkmark" : mode.systemImage)
            }
            .accessibilityAddTraits(manager.assetSortMode == mode ? .isSelected : [])
        }

        if manager.supportsAssetSortDirection {
            Divider()
            Picker(
                "Direction",
                selection: Binding(
                    get: { manager.assetSortAscending },
                    set: { ascending in
                        if ascending != manager.assetSortAscending {
                            Task { await manager.toggleAssetSortDirection() }
                        }
                    }
                )
            ) {
                Text(manager.assetSortMode == .name ? "A to Z" : manager.assetSortMode == .size ? "Smallest First" : "Oldest First").tag(true)
                Text(manager.assetSortMode == .name ? "Z to A" : manager.assetSortMode == .size ? "Largest First" : "Newest First").tag(false)
            }
            .pickerStyle(.inline)
        } else if manager.assetSortMode == .random {
            Divider()
            Button("Reshuffle", systemImage: "shuffle") {
                manager.reshuffleAssets()
            }
        }
    }

    private var thumbnailSizeButton: some View {
        Button {
            showingThumbnailSize = true
        } label: {
            Label("Size", systemImage: "rectangle.grid.2x2")
                .frame(minHeight: 26)
        }
        .buttonStyle(LensLabSecondaryButtonStyle())
        .accessibilityLabel("Thumbnail Size")
        .accessibilityIdentifier("svt-gallery-thumbnail-size")
        .help("Thumbnail Size")
    }

    private var thumbnailSizePopover: some View {
        GalleryThumbnailSizePopover(thumbnailSize: $thumbnailSize)
    }

    #if os(visionOS)
        private var mediaSelectionButton: some View {
            Button {
                if isSelectingMedia || manager.isSelectionMode {
                    isSelectingMedia = false
                    manager.clearSelection()
                } else {
                    isSelectingMedia = true
                }
            } label: {
                Label(isSelectingMedia || manager.isSelectionMode ? "Done" : "Select", systemImage: "checkmark.circle")
                    .frame(minHeight: 26)
            }
            .buttonStyle(LensLabSecondaryButtonStyle())
            .accessibilityIdentifier("gallery-grid-select-mode")
            .disabled(manager.isPerformingOperation)
        }
    #endif

    private var moveSelectionButton: some View {
        Button {
            moveAssets = (try? manager.selectedAssets()) ?? []
            moveSourceAlbumID = manager.selectedAlbum?.virtualScope == nil ? manager.selectedAlbum?.id : nil
            showingMoveSheet = true
        } label: {
            Label("Move", systemImage: "arrowshape.turn.up.right")
                .frame(minHeight: 26)
        }
        .buttonStyle(LensLabPrimaryButtonStyle())
        .accessibilityIdentifier("gallery-grid-move")
        .disabled(manager.isPerformingOperation)
    }

    private func overflowMenu(compact: Bool) -> some View {
        Menu {
            if manager.hasPhotoAccess || vault.isUnlocked || manager.selectedAlbum?.filesystemAlbum != nil {
                if manager.selectedAlbum == nil { visibilityMenu }
                if compact {
                    if manager.selectedAlbum != nil {
                        sortMenu
                        thumbnailSizeButton
                        if isMediaSelectionActive { mediaFilterMenu }
                        #if os(visionOS)
                            mediaSelectionButton
                        #endif
                        if manager.selectedCount > 0 { moveSelectionButton }
                    } else {
                        albumSelectionButton
                        if isSelectingAlbums { albumVisibilityAction }
                    }
                    Divider()
                }
                if manager.selectedAlbum != nil {
                    if manager.selectedCount > 0 {
                        selectionMenuOptions
                    } else {
                        selectAllMenuButton
                    }
                    Divider()
                }
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await manager.loadAlbums() }
                }
                .disabled(manager.isLoadingAlbums || manager.isPerformingOperation)
                filesystemActions
                Divider()
            }
            Button("Private Vault", systemImage: "lock") { showingVault = true }
            Button("Gallery Settings", systemImage: "gearshape") {
                showingSettings = true
            }
            .accessibilityIdentifier("svt-gallery-open-settings")
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 40, height: 40)
        }
        .buttonStyle(LensLabSecondaryButtonStyle())
        .accessibilityLabel("More Gallery Actions")
        .accessibilityIdentifier("svt-gallery-more")
        .help("More Gallery Actions")
        .galleryHoverLabel("More")
    }

    private var selectionMenuOptions: some View {
        Group {
            if manager.selectedAlbum?.filesystemAlbum == nil {
            Button("Move to Private Vault", systemImage: "lock") { prepareSelectionVaultTransfer() }
                .disabled(vault.isBusy)
            if vault.isUnlocked {
                Button("Restore to Photos", systemImage: "lock.open") { restoreSelection() }
                    .disabled(vault.isBusy)
            }
            Button("Share", systemImage: "square.and.arrow.up") {
                do { sharing.start(assets: try manager.selectedAssets()) }
                catch { sharing.error = error.localizedDescription }
            }
            .disabled(sharing.isPreparing)
            }
            Button("Clear Selection", systemImage: "xmark.circle") {
                manager.clearSelection()
            }
            selectAllMenuButton

            if let album = manager.selectedAlbum {
                Button(role: .destructive) {
                    if let items = try? manager.selectedMediaItems(), items.allSatisfy({ $0.filesystemRecord != nil }) {
                        filesystemDeletionReview = items.compactMap(\.filesystemRecord)
                    } else {
                        Task { deletionReview = await manager.recycleSelection() }
                    }
                } label: {
                    Label(
                        album.filesystemAlbum != nil ? "Move to Trash" : (manager.isRecycleBin(album: album) ? "Delete Permanently" : "Move to Recycle Bin"),
                        systemImage: "trash"
                    )
                }
                .accessibilityIdentifier(
                    manager.isRecycleBin(album: album) ? "gallery-grid-recycle-delete" : "gallery-grid-recycle"
                )
            }
        }
        .disabled(manager.isPerformingOperation)
    }

    private var selectAllMenuButton: some View {
        Button("Select All", systemImage: "checkmark.circle.fill") {
            manager.selectAllAssets()
        }
        .accessibilityIdentifier("gallery-grid-select-all")
        .disabled(manager.selectedCount == manager.totalAssetCount || manager.isPerformingOperation)
    }

    private var pageStatus: String {
        switch manager.authorizationStatus {
        case .authorized, .limited:
            if manager.isLoadingAlbums {
                return vault.isUnlocked && manager.totalAlbumCount > 0
                    ? "\(manager.loadedAlbumCount)/\(manager.totalAlbumCount) albums"
                    : "Loading"
            }
            if manager.isLoadingAlbum {
                return "Opening album"
            }
            if manager.selectedAlbum != nil {
                let assetCount = manager.totalAssetCount
                return "\(assetCount) item\(assetCount == 1 ? "" : "s")"
            }
            let albumCount = displayedAlbums.count
            if albumVisibility == .hidden {
                return "\(albumCount) hidden"
            }
            return "\(albumCount) album\(albumCount == 1 ? "" : "s")"
        case .notDetermined:
            return "Access needed"
        case .denied, .restricted:
            return "Access blocked"
        @unknown default:
            return "Access unknown"
        }
    }

    private var requestAccessView: some View {
        VStack(alignment: .leading, spacing: 24) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 48)).foregroundStyle(LensLabTheme.cyan)
                .accessibilityHidden(true)
            Text("Your Photos, With Depth")
                .font(.largeTitle.weight(.semibold)).foregroundStyle(LensLabTheme.ink)
            Text("Open photos as spatial scenes and enjoy more than one view at a time. Browse, move and rename your albums right here.")
                .font(.title3).foregroundStyle(LensLabTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Label("Spatial views are created on your device. Your original photos stay untouched.", systemImage: "sparkles")
                .font(.body).foregroundStyle(LensLabTheme.mutedInk)
            Divider()
            Text("Allow Full Access to browse all your albums and move items between them. Album changes are saved to your Photos library.")
                .font(.body).foregroundStyle(LensLabTheme.mutedInk)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await manager.requestAuthorization() }
            } label: {
                Label("Choose Photos Access", systemImage: "photo.badge.checkmark")
                    .frame(minHeight: 32)
            }
            .buttonStyle(LensLabPrimaryButtonStyle())
            .accessibilityIdentifier("gallery-choose-photos-access")
        }
        .padding(32).frame(maxWidth: 780, alignment: .leading)
        .lensLabCard(radius: 24).padding(.vertical, 24)
    }

    private var deniedAccessView: some View {
        LensLabSection(title: "Photo Library Access", subtitle: "Enable Photos access in Settings to use Gallery.") {
            HStack(spacing: 14) {
                GalleryPromptIcon(systemName: "photo.badge.exclamationmark", tint: LensLabTheme.red)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Access denied")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(LensLabTheme.ink)

                    Text("Gallery cannot browse or modify albums until Photos access is enabled.")
                        .font(.callout)
                        .foregroundStyle(LensLabTheme.mutedInk)
                }

                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        if manager.isLoadingAlbums && manager.albums.isEmpty {
            GalleryLoadingCard(title: manager.loadingMessage ?? "Loading albums...")
        } else if manager.selectedAlbum != nil {
            albumDetailView
        } else {
            albumGridView
        }
    }

    private var albumGridView: some View {
        VStack(spacing: 14) {
            LensLabSection(title: "Filesystem", subtitle: "Browse folders and imported SHARP scenes from Files.") {
                HStack(spacing: 10) {
                    Button("Add Folder…", systemImage: "folder.badge.plus") { isChoosingFilesystemFolder = true }
                        .buttonStyle(LensLabSecondaryButtonStyle())
                    Button("Import .sharpscene…", systemImage: "shippingbox") { isImportingSharpScene = true }
                        .buttonStyle(LensLabSecondaryButtonStyle())
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await manager.loadAlbums() } }
                        .buttonStyle(LensLabSecondaryButtonStyle())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            GalleryAlbumSearchField(query: $albumSearch, accessibilityID: "gallery-album-search")

            if filteredDisplayedAlbums.isEmpty {
                if albumSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    albumEmptyState
                } else {
                    GalleryEmptyCard(
                        icon: "magnifyingglass",
                        title: "No Matching Albums",
                        message: "Try another album name."
                    )
                }
            } else {
                Group {
                    LazyVGrid(
                        columns: [
                            GridItem(.adaptive(minimum: 180, maximum: 250), spacing: 12, alignment: .top)
                        ], spacing: 12
                    ) {
                        ForEach(filteredDisplayedAlbums) { album in
                            GalleryAlbumCard(
                                id: album.id,
                                title: album.title,
                                assetCount: album.assetCount,
                                isSelectionMode: isSelectingAlbums,
                                isSelected: selectedAlbumIDs.contains(album.id),
                                isHidden: albumVisibility == .hidden,
                                cover: {
                                    GalleryAlbumCover(album: album, manager: manager)
                                },
                                action: {
                                    if isSelectingAlbums {
                                        toggleAlbumSelection(album.id)
                                    } else {
                                        Task {
                                            await manager.openAlbum(album)
                                        }
                                    }
                                }
                            )
                            .frame(maxWidth: .infinity, alignment: .top)
                            .contextMenu {
                                if manager.canDeleteAlbum(album) {
                                    Button("Delete Album…", systemImage: "trash", role: .destructive) { prepareAlbumDeletion(album) }
                                        .disabled(vault.isBusy || manager.isPerformingOperation)
                                        .accessibilityIdentifier("gallery-album-delete")
                                }
                                if manager.hasVaultRecords(in: album) {
                                    Button("Restore Private Items to Photos", systemImage: "lock.open") {
                                        restoreAlbumFromVault(album)
                                    }
                                    .disabled(vault.isBusy)
                                }
                                if album.collection != nil {
                                    Button("Move Album to Private Vault", systemImage: "lock") {
                                        prepareAlbumVaultTransfer(album)
                                    }
                                    .disabled(vault.isBusy)
                                }
                                if manager.isAlbumHidden(album) {
                                    Button {
                                        manager.unhideAlbums(withIDs: [album.id])
                                    } label: {
                                        Label("Show Album in List", systemImage: "eye")
                                    }
                                } else {
                                    Button {
                                        manager.hideAlbums(withIDs: [album.id])
                                    } label: {
                                        Label("Hide Album from List", systemImage: "eye.slash")
                                    }
                                }
                                if album.collection?.canPerform(.rename) == true {
                                    Button {
                                        albumToRename = album
                                    } label: {
                                        Label("Rename Album", systemImage: "pencil")
                                    }
                                    .accessibilityIdentifier("gallery-album-rename")
                                }
                                if album.filesystemAlbum != nil {
                                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await manager.refreshFilesystemAlbum(album) } }
                                    if album.filesystemAlbum?.isBuiltInPreCooked == false {
                                        Button("Relink Folder…", systemImage: "link") {
                                            filesystemAlbumToRelink = album
                                            isRelinkingFilesystemFolder = true
                                        }
                                        Button("Remove Album", systemImage: "folder.badge.minus", role: .destructive) {
                                            Task { do { try await manager.removeFilesystemAlbum(album) } catch { filesystemError = error.localizedDescription } }
                                        }
                                    }
                                    if album.filesystemAlbum?.isBuiltInPreCooked == true {
                                        Button("Import .sharpscene…", systemImage: "shippingbox") { isImportingSharpScene = true }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var filteredDisplayedAlbums: [GalleryAlbum] {
        GalleryAlbumSearch.filter(displayedAlbums, query: albumSearch)
    }

    private var displayedAlbums: [GalleryAlbum] {
        switch albumVisibility {
        case .visible:
            return manager.visibleAlbums
        case .hidden:
            return manager.hiddenAlbums
        }
    }

    @ViewBuilder
    private var albumEmptyState: some View {
        if albumVisibility == .hidden {
            GalleryEmptyCard(
                icon: "eye.slash",
                title: "No Hidden Albums",
                message: "Albums you hide appear here, along with empty albums when auto-hide is on."
            )
        } else if manager.albums.isEmpty {
            GalleryEmptyCard(
                icon: "rectangle.stack.badge.plus",
                title: "No User Albums Found",
                message: "Create regular albums in Photos to browse them here."
            )
        } else {
            GalleryEmptyCard(
                icon: "eye.slash",
                title: "All Albums Hidden",
                message: "Open Visibility in the toolbar and choose Hidden to restore albums."
            )
        }
    }

    private var albumsSubtitle: String {
        if manager.isLoadingAlbums {
            return manager.loadingMessage ?? "Indexing albums..."
        }

        if isSelectingAlbums {
            return albumVisibility == .visible
                ? "Select albums to remove from the main Gallery grid."
                : "Select albums to restore to the main Gallery grid."
        }

        if albumVisibility == .hidden {
            return "Hidden albums stay in Photos. Unhide an empty album to keep it visible."
        }

        #if os(macOS)
            return "Open an album to view media. Right-click an album for Hide and Rename options."
        #else
            return "Open an album to view media. Pinch and hold an album for Hide and Rename options."
        #endif
    }

    private func toggleAlbumSelection(_ albumID: String) {
        if selectedAlbumIDs.contains(albumID) {
            selectedAlbumIDs.remove(albumID)
        } else {
            selectedAlbumIDs.insert(albumID)
        }
        manager.selectionFeedbackSignal += 1
    }

    private func applyAlbumVisibilityChange() {
        if albumVisibility == .visible {
            manager.hideAlbums(withIDs: selectedAlbumIDs)
        } else {
            manager.unhideAlbums(withIDs: selectedAlbumIDs)
        }
        clearAlbumSelection()
    }

    private func clearAlbumSelection() {
        selectedAlbumIDs.removeAll()
        isSelectingAlbums = false
    }

    private var albumDetailView: some View {
        VStack(spacing: 12) {
            if deleteQueue.photosUnresponsive {
                GalleryMessageBanner(message: "Photos hasn’t responded yet. Deletes remain queued.",
                    tint: LensLabTheme.orange, icon: "clock")
            }
            if let errorMessage = deleteQueue.errorMessage {
                GalleryMessageBanner(message: errorMessage,
                    tint: LensLabTheme.red, icon: "exclamationmark.triangle.fill")
            }
            if let errorMessage = manager.errorMessage {
                GalleryMessageBanner(
                    message: errorMessage, tint: LensLabTheme.red, icon: "exclamationmark.triangle.fill")
            }

            if manager.isLoadingAlbum {
                GalleryLoadingCard(title: manager.loadingMessage ?? "Loading media...")
            } else if manager.totalAssetCount == 0 {
                GalleryEmptyCard(
                    icon: "photo",
                    title: "Album Is Empty",
                    message: manager.selectedAlbum?.filesystemAlbum != nil ? "No matching files in this folder." : "There are no photos or videos in this album."
                )
            } else {
                GalleryAssetGrid(
                    manager: manager,
                    thumbnailSize: CGFloat(thumbnailSize),
                    showsSourceBadge: vault.isUnlocked,
                    onOpen: openMedia,
                    onVaultRecycle: { id in deleteQueue.enqueueVaultRecycle(recordID: id) },
                    onVaultPutBack: { id in deleteQueue.enqueueVaultPutBack(recordID: id) },
                    onVaultDelete: { id in deleteQueue.enqueuePermanentVaultDelete(recordID: id) }
                )
                .allowsHitTesting(!(manager.isSortingAssets && manager.sortingMessage != nil) && !manager.isPerformingOperation)
                .opacity(manager.isSortingAssets && manager.sortingMessage != nil ? 0.72 : 1)
            }
        }
    }

    private var mediaInteractionHint: String {
        #if os(visionOS)
            return isSelectingMedia || manager.isSelectionMode
                ? "Tap to select. Long pinch the first item for a range start, then long pinch the end item."
                : "Tap to open a slideshow. Long pinch to select items or start a range."
        #else
            return "Click to select. Press and hold the first item for a range start, then hold the end item."
        #endif
    }

    private func openMedia(at index: Int) {
        #if os(visionOS)
            if isSelectingMedia || manager.isSelectionMode {
                manager.handleShortTap(index: index)
                return
            }
            guard let sessionID = GalleryViewerStore.shared.createSession(from: manager, at: index) else { return }
            let value = GalleryViewerWindows.shared.makeWindow(sessionIDs: [sessionID])
            openWindow(id: GalleryViewerWindows.sceneID, value: value)
        #else
            manager.handleShortTap(index: index)
        #endif
    }

    private func prepareAlbumVaultTransfer(_ album: GalleryAlbum) {
        guard !vault.isBusy, let fetch = manager.vaultAlbumAssets(album), fetch.count > 0 else {
            vaultMessage = "This album has no available Photos items to move."
            showingVault = true
            return
        }
        vaultTransfer = .album(album.title, fetch: fetch, id: album.id)
    }

    private func prepareSelectionVaultTransfer() {
        guard !vault.isBusy else { return }
        do {
            let items = try manager.selectedMediaItems()
            let assets = items.compactMap(\.photosAsset)
            guard assets.count == items.count else {
                vaultMessage = "Select only Photos-library items to move into the vault."
                showingVault = true
                return
            }
            vaultTransfer = .items(assets)
        } catch {
            vaultMessage = error.localizedDescription
            showingVault = true
        }
    }

    private func prepareAlbumDeletion(_ album: GalleryAlbum) {
        Task { @MainActor in
            do {
                let plan = try await vault.prepareAlbumDeletion(album)
                vault.isReviewingAlbumDeletion = true
                albumDeletion = plan
            } catch { albumDeletionError = error.localizedDescription }
        }
    }

    private func restoreSelection() {
        guard !vault.isBusy else { return }
        do {
            let items = try manager.selectedMediaItems()
            let records = items.compactMap(\.vaultRecord)
            guard records.count == items.count else {
                vaultMessage = "Select only private items to restore to Photos."
                showingVault = true
                return
            }
            restoreVaultRecords(records)
        } catch {
            vaultMessage = error.localizedDescription
            showingVault = true
        }
    }

    private func restoreAlbumFromVault(_ album: GalleryAlbum) {
        guard !vault.isBusy else { return }
        restoreVaultRecords(manager.vaultRecords(in: album))
    }

    private func restoreVaultRecords(_ records: [GalleryVaultRecord]) {
        guard !records.isEmpty else { return }
        let ids = records.map(\.id)
        vaultAlbumRetryIDs = []
        showingVault = true
        vaultMessage = nil
        Task { @MainActor in
            do {
                try await vault.restore(recordIDs: ids)
                vaultMessage = "Restored \(ids.count) item\(ids.count == 1 ? "" : "s") to Photos."
                manager.clearSelection()
            } catch {
                if vault.isUnlocked {
                    vaultMessage = error.localizedDescription
                    if let failure = error as? GalleryVaultTransferError,
                       case .albumUnavailable = failure { vaultAlbumRetryIDs = ids }
                }
            }
        }
    }

    private func deletionConfirmationMessage(for review: GalleryDeletionPlan) -> String {
        var parts: [String] = []
        if !review.vaultCandidates.isEmpty {
            parts.append("\(review.vaultCandidates.count) Private Vault item\(review.vaultCandidates.count == 1 ? "" : "s") will be permanently deleted and cannot be recovered.")
        }
        if !review.candidates.isEmpty {
            parts.append("Photos will ask to delete \(review.candidates.count) item\(review.candidates.count == 1 ? "" : "s") from the full library. iCloud Photos may sync the deletion to other devices. Photos normally moves deleted items to Recently Deleted.")
            if !review.vaultCandidates.isEmpty {
                parts.append("If you cancel the Photos confirmation, the vault items will not be deleted.")
            }
        }
        parts.append("No other items are included.")
        return parts.joined(separator: " ")
    }
}

private struct GalleryAssetGrid: View {
    @ObservedObject var manager: GalleryManager
    let thumbnailSize: CGFloat
    let showsSourceBadge: Bool
    let onOpen: (Int) -> Void
    let onVaultRecycle: (UUID) -> Void
    let onVaultPutBack: (UUID) -> Void
    let onVaultDelete: (UUID) -> Void

    private var columns: [GridItem] {
        GalleryMediaGridLayout.columns(thumbnailSize: thumbnailSize)
    }

    var body: some View {
        VStack(spacing: 12) {
            if let anchor = manager.rangeAnchorIndex {
                Text("Range starts at item \(anchor + 1). Long pinch the end item to select through it.")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LensLabTheme.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(LensLabTheme.card, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("gallery-range-anchor-status")
            } else if manager.selectedCount > 0 {
                Text("Long pinch the first item for a range start, then long pinch the end item.")
                    .font(.caption)
                    .foregroundStyle(LensLabTheme.mutedInk)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LensLabTheme.card, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("gallery-range-selection-hint")
            }

            LazyVGrid(columns: columns, spacing: GalleryMediaGridLayout.gap) {
                ForEach(0..<manager.visibleAssetCount, id: \.self) { index in
                    if let item = manager.mediaItem(at: index) {
                        GalleryAssetCell(
                            item: item,
                            showsSourceBadge: showsSourceBadge,
                            index: index,
                            isSelected: manager.selectedIndexes.contains(index),
                            hasRangeAnchor: manager.rangeAnchorIndex == index,
                            manager: manager,
                            onVaultRecycle: onVaultRecycle,
                            onVaultPutBack: onVaultPutBack,
                            onVaultDelete: onVaultDelete,
                            onTap: {
                                onOpen(index)
                            },
                            onLongPinch: {
                                manager.handleLongPinch(index: index)
                            }
                        )
                        .onAppear {
                            manager.assetDidAppear(index: index)
                            manager.loadMoreIfNeeded(appearingIndex: index)
                        }
                        .onDisappear {
                            manager.assetDidDisappear(index: index)
                        }
                    }
                }
            }

            if manager.visibleAssetCount < manager.totalAssetCount {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading more media...")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LensLabTheme.mutedInk)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            } else {
                Text("\(manager.totalAssetCount) item\(manager.totalAssetCount == 1 ? "" : "s")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LensLabTheme.ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(LensLabTheme.card, in: Capsule())
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct GalleryAssetCell: View {
    let item: GalleryMediaItem
    let showsSourceBadge: Bool
    let index: Int
    let isSelected: Bool
    let hasRangeAnchor: Bool
    let manager: GalleryManager
    let onVaultRecycle: (UUID) -> Void
    let onVaultPutBack: (UUID) -> Void
    let onVaultDelete: (UUID) -> Void
    let onTap: () -> Void
    let onLongPinch: () -> Void
    @ObservedObject private var vault = GalleryVaultService.shared
    @State private var pendingVaultDeleteID: UUID?
    @State private var filesystemInfoRecord: GalleryFilesystemMediaRecord?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GalleryThumbnail(item: item, manager: manager)
                    .clipped()
            }
            .clipped()
            .overlay(alignment: .top) {
                HStack(alignment: .top, spacing: 4) {
                    if item.mediaType == .video {
                        GalleryAssetBadge(
                            text: GalleryAssetCell.videoDurationText(item.duration),
                            icon: "video.fill",
                            tint: LensLabTheme.previewSurface.opacity(0.82)
                        )
                    }
                    Spacer(minLength: 0)
                    VStack(spacing: 0) {
                        if showsSourceBadge {
                            Image(systemName: item.vaultRecord != nil ? "lock.fill" : (item.filesystemRecord != nil ? "folder.fill" : "photo"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                                .background(.black.opacity(0.8), in: Circle())
                                .accessibilityLabel(sourceLabel)
                        }
                        if isSelected {
                            ZStack {
                                Circle().fill(LensLabTheme.cyan).frame(width: 28, height: 28)
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(LensLabTheme.primaryButtonInk)
                            }
                        }
                    }
                }
                .padding(6)
            }
            .overlay(alignment: .bottomLeading) {
                if hasRangeAnchor {
                    GalleryAssetBadge(text: "Range start", icon: "flag.fill", tint: LensLabTheme.orange)
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(selectionStrokeColor, lineWidth: isSelected || hasRangeAnchor ? 3 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .gesture(selectionGesture)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(mediaTapHint)
            .accessibilityIdentifier("gallery-asset-\(index)")
            .accessibilityAction {
                onTap()
            }
            .accessibilityAction(named: "Set Range Endpoint") {
                onLongPinch()
            }
            .contextMenu {
                if let record = item.filesystemRecord {
                    Button("Info", systemImage: "info.circle") { filesystemInfoRecord = record }
                }
                if let record = item.vaultRecord {
                    if GalleryVaultRecycleBin.contains(record) {
                        Button("Put Back", systemImage: "arrow.uturn.backward") {
                            onVaultPutBack(record.id)
                        }
                        Button("Delete Permanently", systemImage: "trash.slash", role: .destructive) {
                            pendingVaultDeleteID = record.id
                        }
                    } else {
                        Button("Move to Recycle Bin", systemImage: "trash") {
                            onVaultRecycle(record.id)
                        }
                    }
                }
            }
            .sheet(item: $filesystemInfoRecord) { record in
                GalleryFilesystemInfoView(record: record)
            }
            .confirmationDialog("Delete Permanently?", isPresented: Binding(
                get: { pendingVaultDeleteID != nil },
                set: { if !$0 { pendingVaultDeleteID = nil } }
            ), titleVisibility: .visible) {
                Button("Delete Permanently", role: .destructive) {
                    if let id = pendingVaultDeleteID { onVaultDelete(id) }
                    pendingVaultDeleteID = nil
                }
                Button("Cancel", role: .cancel) { pendingVaultDeleteID = nil }
            } message: {
                Text("This private item will be permanently deleted and cannot be undone.")
            }
            .onChange(of: vault.isUnlocked) { _, unlocked in
                if !unlocked { pendingVaultDeleteID = nil }
            }
    }

    private var selectionGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.55, maximumDistance: 32)
            .exclusively(before: TapGesture())
            .onEnded { result in
                switch result {
                case .first(true):
                    onLongPinch()
                case .second:
                    onTap()
                default:
                    break
                }
            }
    }

    private var mediaTapHint: String {
        #if os(visionOS)
            return "Tap to open, or toggle selection in Select mode. Long pinch to set a range endpoint."
        #else
            return "Short pinch to toggle selection. Long pinch to set a range endpoint."
        #endif
    }

    private var selectionStrokeColor: Color {
        if hasRangeAnchor {
            return LensLabTheme.orange
        }
        if isSelected {
            return LensLabTheme.cyan
        }
        return LensLabTheme.cardLine.opacity(0.65)
    }

    private var sourceLabel: String {
        if item.vaultRecord != nil { return "In Private Vault" }
        if item.filesystemRecord != nil { return "In Filesystem Album" }
        return "In Photos"
    }

    private var accessibilityLabel: String {
        let mediaName = item.mediaType == .video ? "Video" : "Photo"
        return "\(item.isSharpScene ? "SHARP scene" : mediaName) \(index + 1)\(item.vaultRecord != nil ? ", private" : "")\(isSelected ? ", selected" : "")\(showsSourceBadge ? ", " + sourceLabel : "")"
    }

    private static func videoDurationText(_ duration: TimeInterval) -> String {
        guard duration.isFinite, duration > 0 else {
            return "Video"
        }

        let totalSeconds = Int(duration.rounded())
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return "\(minutes):\(String(format: "%02d", seconds))"
    }
}

private struct GalleryAlbumCover: View {
    let album: GalleryAlbum
    let manager: GalleryManager
    @ObservedObject private var vault = GalleryVaultService.shared

    @State private var coverAsset: PHAsset?

    var body: some View {
        Group {
            if let coverAsset = coverAsset ?? album.coverAsset {
                GalleryThumbnail(asset: coverAsset, manager: manager)
            } else if vault.isUnlocked, let record = manager.vaultCover(in: album) {
                GalleryThumbnail(item: .vault(record), manager: manager)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LensLabTheme.cyan.opacity(0.12))
                    .overlay {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(LensLabTheme.cyan)
                    }
            }
        }
        .task(id: "\(album.id)-\(album.assetCount)-\(manager.mediaFilter.rawValue)") {
            coverAsset = nil
            if let collection = album.collection {
                coverAsset = manager.coverAsset(for: collection)
            } else if let scope = album.virtualScope {
                let filter = GalleryVirtualMediaFilter(rawValue: manager.mediaFilter.rawValue) ?? .all
                let snapshot = await GalleryVirtualLibraryIndex.shared.snapshot(for: scope, mediaFilter: filter)
                if let first = snapshot.displayOrder.first { coverAsset = snapshot.fetch.object(at: first) }
            }
        }
    }
}

private struct GalleryAlbumCard<Cover: View>: View {
    let id: String
    let title: String
    let assetCount: Int
    let isSelectionMode: Bool
    let isSelected: Bool
    let isHidden: Bool
    @ViewBuilder let cover: Cover
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                Color.clear
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .overlay {
                        ZStack {
                            cover

                            if isSelected {
                                ZStack {
                                    Circle()
                                        .fill(LensLabTheme.cyan)
                                        .frame(width: 30, height: 30)
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(LensLabTheme.primaryButtonInk)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                .padding(8)
                            } else if isHidden {
                                GalleryAssetBadge(
                                    text: "Hidden", icon: "eye.slash.fill",
                                    tint: LensLabTheme.previewSurface.opacity(0.82)
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .padding(8)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(LensLabTheme.cardLine.opacity(0.65), lineWidth: 1)
                    }

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(LensLabTheme.ink)
                            .lineLimit(1)

                        Text("\(assetCount) item\(assetCount == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(LensLabTheme.mutedInk)
                    }

                    Spacer(minLength: 0)

                    Image(systemName: trailingIcon)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(isSelected ? LensLabTheme.cyan : LensLabTheme.mutedInk.opacity(0.7))
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .top)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(isHovering ? 0.46 : 0.32))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(cardStrokeColor, lineWidth: isSelected ? 2 : 1)
                    }
                    .shadow(
                        color: LensLabTheme.shellShadow.opacity(isHovering ? 0.12 : 0.06), radius: isHovering ? 12 : 6,
                        y: 4)
            }
            .scaleEffect(isHovering ? 1.01 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovering)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .top)
        .onHover { hovering in
            isHovering = hovering
        }
        .accessibilityLabel("\(title), \(assetCount) items\(isSelected ? ", selected" : "")")
        .accessibilityHint(
            isSelectionMode
                ? "Pinch to toggle album selection. Pinch and hold for Rename and Hide actions."
                : "Pinch to open album. Pinch and hold for Rename and Hide actions."
        )
        .accessibilityIdentifier("svt-gallery-album-\(id)")
    }

    private var trailingIcon: String {
        if isSelectionMode {
            return isSelected ? "checkmark.circle.fill" : "circle"
        }
        return "chevron.right"
    }

    private var cardStrokeColor: Color {
        if isSelected {
            return LensLabTheme.cyan
        }
        if isHovering {
            return LensLabTheme.cyan.opacity(0.55)
        }
        return LensLabTheme.cardLine.opacity(0.7)
    }
}

private struct GalleryAlbumSearchField: View {
    @Binding var query: String
    let accessibilityID: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.callout.weight(.semibold))
                .foregroundStyle(LensLabTheme.mutedInk)

            TextField("Search albums", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search albums")
                .accessibilityIdentifier(accessibilityID)

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(LensLabTheme.mutedInk)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear album search")
            }
        }
        .padding(10)
        .lensLabCard()
    }
}

struct GalleryRenameAlbumSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var titleFieldIsFocused: Bool
    let album: GalleryAlbum
    @ObservedObject var manager: GalleryManager
    @State private var title: String

    init(album: GalleryAlbum, manager: GalleryManager) {
        self.album = album
        self.manager = manager
        _title = State(initialValue: album.title)
    }

    private var normalizedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Album")
                .font(.title3.weight(.semibold))
                .foregroundStyle(LensLabTheme.ink)

            TextField("Album name", text: $title)
                .textFieldStyle(.roundedBorder)
                .focused($titleFieldIsFocused)
                .accessibilityIdentifier("gallery-album-rename-title")

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(LensLabSecondaryButtonStyle())
                    .accessibilityIdentifier("gallery-album-rename-cancel")
                Button("Rename") {
                    let renamedTitle = normalizedTitle
                    Task {
                        await manager.renameAlbum(album, to: renamedTitle)
                        dismiss()
                    }
                }
                .buttonStyle(LensLabPrimaryButtonStyle())
                .disabled(
                    normalizedTitle.isEmpty || normalizedTitle == album.title || manager.isPerformingOperation
                )
                .accessibilityIdentifier("gallery-album-rename-save")
            }
        }
        .padding(24)
        .frame(width: 460)
        .galleryLightBackdrop(cornerRadius: 24)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gallery-album-rename-sheet")
        .onAppear {
            Task { @MainActor in
                await Task.yield()
                titleFieldIsFocused = true
            }
        }
    }
}

struct GalleryMoveSheet: View {
    @ObservedObject var manager: GalleryManager
    @Binding var isPresented: Bool
    let canMoveToVault: Bool
    let moveToVault: (GalleryVaultAlbum) -> Void
    @ObservedObject private var vault = GalleryVaultService.shared
    @State private var vaultAlbums = false
    @State private var vaultDestinations: [GalleryVaultAlbum] = []
    @State private var newAlbumName = ""
    @State private var albumFilter = ""
    @State private var isCopying = false

    private var recentDestinations: [GalleryAlbum] {
        let recent = GalleryMoveHistory.shared.recentAlbums(
            from: manager.browsableAlbums,
            excluding: manager.selectedAlbum?.id
        )
        return GalleryAlbumSearch.filter(recent, query: albumFilter)
    }

    private var recentVaultDestinations: [GalleryVaultAlbum] {
        guard vault.isUnlocked else { return [] }
        return GalleryMoveHistory.shared.recentVaultAlbums(from: vaultDestinations,
            excluding: manager.selectedAlbum?.id)
            .filter { albumFilter.isEmpty || $0.title.localizedStandardContains(albumFilter) }
    }

    private var destinationAlbums: [GalleryAlbum] {
        let recentIDs = Set(recentDestinations.map(\.id))
        let available = manager.browsableAlbums.filter {
            $0.id != manager.selectedAlbum?.id && ($0.collection?.canPerform(.addContent) == true || $0.filesystemAlbum != nil)
        }
        return GalleryAlbumSearch.filter(available, query: albumFilter)
            .filter { !recentIDs.contains($0.id) }
    }

    private var hasFilesystemSelection: Bool {
        (try? manager.selectedMediaItems().contains(where: { $0.filesystemRecord != nil })) == true
    }

    private func transferSelection(to album: GalleryAlbum?, newName: String? = nil) {
        guard let items = try? manager.selectedMediaItems(), !items.isEmpty else { return }
        let copying = isCopying
        isPresented = false
        if let album, album.filesystemAlbum == nil, !copying, items.allSatisfy({ $0.photosAsset != nil }) {
            Task { await manager.moveSelection(to: album) }
            return
        }
        Task {
            manager.isPerformingOperation = true
            defer { manager.isPerformingOperation = false }
            do {
                let target: GalleryAlbum
                if let album { target = album }
                else { target = try await GalleryFilesystemTransfer.createPhotosAlbum(named: newName ?? "") }
                for item in items {
                    if copying { try await GalleryFilesystemTransfer.copy(item: item, to: target) }
                    else { try await GalleryFilesystemTransfer.move(item: item, to: target) }
                }
                manager.clearSelection(silent: true)
                await manager.loadAlbums()
            } catch {
                await manager.loadAlbums()
                manager.errorMessage = error.localizedDescription
            }
        }
    }

    private func destinationButton(_ album: GalleryAlbum, accessibilityPrefix: String) -> some View {
        Button {
            transferSelection(to: album)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "rectangle.stack")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(LensLabTheme.cyan)
                    .frame(width: 26)

                VStack(alignment: .leading, spacing: 2) {
                    Text(album.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(LensLabTheme.ink)
                        .lineLimit(1)
                    Text("\(album.assetCount) item\(album.assetCount == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(LensLabTheme.mutedInk)
                }
                Spacer()
                Image(systemName: "arrow.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(LensLabTheme.mutedInk)
            }
            .padding(10)
            .background(.white.opacity(0.36), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(LensLabTheme.cardLine.opacity(0.66), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .disabled(manager.isPerformingOperation || album.filesystemAlbum?.isAvailable == false || ((try? manager.selectedMediaItems().contains(where: \.isSharpScene)) == true && album.filesystemAlbum == nil))
        .accessibilityIdentifier(accessibilityPrefix + album.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(isCopying ? "Copy Selected Items" : "Move Selected Items")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(LensLabTheme.ink)

                    Text("\(manager.selectedCount) selected")
                        .font(.caption)
                        .foregroundStyle(LensLabTheme.mutedInk)
                }

                Spacer()

                Button {
                    isPresented = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.callout.weight(.semibold))
                }
                .buttonStyle(LensLabSecondaryButtonStyle())
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Toggle("Copy, keep originals", isOn: $isCopying)
                        .toggleStyle(.switch)
                    GalleryVaultAlbumsToggle(isOn: $vaultAlbums)
                        .disabled(!canMoveToVault)
                    if !canMoveToVault {
                        Text("SHARP scenes can only move or copy between filesystem albums.")
                            .font(.caption).foregroundStyle(LensLabTheme.mutedInk)
                    }
                    if !vaultAlbums, !isCopying, manager.selectedAlbum?.collection?.canPerform(.removeContent) == true {
                        Button("Remove from Album", systemImage: "rectangle.stack.badge.minus") {
                            isPresented = false
                            Task { await manager.removeSelectionFromAlbum() }
                        }
                        .buttonStyle(LensLabSecondaryButtonStyle())
                        .disabled(manager.isPerformingOperation || manager.selectedCount == 0)
                        .accessibilityIdentifier("gallery-grid-remove-from-album")
                        Text("Keep the originals in Photos without this album membership.")
                            .font(.caption).foregroundStyle(LensLabTheme.mutedInk)
                    }
            GalleryAlbumSearchField(query: $albumFilter, accessibilityID: "gallery-move-album-search")

            if !vaultAlbums, !recentDestinations.isEmpty {
                LensLabSection(title: "Recent Destinations", subtitle: "Your three latest successful moves.") {
                    LazyVStack(spacing: 8) {
                        ForEach(recentDestinations) { album in
                            destinationButton(album, accessibilityPrefix: "gallery-recent-destination-")
                        }
                    }
                    .accessibilityIdentifier("gallery-recent-destination")
                    .accessibilityElement(children: .contain)
                }
            }

            if vaultAlbums, !recentVaultDestinations.isEmpty {
                LensLabSection(title: "Recent Destinations", subtitle: "Your three latest successful moves.") {
                    ForEach(recentVaultDestinations, id: \.id) { album in
                        Button { chooseVaultAlbum(album) } label: { Label(album.title, systemImage: "lock.fill") }
                            .buttonStyle(LensLabSecondaryButtonStyle())
                            .accessibilityIdentifier("gallery-recent-vault-destination-" + album.id)
                    }
                }
            }

            LensLabSection(
                title: "New Album", subtitle: "Create a destination album and move the selected media there."
            ) {
                HStack(spacing: 10) {
                    TextField("Album name", text: $newAlbumName)
                        .textFieldStyle(.roundedBorder)

                    Button {
                        let name = newAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if vaultAlbums {
                            chooseVaultAlbum(vaultDestinations.first { $0.title == name }
                                ?? GalleryVaultAlbum(id: "vault-album:" + UUID().uuidString, title: name, position: nil))
                        } else if isCopying || hasFilesystemSelection {
                            transferSelection(to: nil, newName: name)
                        } else {
                            isPresented = false
                            Task { await manager.moveSelectionToNewAlbum(named: name) }
                        }
                    } label: {
                        Label(isCopying ? "Create & Copy" : "Create & Move", systemImage: "rectangle.stack.badge.plus")
                    }
                    .buttonStyle(LensLabPrimaryButtonStyle())
                    .disabled(
                        newAlbumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || manager.isPerformingOperation
                            || !canMoveToVault
                            || GalleryRecycleBin.isRecycleBinTitle(newAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }

            LensLabSection(title: "Existing Albums", subtitle: "Filter by album name, then choose a destination.") {
                if vaultAlbums && vault.isUnlocked {
                    ForEach(vaultDestinations.filter { album in
                        (albumFilter.isEmpty || album.title.localizedStandardContains(albumFilter))
                            && !recentVaultDestinations.contains(where: { $0.id == album.id })
                    }, id: \.id) { album in
                        Button { chooseVaultAlbum(album) } label: {
                            Label(album.title, systemImage: "lock.fill")
                        }
                        .buttonStyle(LensLabSecondaryButtonStyle())
                        .accessibilityIdentifier("gallery-move-vault-destination-" + album.id)
                    }
                    if vaultDestinations.isEmpty { Text("Create a Private Vault album above.") }
                } else if destinationAlbums.isEmpty {
                    Text(
                        albumFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "No other albums are available."
                            : "No albums match that filter."
                    )
                    .font(.callout)
                    .foregroundStyle(LensLabTheme.mutedInk)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 8) {
                            ForEach(destinationAlbums) { album in
                                destinationButton(album, accessibilityPrefix: "gallery-move-destination-")
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                }
            }
        }
                }
            }
        .padding(18)
        .frame(width: 580, height: 680)
        .galleryLightBackdrop(cornerRadius: 24)
        .task(id: vault.isUnlocked && !vault.isBusy) {
            guard vault.isUnlocked, !vault.isBusy else { return }
            let destinations = await vault.albumDestinations()
            guard vault.isUnlocked, !Task.isCancelled else { return }
            vaultDestinations = destinations
        }
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked { vaultDestinations = []; vaultAlbums = false; albumFilter = ""; newAlbumName = "" }
        }
    }

    private func chooseVaultAlbum(_ album: GalleryVaultAlbum) {
        guard vault.isUnlocked, canMoveToVault else { return }
        if let items = try? manager.selectedMediaItems(), items.contains(where: { $0.filesystemRecord != nil }) || isCopying {
            Task {
                do {
                    for item in items {
                        if isCopying { try await GalleryFilesystemTransfer.copy(item: item, to: album) }
                        else { try await GalleryFilesystemTransfer.move(item: item, to: album) }
                    }
                    await manager.loadAlbums()
                } catch {
                    await manager.loadAlbums()
                    manager.errorMessage = error.localizedDescription
                }
            }
        } else { moveToVault(album) }
        isPresented = false
    }
}

struct GalleryToastBanner: View {
    let toast: GalleryToast

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.callout.weight(.bold))
                .foregroundStyle(tint)

            Text(toast.message)
                .font(.callout.weight(.semibold))
                .foregroundStyle(LensLabTheme.ink)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(tint.opacity(0.42), lineWidth: 1)
        }
    }

    private var icon: String {
        switch toast.kind {
        case .info:
            return "info.circle.fill"
        case .success:
            return "checkmark.circle.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .error:
            return "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch toast.kind {
        case .info:
            return LensLabTheme.cyan
        case .success:
            return LensLabTheme.green
        case .warning:
            return LensLabTheme.orange
        case .error:
            return LensLabTheme.red
        }
    }
}

private struct GalleryPromptIcon: View {
    let systemName: String
    let tint: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 24, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 42, height: 42)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct GalleryMessageBanner: View {
    let message: String
    let tint: Color
    let icon: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(message)
                .font(.callout)
                .foregroundStyle(LensLabTheme.ink)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(tint.opacity(0.24), lineWidth: 1)
        }
    }
}

private struct GalleryLoadingCard: View {
    let title: String

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(LensLabTheme.mutedInk)
        }
        .frame(maxWidth: .infinity)
        .padding(36)
        .lensLabCard()
    }
}

private struct GalleryEmptyCard: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(LensLabTheme.mutedInk.opacity(0.68))

            Text(title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(LensLabTheme.ink)

            Text(message)
                .font(.callout)
                .foregroundStyle(LensLabTheme.mutedInk)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(38)
        .lensLabCard()
    }
}

private struct GalleryAssetBadge: View {
    let text: String
    let icon: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.caption2.weight(.bold))
            Text(text)
                .font(.caption2.weight(.bold))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(tint, in: Capsule())
    }
}

private struct GalleryDestructiveButtonStyle: ButtonStyle {
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(isEnabled ? tint : LensLabTheme.mutedInk)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.opacity(isEnabled ? 0.12 : 0.05))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(tint.opacity(isEnabled ? 0.45 : 0.18), lineWidth: 1)
            }
            .opacity(isEnabled ? 1 : 0.62)
            .scaleEffect(configuration.isPressed && isEnabled ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

#if DEBUG
    struct GalleryLayoutDebugView: View {
        private struct Sample: Identifiable {
            let id: String
            let title: String
            let itemCount: Int
            let tint: Color
        }

        private let samples = [
            Sample(id: "city", title: "Misc", itemCount: 16, tint: LensLabTheme.orange),
            Sample(id: "reframe", title: "Spatial Reframe RPA Demo Source", itemCount: 2, tint: LensLabTheme.blue),
            Sample(
                id: "proof", title: "Spatial Reframe Video — proof-source-3s — fd80a90d", itemCount: 0,
                tint: LensLabTheme.cyan),
            Sample(id: "vacation", title: "SVT Proxy — Vacation", itemCount: 3, tint: LensLabTheme.green),
            Sample(id: "family", title: "SVT Proxy — Family", itemCount: 3, tint: LensLabTheme.red),
            Sample(id: "screens", title: "SVT Proxy — Screenshots", itemCount: 2, tint: LensLabTheme.blue),
            Sample(id: "duplicates", title: "SVT Proxy — Duplicates", itemCount: 2, tint: LensLabTheme.orange),
        ]
        @State private var albumVisibility: GalleryAlbumVisibility = .visible

        var body: some View {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 14) {
                    LensLabToolHeader(
                        title: "Gallery Layout",
                        subtitle: "Deterministic desktop fixture for card geometry and contrast checks.",
                        icon: "square.grid.3x3",
                        tint: LensLabTheme.cyan,
                        status: "\(samples.count) fixtures"
                    )

                    HStack(spacing: 12) {
                        Text("Album visibility")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(LensLabTheme.ink)

                        GalleryVisibilityToggle(
                            selection: $albumVisibility,
                            visibleCount: samples.count,
                            hiddenCount: 0
                        )

                        Spacer(minLength: 12)

                        Button("Select") {}
                            .buttonStyle(LensLabSecondaryButtonStyle())
                        Button("Refresh") {}
                            .buttonStyle(LensLabSecondaryButtonStyle())
                    }
                    .padding(14)
                    .lensLabCard()

                    LensLabSection(
                        title: "Albums",
                        subtitle: "Cards must remain inside their grid cells at every supported window width."
                    ) {
                        LazyVGrid(
                            columns: [
                                GridItem(.adaptive(minimum: 180, maximum: 250), spacing: 12, alignment: .top)
                            ], spacing: 12
                        ) {
                            ForEach(Array(samples.enumerated()), id: \.element.id) { index, sample in
                                GalleryAlbumCard(
                                    id: sample.id,
                                    title: sample.title,
                                    assetCount: sample.itemCount,
                                    isSelectionMode: false,
                                    isSelected: index == 1,
                                    isHidden: false,
                                    cover: {
                                        GalleryLayoutDebugCover(index: index, tint: sample.tint)
                                    },
                                    action: {}
                                )
                                .frame(maxWidth: .infinity, alignment: .top)
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .accessibilityIdentifier("svt-gallery-layout-debug")
        }
    }

    private struct GalleryLayoutDebugCover: View {
        let index: Int
        let tint: Color

        var body: some View {
            ZStack {
                LinearGradient(
                    colors: [tint.opacity(0.72), LensLabTheme.previewSurface.opacity(0.90)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                Image(systemName: index.isMultiple(of: 3) ? "building.2.crop.circle" : "photo.stack")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
            }
        }
    }
#endif

#Preview {
    GalleryView(isPresented: .constant(true))
}

#if os(visionOS)
import UIKit

/// A share owns its temporary files until the system activity sheet is dismissed.
private struct GallerySharePayload: Identifiable {
    let id = UUID()
    let directory: URL
    let files: [URL]
}

@MainActor
final class GalleryShareController: ObservableObject {
    @Published fileprivate var payload: GallerySharePayload?
    @Published var error: String?
    @Published private(set) var isPreparing = false
    @Published private(set) var isCancelling = false
    private var preparation: Task<Void, Never>?
    private var activeDirectory: URL?

    func start(assets: [PHAsset]) {
        guard !assets.isEmpty, !isPreparing, payload == nil else { return }
        isPreparing = true
        isCancelling = false
        error = nil
        // The array holds the exact assets selected at the time the button was pressed.
        preparation = Task {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("GalleryShare-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var files: [URL] = []
                for asset in assets {
                    try Task.checkCancellation()
                    let resources = PHAssetResource.assetResources(for: asset).filter {
                        switch $0.type {
                        case .photo, .alternatePhoto, .video, .pairedVideo: return true
                        default: return false
                        }
                    }
                    guard !resources.isEmpty else {
                        throw NSError(domain: "GalleryShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "An original file is not available for one of the selected items."])
                    }
                    for resource in resources {
                        try Task.checkCancellation()
                        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let name = (resource.originalFilename as NSString).lastPathComponent
                        let destination = folder.appendingPathComponent(name.isEmpty ? UUID().uuidString : name)
                        let options = PHAssetResourceRequestOptions()
                        options.isNetworkAccessAllowed = true
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                            PHAssetResourceManager.default().writeData(for: resource, toFile: destination, options: options) { error in
                                if let error { continuation.resume(throwing: error) }
                                else { continuation.resume() }
                            }
                        }
                        try Task.checkCancellation()
                        files.append(destination)
                    }
                }
                activeDirectory = directory
                payload = GallerySharePayload(directory: directory, files: files)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                self.error = Task.isCancelled ? "Sharing was cancelled." : "Could not prepare the original files: \(error.localizedDescription)"
            }
            isPreparing = false
            isCancelling = false
            preparation = nil
        }
    }

    func cancel() {
        isCancelling = true
        preparation?.cancel()
    }

    func tearDown() {
        preparation?.cancel()
        if !isPreparing { finish() }
    }

    fileprivate func finish() {
        if let directory = activeDirectory { try? FileManager.default.removeItem(at: directory) }
        activeDirectory = nil
        payload = nil
    }
}

private struct GalleryActivitySheet: UIViewControllerRepresentable {
    let files: [URL]
    let finish: (Error?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: files, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, error in finish(error) }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct GallerySharingModifier: ViewModifier {
    @ObservedObject var sharing: GalleryShareController
    func body(content: Content) -> some View {
        content
            .onDisappear { sharing.tearDown() }
            .sheet(item: $sharing.payload, onDismiss: { sharing.finish() }) { payload in
                GalleryActivitySheet(files: payload.files) { error in
                    Task { @MainActor in
                        sharing.finish()
                        if let error { sharing.error = "Sharing failed: \(error.localizedDescription)" }
                    }
                }
            }
            .overlay {
                if sharing.isPreparing {
                    VStack(spacing: 12) {
                        ProgressView(sharing.isCancelling ? "Cancelling…" : "Preparing original files…")
                        Button("Cancel") { sharing.cancel() }
                            .disabled(sharing.isCancelling)
                    }
                    .padding(24)
                    .glassBackgroundEffect()
                }
            }
            .alert("Sharing", isPresented: Binding(
                get: { sharing.error != nil },
                set: { if !$0 { sharing.error = nil } }
            )) {
                Button("OK", role: .cancel) { sharing.error = nil }
            } message: { Text(sharing.error ?? "") }
    }
}

extension View {
    func gallerySharing(_ sharing: GalleryShareController) -> some View {
        modifier(GallerySharingModifier(sharing: sharing))
    }
}
#endif

struct GalleryAlbumDeletionSheet: View {
    let plan: GalleryAlbumDeletionPlan
    var isRecoveryReview = false
    var completed: () -> Void = {}
    @ObservedObject private var vault = GalleryVaultService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 18) {
            Text("Delete “\(plan.title)”?").font(.title2)
            if isRecoveryReview {
                if plan.hadPhotosAlbum || vault.pendingAlbumDeletion?.plan.hadPhotosAlbum == false {
                    Text(plan.hadPhotosAlbum
                         ? "The Photos album still exists. Keep Album clears the interrupted request without changing the album or its vault items."
                         : "This vault-only album has not been removed. Keep Album clears the interrupted request without changing its items or memberships.")
                    Button("Keep Album") {
                        Task { @MainActor in
                            do { try await vault.keepInterruptedAlbum(); dismiss() }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    .buttonStyle(LensLabSecondaryButtonStyle())
                    .accessibilityIdentifier("gallery-album-delete-keep")
                } else {
                    Text("The Photos album is already gone. Its remaining vault files were kept. Choose below to finish the vault cleanup; the Photos change cannot be undone here.")
                }
            }
            Text("\(plan.photoIDs.count) Photos items and \(plan.visibleVaultCount) vault items.")
                .accessibilityIdentifier("gallery-album-delete-counts")
            Text("\(plan.sharedPhotoCount) Photos items and \(plan.visibleVaultCount - plan.recycledVaultIDs.count) vault items also belong to other albums and will stay there.")
            Button("Delete Album Only") { perform(includingItems: false) }
                .buttonStyle(LensLabSecondaryButtonStyle())
                .accessibilityIdentifier("gallery-album-delete-only")
            Text("Photos items stay in your library. Vault items stay private. Items with no other album appear in Unfiled. Restore will not recreate this album.")
                .font(.callout)
            Button("Delete Album and Items", role: .destructive) { perform(includingItems: true) }
                .buttonStyle(LensLabPrimaryButtonStyle())
                .accessibilityIdentifier("gallery-album-delete-items")
            Text("\(plan.photoIDs.count) Photos items move to this app's Recycle Bin. \(plan.recycledVaultIDs.count) vault items with no other album move to Private Vault Recycle Bin. The other \(plan.visibleVaultCount - plan.recycledVaultIDs.count) shared vault items stay in their albums.")
                .font(.callout)
                .accessibilityIdentifier("gallery-album-delete-warning")
            if vault.isBusy { ProgressView("Deleting album…") }
            if let error { Text(error).foregroundStyle(.red) }
            Button("Cancel") { dismiss() }.buttonStyle(LensLabSecondaryButtonStyle())
        }
        .padding(24)
        }
        .scrollIndicators(.visible)
        .frame(width: 600, height: 720)
        .foregroundStyle(LensLabTheme.ink)
        .galleryLightBackdrop(cornerRadius: 24)
        .disabled(vault.isBusy)
        .onDisappear { vault.isReviewingAlbumDeletion = false }
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked { dismiss() }
        }
    }

    private func perform(includingItems: Bool) {
        Task { @MainActor in
            do {
                try await vault.deleteAlbum(plan, includingItems: includingItems)
                completed()
                dismiss()
            } catch { if plan.vaultRecords.isEmpty || vault.isUnlocked { self.error = error.localizedDescription } }
        }
    }
}
