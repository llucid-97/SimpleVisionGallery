import Foundation
final class Collection {
    enum Action { case addContent }
    let allowed: Bool
    init(_ allowed: Bool = true) { self.allowed = allowed }
    func canPerform(_ action: Action) -> Bool { allowed }
}
struct GalleryAlbum { let id: String; let title: String; let collection: Collection?; var filesystemAlbum: Folder? = nil }
struct Folder { let isAvailable: Bool }
enum GalleryRecycleBin {
    static func isRecycleBin(_ album: GalleryAlbum) -> Bool { isRecycleBinTitle(album.title) }
    static func isRecycleBinTitle(_ title: String?) -> Bool { title?.lowercased() == "recycle bin" }
}
@main struct Harness {
    @MainActor static func main() {
        let suite = "gallery.test.history.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["legacy", "shared"], forKey: "gallery.recentMoveDestinationIDs.v1")
        let legacy = GalleryAlbum(id: "legacy", title: "Legacy", collection: Collection())
        let photo = GalleryAlbum(id: "shared", title: "Photos", collection: Collection())
        let folder = GalleryAlbum(id: "folder", title: "Folder", collection: nil, filesystemAlbum: Folder(isAvailable: true))
        let history = GalleryMoveHistory(defaults: defaults)
        precondition(history.recentAlbums(from: [legacy, photo], excluding: nil).map(\.id) == ["legacy", "shared"])
        history.recordSuccessfulMove(to: folder.id)
        let reloaded = GalleryMoveHistory(defaults: defaults)
        precondition(reloaded.recentAlbums(from: [folder, legacy, photo], excluding: nil).map(\.id) == ["folder", "legacy", "shared"])
        precondition(reloaded.recentAlbums(from: [folder], excluding: folder.id).isEmpty)
        let offline = GalleryAlbum(id: folder.id, title: "Folder", collection: nil, filesystemAlbum: Folder(isAvailable: false))
        precondition(reloaded.recentAlbums(from: [offline], excluding: nil).isEmpty)
        reloaded.recordSuccessfulMove(to: "shared")
        precondition(reloaded.recentAlbums(from: [photo], excluding: nil).map(\.id) == ["shared"])
        precondition(defaults.stringArray(forKey: "gallery.recentMoveDestinations.v2")!.allSatisfy { !$0.contains("Folder") && !$0.contains("Photos") })
        print("PASS: migration, folder availability, ordering, bound, exclusion, persistence")
    }
}
