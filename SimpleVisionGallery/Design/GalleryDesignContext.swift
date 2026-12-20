@preconcurrency import Photos
import SwiftUI

/// A presentation-only adapter; GalleryManager keeps all Photos and selection logic.
struct GalleryDesignContext {
    let manager: GalleryManager
    let albums: [GalleryAlbum]
    let query: Binding<String>
    let isSelectingAlbums: Bool
    let selectedAlbumIDs: Set<String>
    let actions: AnyView
    let albumToolbar: AnyView
    let ornamentToolbar: AnyView
    let mediaContent: AnyView
    let emptyContent: AnyView
    let cover: (GalleryAlbum) -> AnyView
    let openAlbum: (GalleryAlbum) -> Void
    let renameAlbum: (GalleryAlbum) -> Void
    let deleteAlbum: (GalleryAlbum) -> Void
    let toggleVisibility: (GalleryAlbum) -> Void
    let moveAlbumToVault: (GalleryAlbum) -> Void
    let restoreAlbumFromVault: (GalleryAlbum) -> Void
    let selectSection: (GalleryLibrarySection) -> Void
    let reorderAlbumID: String?
    let beginReordering: (GalleryAlbum) -> Void
    let cancelReordering: () -> Void
    let reorderAlbum: (String, String, Bool) -> Void
    let showSettings: () -> Void
    let showVault: () -> Void
    let addFolder: () -> Void
    let importScene: () -> Void
    let relinkFolder: (GalleryAlbum) -> Void
    let removeFolder: (GalleryAlbum) -> Void

    var hasOpenAlbum: Bool { manager.selectedAlbum != nil }
}

struct GalleryDesignAlbumActions: View {
    let context: GalleryDesignContext
    let album: GalleryAlbum
    var body: some View {
        if let folder = album.filesystemAlbum {
            Button("Refresh", systemImage: "arrow.clockwise") {
                Task { await context.manager.refreshFilesystemAlbum(album) }
            }
            if folder.isBuiltInPreCooked {
                Button("Import .sharpscene…", systemImage: "square.and.arrow.down", action: context.importScene)
            } else {
                Button("Relink Folder…", systemImage: "link") { context.relinkFolder(album) }
                Button("Remove Album", systemImage: "folder.badge.minus") { context.removeFolder(album) }
            }
        } else if context.manager.canDeleteAlbum(album) {
            Button("Delete Album…", systemImage: "trash", role: .destructive) { context.deleteAlbum(album) }
                .disabled(context.manager.isPerformingOperation || GalleryVaultService.shared.isBusy)
                .accessibilityIdentifier("gallery-album-delete")
        }
        if album.filesystemAlbum == nil {
            Button("Sort", systemImage: "arrow.up.arrow.down") { context.beginReordering(album) }
        }
        if context.manager.hasVaultRecords(in: album) {
            Button("Restore Private Items to Photos", systemImage: "lock.open") {
                context.restoreAlbumFromVault(album)
            }
            .disabled(GalleryVaultService.shared.isBusy)
        }
        if album.collection != nil {
            Button("Move Album to Private Vault", systemImage: "lock") {
                context.moveAlbumToVault(album)
            }
            .disabled(context.manager.isPerformingOperation || GalleryVaultService.shared.isBusy)
            Button(context.manager.isAlbumHidden(album) ? "Show Album in List" : "Hide Album from List",
                systemImage: context.manager.isAlbumHidden(album) ? "eye" : "eye.slash") {
                context.toggleVisibility(album)
            }
            if album.collection?.canPerform(.rename) == true {
                Button("Rename Album", systemImage: "pencil") { context.renameAlbum(album) }
            }
        }
    }
}

struct GalleryDesignSearchField: View {
    @Binding var query: String
    var placeholder = "Find an album"
    var isSearching = false
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(placeholder, text: $query, prompt: Text(placeholder).foregroundStyle(LensLabTheme.mutedInk))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("gallery-album-search")
            if isSearching { ProgressView().controlSize(.small) }
            if !query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .frame(width: 60, height: 60)
            }
        }
        .font(.body)
        .padding(.horizontal, 16)
        .frame(minHeight: 68)
        .galleryLightSurface(role: .control, cornerRadius: 18)
    }
}
