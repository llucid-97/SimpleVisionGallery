#if os(visionOS) || os(macOS)
import Foundation
import ImageIO
import AVFoundation

actor GalleryFilesystemAlbumService {
    static let shared = GalleryFilesystemAlbumService()

    private struct StoredAlbums: Codable { var albums: [GalleryFilesystemAlbum] }
    private var storedAlbums: [GalleryFilesystemAlbum]?
    private let sandboxRoot: URL?

    init(root: URL? = nil) { sandboxRoot = root }

    func albums() throws -> [GalleryFilesystemAlbum] {
        var albums = try loadStore()
        let root = try preCookedURL(create: true)
        if !albums.contains(where: { $0.id == GalleryFilesystemAlbum.preCookedID }) {
            albums.append(GalleryFilesystemAlbum(id: GalleryFilesystemAlbum.preCookedID, name: "Pre-Cooked Scenes", bookmarkData: nil,
                isBuiltInPreCooked: true, isAvailable: true, lastKnownPathHint: root.path, dateAdded: Date()))
        }
        for index in albums.indices where !albums[index].isBuiltInPreCooked {
            guard let bookmark = albums[index].bookmarkData else { albums[index].isAvailable = false; continue }
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                var isDirectory: ObjCBool = false
                #if os(macOS)
                let scopeValid = access || FileManager.default.fileExists(atPath: url.path)
                #else
                let scopeValid = access
                #endif
                let exists = scopeValid && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
                albums[index].isAvailable = exists
                if exists {
                    albums[index].lastKnownPathHint = url.path
                    if stale { albums[index].bookmarkData = try Self.makeBookmark(for: url) }
                }
            } catch { albums[index].isAvailable = false }
        }
        if albums != storedAlbums { try save(albums) }
        return albums.sorted { $0.dateAdded < $1.dateAdded }
    }

    func addFolder(_ url: URL) throws -> GalleryFilesystemAlbum {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let scopeValid = access || FileManager.default.fileExists(atPath: url.path)
        #else
        let scopeValid = access
        #endif
        var isDirectory: ObjCBool = false
        guard scopeValid, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        let data = try Self.makeBookmark(for: url)
        let album = GalleryFilesystemAlbum(id: UUID(), name: url.lastPathComponent, bookmarkData: data,
            isBuiltInPreCooked: false, isAvailable: true, lastKnownPathHint: url.path, dateAdded: Date())
        var all = try loadStore(); all.append(album); try save(all)
        return album
    }

    func relink(_ id: UUID, to url: URL) throws {
        guard id != GalleryFilesystemAlbum.preCookedID else { throw GalleryFilesystemError.missingAlbum }
        var all = try loadStore()
        guard let index = all.firstIndex(where: { $0.id == id }) else { throw GalleryFilesystemError.missingAlbum }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let scopeValid = access || FileManager.default.fileExists(atPath: url.path)
        #else
        let scopeValid = access
        #endif
        var isDirectory: ObjCBool = false
        guard scopeValid, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        let data = try Self.makeBookmark(for: url)
        all[index].bookmarkData = data
        all[index].lastKnownPathHint = url.path
        all[index].isAvailable = true
        all[index].name = url.lastPathComponent
        try save(all)
    }

    /// Creates a child folder inside a linked gallery and returns its URL.
    /// The name must be one path component so callers cannot escape the gallery root.
    func createSubfolder(named name: String, in id: UUID) throws -> URL {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, cleanName != ".", cleanName != "..",
              !cleanName.contains("/"), !cleanName.contains("\\"),
              !cleanName.hasPrefix(".") else { throw GalleryFilesystemError.unsupportedFile }
        let targetAlbum = try album(id)
        let root = try resolveRoot(targetAlbum).standardizedFileURL
        let access = root.startAccessingSecurityScopedResource()
        let scoped = targetAlbum.bookmarkData != nil
        #if os(macOS)
        let scopeValid = access || !scoped || FileManager.default.fileExists(atPath: root.path)
        #else
        let scopeValid = access || !scoped
        #endif
        guard scopeValid else { throw GalleryFilesystemError.accessDenied }
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        let child = root.appendingPathComponent(cleanName, isDirectory: true).standardizedFileURL
        guard child.deletingLastPathComponent() == root else { throw GalleryFilesystemError.accessDenied }
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        return child
    }

    func removeAlbum(_ id: UUID) throws {
        guard id != GalleryFilesystemAlbum.preCookedID else { throw GalleryFilesystemError.missingAlbum }
        try save(loadStore().filter { $0.id != id })
    }

    func records(in id: UUID, coverOnly: Bool = false) async throws -> [GalleryFilesystemMediaRecord] {
        let album = try album(id)
        let root = try resolveRoot(album)
        let scoped = album.bookmarkData != nil
        let access = root.startAccessingSecurityScopedResource()
        #if os(macOS)
        let scopeValid = access || !scoped || FileManager.default.fileExists(atPath: root.path)
        #else
        let scopeValid = access || !scoped
        #endif
        guard scopeValid else { throw GalleryFilesystemError.accessDenied }
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey, .typeIdentifierKey]
        var result = try enumerateRecords(root: root, album: album, keys: keys, coverOnly: coverOnly)
        if coverOnly { return result }
        for index in result.indices where result[index].mediaKind == .video {
            let asset = AVURLAsset(url: result[index].fileURL)
            let time = try? await asset.load(.duration)
            result[index].duration = time?.seconds.isFinite == true ? time?.seconds : nil
            try Task.checkCancellation()
        }
        return result.sorted { $0.creationDate > $1.creationDate }
    }

    private func enumerateRecords(root: URL, album: GalleryFilesystemAlbum, keys: Set<URLResourceKey>, coverOnly: Bool) throws -> [GalleryFilesystemMediaRecord] {
        let id = album.id
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in true }) else { return [] }
        var result: [GalleryFilesystemMediaRecord] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let relative = String(url.path.dropFirst(root.path.count + (root.path.hasSuffix("/") ? 0 : 1)))
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let type = attrs[.type] as? FileAttributeType else { continue }
            let values = try? url.resourceValues(forKeys: keys)
            let hidden = url.lastPathComponent.hasPrefix(".") || values?.isHidden == true
            if type == .typeDirectory {
                if hidden || values?.isPackage == true || Self.packageExtensions.contains(url.pathExtension.lowercased()) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard type == .typeRegular, !hidden, let kind = Self.kind(for: url.pathExtension) else { continue }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let created = values?.creationDate ?? (attrs[.creationDate] as? Date) ?? .distantPast
            let modified = values?.contentModificationDate ?? (attrs[.modificationDate] as? Date) ?? created
            var width: Int?, height: Int?, duration: TimeInterval?
            if kind == .photo, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                width = props[kCGImagePropertyPixelWidth] as? Int
                height = props[kCGImagePropertyPixelHeight] as? Int
            }
            result.append(GalleryFilesystemMediaRecord(id: "filesystem:\(id.uuidString):\(relative)", albumID: id,
                fileURL: url, filename: url.lastPathComponent, mediaKind: kind, creationDate: created, modificationDate: modified,
                fileSize: size, pixelWidth: width, pixelHeight: height, duration: duration, albumBookmarkData: album.bookmarkData, relativePath: relative))
            if coverOnly { break }
        }
        return result
    }

    func importScene(_ url: URL) throws -> URL {
        guard Self.kind(for: url.pathExtension) == .sharpScene else { throw GalleryFilesystemError.unsupportedFile }
        return try write(url, filename: url.lastPathComponent, to: GalleryFilesystemAlbum.preCookedID)
    }

    func delete(_ record: GalleryFilesystemMediaRecord, expectedResourceID: (any NSCopying & NSSecureCoding & NSObjectProtocol)? = nil) throws {
        let album = try album(record.albumID)
        guard album.bookmarkData == record.albumBookmarkData else { throw GalleryFilesystemError.unavailableAlbum }
        let root = try resolveRoot(album)
        let scoped = album.bookmarkData != nil
        let access = root.startAccessingSecurityScopedResource()
        #if os(macOS)
        let scopeValid = access || !scoped || FileManager.default.fileExists(atPath: root.path)
        #else
        let scopeValid = access || !scoped
        #endif
        guard scopeValid else { throw GalleryFilesystemError.accessDenied }
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        let target = root.appendingPathComponent(record.relativePath).standardizedFileURL
        guard target.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else {
            throw GalleryFilesystemError.accessDenied
        }
        try verifyUnchanged(record, at: target, expectedResourceID: expectedResourceID)
        if sandboxRoot != nil {
            try FileManager.default.removeItem(at: target)
            return
        }
        do {
            try FileManager.default.trashItem(at: target, resultingItemURL: nil)
        } catch let error as CocoaError where error.code == .featureUnsupported {
            try FileManager.default.removeItem(at: target)
        }
    }

    func copy(_ record: GalleryFilesystemMediaRecord, to id: UUID, move: Bool) throws -> URL {
        let sourceAlbum = try album(record.albumID)
        guard sourceAlbum.bookmarkData == record.albumBookmarkData else { throw GalleryFilesystemError.unavailableAlbum }
        _ = try album(id)
        let sourceLease = try record.lease()
        defer { withExtendedLifetime(sourceLease) {} }
        try verifyUnchanged(record, at: sourceLease.url)
        let resourceID = try sourceLease.url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let target = try write(sourceLease.url, filename: record.filename, to: id, sourceLeaseHeld: true)
        if move { try delete(record, expectedResourceID: resourceID) }
        return target
    }

    func write(_ source: URL, filename: String, to id: UUID, sourceLeaseHeld: Bool = false) throws -> URL {
        guard Self.kind(for: URL(fileURLWithPath: filename).pathExtension) != nil else { throw GalleryFilesystemError.unsupportedFile }
        let destination = try album(id)
        let root = try resolveRoot(destination)
        let scoped = destination.bookmarkData != nil
        let destAccess = root.startAccessingSecurityScopedResource()
        #if os(macOS)
        let scopeValid = destAccess || !scoped || FileManager.default.fileExists(atPath: root.path)
        #else
        let scopeValid = destAccess || !scoped
        #endif
        guard scopeValid else { throw GalleryFilesystemError.accessDenied }
        defer { if destAccess { root.stopAccessingSecurityScopedResource() } }
        let sourceAccess = sourceLeaseHeld ? false : source.startAccessingSecurityScopedResource()
        #if os(macOS)
        let sourceScopeValid = sourceAccess || FileManager.default.fileExists(atPath: source.path)
        #else
        let sourceScopeValid = sourceLeaseHeld || sourceAccess || Self.isAppOwnedURL(source)
        #endif
        guard sourceScopeValid else { throw GalleryFilesystemError.accessDenied }
        defer { if sourceAccess { source.stopAccessingSecurityScopedResource() } }
        var destName = URL(fileURLWithPath: filename).lastPathComponent
        if destName.isEmpty || destName == "." || destName == ".." { throw GalleryFilesystemError.unsupportedFile }
        var target = root.appendingPathComponent(destName)
        let ext = target.pathExtension
        let stem = target.deletingPathExtension().lastPathComponent
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            destName = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
            target = root.appendingPathComponent(destName); suffix += 1
        }
        let temp = root.appendingPathComponent(".\(UUID().uuidString).pending")
        do {
            try FileManager.default.copyItem(at: source, to: temp)
            try FileManager.default.moveItem(at: temp, to: target)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        return target
    }

    private func album(_ id: UUID) throws -> GalleryFilesystemAlbum {
        if id == GalleryFilesystemAlbum.preCookedID {
            return GalleryFilesystemAlbum(id: id, name: "Pre-Cooked Scenes", bookmarkData: nil, isBuiltInPreCooked: true,
                isAvailable: true, lastKnownPathHint: nil, dateAdded: .distantPast)
        }
        guard let value = try loadStore().first(where: { $0.id == id }) else { throw GalleryFilesystemError.missingAlbum }
        guard value.isAvailable else { throw GalleryFilesystemError.unavailableAlbum }
        return value
    }

    private func resolveRoot(_ album: GalleryFilesystemAlbum) throws -> URL {
        if album.isBuiltInPreCooked { return try preCookedURL(create: true) }
        guard let data = album.bookmarkData else { throw GalleryFilesystemError.unavailableAlbum }
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            return url
        } catch { throw GalleryFilesystemError.unavailableAlbum }
    }

    private func preCookedURL(create: Bool) throws -> URL {
        let docs: URL
        if let sandboxRoot { docs = sandboxRoot }
        else { docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true) }
        let url = docs.appendingPathComponent("PreCookedScenes", isDirectory: true)
        if create { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        return url
    }

    private func loadStore() throws -> [GalleryFilesystemAlbum] {
        if let storedAlbums { return storedAlbums }
        let url = try storeURL()
        let values: [GalleryFilesystemAlbum]
        if FileManager.default.fileExists(atPath: url.path) {
            do { values = try JSONDecoder().decode(StoredAlbums.self, from: Data(contentsOf: url)).albums }
            catch { throw GalleryFilesystemError.corruptStore }
        } else {
            values = []
        }
        storedAlbums = values
        return values
    }

    private func save(_ albums: [GalleryFilesystemAlbum]) throws {
        let data = try JSONEncoder().encode(StoredAlbums(albums: albums))
        try data.write(to: storeURL(), options: .atomic)
        storedAlbums = albums
    }

    private func storeURL() throws -> URL {
        let base: URL
        if let sandboxRoot { base = sandboxRoot }
        else { base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("FilesystemAlbums.json")
    }

    private func verifyUnchanged(_ record: GalleryFilesystemMediaRecord, at url: URL,
                                 expectedResourceID: (any NSCopying & NSSecureCoding & NSObjectProtocol)? = nil) throws {
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey])
        guard values.isSymbolicLink != true, Int64(values.fileSize ?? -1) == record.fileSize,
              let changed = values.contentModificationDate,
              abs(changed.timeIntervalSince(record.modificationDate)) < 0.01 else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        if let expectedResourceID {
            guard let actualResourceID = values.fileResourceIdentifier,
                  expectedResourceID.isEqual(actualResourceID) else {
                throw GalleryFilesystemError.unavailableAlbum
            }
        }
    }

    private static func isAppOwnedURL(_ url: URL) -> Bool {
        let root = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).standardizedFileURL.path + "/"
        return url.standardizedFileURL.path.hasPrefix(root)
    }

    private static func makeBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private static func kind(for ext: String) -> GalleryFilesystemMediaKind? {
        switch ext.lowercased() {
        case "jpg", "jpeg", "png", "heic", "webp", "tiff", "tif": .photo
        case "mp4", "mov", "m4v": .video
        case "sharpscene": .sharpScene
        default: nil
        }
    }

    private static let packageExtensions: Set<String> = ["app", "bundle", "framework", "photoslibrary", "playground", "xcassets"]
}
#endif
