import SwiftUI

private struct GalleryShareInboxModifier: ViewModifier {
    @MainActor private static var presentationClaimed = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var activeBatch: GalleryShareInbox.Batch?
    @MainActor private static var deferredBatchID: String?

    func body(content: Content) -> some View {
        content
            .task { await checkInbox() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Self.deferredBatchID = nil
                    Task { await checkInbox() }
                }
            }
            .sheet(item: $activeBatch, onDismiss: {
                Self.presentationClaimed = false
                if Self.deferredBatchID == nil { Task { await checkInbox() } }
            }) { batch in
                GalleryShareInboxImportView(batch: batch) { completed in
                    Self.deferredBatchID = completed ? nil : batch.id
                    activeBatch = nil
                }
            }
    }

    @MainActor private func checkInbox() async {
        guard activeBatch == nil, !Self.presentationClaimed else { return }
        do {
            if let batch = try GalleryShareInbox.pendingBatches().first(where: { $0.id != Self.deferredBatchID }) {
                Self.presentationClaimed = true
                activeBatch = batch
            }
        }
        catch { }
    }
}

extension View {
    func galleryShareInbox() -> some View { modifier(GalleryShareInboxModifier()) }
}

private struct GalleryShareInboxImportView: View {
    let batch: GalleryShareInbox.Batch
    let onDone: (Bool) -> Void
    @State private var albums: [GalleryFilesystemAlbum] = []
    @State private var selectedID = GalleryFilesystemAlbum.preCookedID
    @State private var isImporting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Shared items") {
                    ForEach(Array(batch.items.enumerated()), id: \.offset) { _, item in
                        Label(item.filename, systemImage: item.typeIdentifier.contains("movie") ? "film" : "photo")
                            .lineLimit(2)
                    }
                }
                Section("Filesystem gallery") {
                    Picker("Save to", selection: $selectedID) {
                        ForEach(albums.filter(\.isAvailable)) { album in
                            Text(album.name).tag(album.id)
                        }
                    }
                    .disabled(isImporting)
                    Text("The originals stay in the source app.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Save Shared Items")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Later") { onDone(false) }.disabled(isImporting) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isImporting ? "Saving…" : "Save") { Task { await importItems() } }
                        .disabled(isImporting || albums.filter(\.isAvailable).isEmpty)
                }
            }
            .task { await loadAlbums() }
        }
        .interactiveDismissDisabled()
        .frame(minWidth: 460, minHeight: 360)
    }

    @MainActor private func loadAlbums() async {
        do {
            albums = try await GalleryFilesystemAlbumService.shared.albums()
            if !albums.contains(where: { $0.id == selectedID && $0.isAvailable }), let first = albums.first(where: \.isAvailable) {
                selectedID = first.id
            }
        } catch { errorMessage = error.localizedDescription }
    }

    @MainActor private func importItems() async {
        guard !isImporting else { return }
        isImporting = true
        errorMessage = nil
        do {
            let currentBatch = try GalleryShareInbox.pendingBatches().first(where: { $0.id == batch.id }) ?? batch
            for item in currentBatch.items {
                if item.imported { continue }
                let source = try GalleryShareInbox.file(for: item, in: currentBatch)
                _ = try await GalleryFilesystemAlbumService.shared.write(source, filename: item.filename, to: selectedID, sourceLeaseHeld: true)
                try GalleryShareInbox.markImported(item, in: currentBatch)
            }
            try GalleryShareInbox.remove(currentBatch)
            NotificationCenter.default.post(name: .galleryFilesystemDidChange, object: nil)
            onDone(true)
        } catch {
            errorMessage = "Import stopped. Completed items are recorded, and the remaining items are available to retry. \(error.localizedDescription)"
        }
        isImporting = false
    }
}
