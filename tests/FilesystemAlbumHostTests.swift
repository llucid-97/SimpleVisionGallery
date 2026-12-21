// Generated media names and bytes only. No access to a real photo library or gallery store.
import Foundation

@main struct FilesystemAlbumHostTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        let source = root.appendingPathComponent("Source", isDirectory: true)
        let target = root.appendingPathComponent("Target", isDirectory: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        let supported = ["1.JPG", "2.jpeg", "3.png", "4.heic", "5.webp", "6.tiff", "7.tif",
                         "8.mp4", "9.mov", "10.m4v", "11.sharpscene"]
        for name in supported.map({ "nested/" + $0 }) + [
            ".DS_Store", "._junk.jpeg", ".Trash/a.mov", ".hidden/b.webp", "skip.txt", "test.app/hidden.png"
        ] {
            let url = source.appendingPathComponent(name)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: url)
        }
        try files.createSymbolicLink(at: source.appendingPathComponent("alias.jpg"),
                                     withDestinationURL: source.appendingPathComponent("nested/1.JPG"))
        let store = GalleryFilesystemAlbumService(root: root)
        let initial = try await store.albums()
        precondition(initial.count == 1 && initial[0].isBuiltInPreCooked && initial[0].isAvailable)
        let a = try await store.addFolder(source)
        let b = try await store.addFolder(target)
        let nested = try await store.createSubfolder(named: "Created by Gallery", in: a.id)
        precondition(nested.deletingLastPathComponent().standardizedFileURL == source.standardizedFileURL)
        precondition(files.fileExists(atPath: nested.path))
        for invalid in ["", "..", ".hidden", "../escape", "nested/escape", "nested\\escape"] {
            do {
                _ = try await store.createSubfolder(named: invalid, in: a.id)
                preconditionFailure("Unsafe subfolder name was accepted: \(invalid)")
            } catch { }
        }
        do {
            _ = try await store.createSubfolder(named: "Created by Gallery", in: a.id)
            preconditionFailure("An existing subfolder was overwritten")
        } catch { }
        let items = try await store.records(in: a.id)
        precondition(items.count == supported.count && Set(items.map(\.filename)) == Set(supported), "Indexed files \(items.map(\.relativePath))")
        precondition(items.filter { $0.mediaKind == .video }.count == 3)
        let scene = items.first { $0.mediaKind == .sharpScene }!
        let reopened = GalleryFilesystemAlbumService(root: root)
        let restored = try await reopened.albums()
        precondition(restored.contains { $0.id == a.id && $0.bookmarkData != nil && $0.isAvailable })
        let reindexed = try await reopened.records(in: a.id)
        precondition(Set(reindexed.map(\.id)) == Set(items.map(\.id)))
        typealias Policy = GalleryFilesystemTransferPolicy
        let stores: [Policy.Store] = [.photos, .filesystem]
        for from in stores {
            for to in stores {
                precondition(Policy.allows(.photo, from: from, to: to))
                precondition(Policy.allows(.video, from: from, to: to))
                precondition(Policy.allows(.sharpScene, from: from, to: to) == (from == .filesystem && to == .filesystem))
            }
        }
        let first = try await reopened.copy(scene, to: b.id, move: false)
        let bytes = try Data(contentsOf: scene.fileURL)
        let second = try await reopened.copy(scene, to: b.id, move: true)
        let copies = try [first, second].map { try Data(contentsOf: $0) }
        precondition(first != second && copies == [bytes, bytes] && !files.fileExists(atPath: scene.fileURL.path))
        let imported = try await reopened.importScene(first)
        precondition(imported.deletingLastPathComponent().lastPathComponent == "PreCookedScenes")
        let stale = items.first { $0.mediaKind == .photo }!
        let replacementBytes = Data("replacement contents at the same path".utf8)
        try replacementBytes.write(to: stale.fileURL, options: .atomic)
        do {
            try await reopened.delete(stale)
            preconditionFailure("A replaced file was deleted")
        } catch { }
        let kept = try Data(contentsOf: stale.fileURL)
        precondition(kept == replacementBytes)
        do {
            _ = try await reopened.copy(stale, to: UUID(), move: true)
            preconditionFailure("A missing destination succeeded")
        } catch { }
        precondition(files.fileExists(atPath: stale.fileURL.path))
        try files.removeItem(at: source)
        let offline = try await reopened.albums()
        precondition(offline.contains { $0.id == a.id && !$0.isAvailable })
        let replacement = root.appendingPathComponent("Replacement", isDirectory: true)
        try files.createDirectory(at: replacement, withIntermediateDirectories: true)
        try await reopened.relink(a.id, to: replacement)
        let online = try await GalleryFilesystemAlbumService(root: root).albums()
        precondition(online.contains { $0.id == a.id && $0.isAvailable && $0.dateAdded == a.dateAdded })
        do {
            try await reopened.delete(stale)
            preconditionFailure("An old record survived relinking")
        } catch { }
        try await reopened.removeAlbum(b.id)
        let remaining = try await reopened.albums()
        precondition(!remaining.contains { $0.id == b.id } && files.fileExists(atPath: first.path))
        print("PASS: filesystem indexing, bookmarks, relink, transfer policy, collision handling and unlink")
    }
}
