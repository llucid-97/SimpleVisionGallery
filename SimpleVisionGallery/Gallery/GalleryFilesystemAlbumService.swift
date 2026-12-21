#if os(visionOS) || os(macOS)
import Foundation
import ImageIO
import AVFoundation

actor GalleryFilesystemAlbumService {
    static let shared = GalleryFilesystemAlbumService()

    private struct StoredAlbums: Codable { var albums: [GalleryFilesystemAlbum] }
    private var storedAlbums: [GalleryFilesystemAlbum]?
    let sandboxRoot: URL?
    private var recordIndex: [UUID: [GalleryFilesystemMediaRecord]] = [:]
    private var loadedRecordIndexes: Set<UUID> = []
    private var indexGenerations: [UUID: Int] = [:]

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

    private func linkedIdentities(_ albums: [GalleryFilesystemAlbum]) -> [GalleryFileIdentity] {
        albums.compactMap { album in
            guard let root = try? resolveRoot(album) else { return nil }
            let access = root.startAccessingSecurityScopedResource()
            defer { if access { root.stopAccessingSecurityScopedResource() } }
            return GalleryFileIdentity(root)
        }
    }

    /// Resolve only a selected root. Links encountered inside a gallery are
    /// still skipped, so a recursive scan cannot escape its grant.
    private func selectedRoot(_ url: URL) throws -> URL {
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isAliasFileKey])
        if values.isSymbolicLink == true { return url.resolvingSymlinksInPath().standardizedFileURL }
        if values.isAliasFile == true { return try URL(resolvingAliasFileAt: url, options: [.withoutUI]) }
        return url
    }

    private func withSelectedRoot<T>(_ selection: URL, perform: (URL) throws -> T) throws -> T {
        let pickerAccess = selection.startAccessingSecurityScopedResource()
        defer { if pickerAccess { selection.stopAccessingSecurityScopedResource() } }
        let url = try selectedRoot(selection)
        let targetAccess = url != selection && url.startAccessingSecurityScopedResource()
        defer { if targetAccess { url.stopAccessingSecurityScopedResource() } }
        let access = pickerAccess || targetAccess
        #if os(macOS)
        let scopeValid = access || FileManager.default.fileExists(atPath: url.path)
        #else
        let scopeValid = access
        #endif
        var isDirectory: ObjCBool = false
        guard scopeValid, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        return try perform(url)
    }

    func addFolders(_ urls: [URL]) throws -> [GalleryFilesystemAlbum] {
        var all = try albums()
        let linked = linkedIdentities(all)
        var knownPaths = Set(linked.map(\.path))
        var knownIDs = Set(linked.compactMap(\.resourceID))
        var added: [GalleryFilesystemAlbum] = []
        for selection in urls {
            try withSelectedRoot(selection) { url in
                let identity = GalleryFileIdentity(url)
                let newPath = knownPaths.insert(identity.path).inserted
                let newResource = identity.resourceID.map { knownIDs.insert($0).inserted } ?? true
                guard newPath && newResource else { return }
                // Create each bookmark while its picker-provided security scope is active.
                let data = try Self.makeBookmark(for: url)
                let album = GalleryFilesystemAlbum(id: UUID(), name: url.lastPathComponent, bookmarkData: data,
                    isBuiltInPreCooked: false, isAvailable: true, lastKnownPathHint: url.path, dateAdded: Date())
                all.append(album)
                added.append(album)
            }
        }
        if !added.isEmpty { try save(all) }
        return added
    }

    func relink(_ id: UUID, to selection: URL) throws {
        guard id != GalleryFilesystemAlbum.preCookedID else { throw GalleryFilesystemError.missingAlbum }
        var all = try loadStore()
        guard let index = all.firstIndex(where: { $0.id == id }) else { throw GalleryFilesystemError.missingAlbum }
        try withSelectedRoot(selection) { url in
            let identity = GalleryFileIdentity(url)
            guard !linkedIdentities(all.filter { $0.id != id }).contains(where: {
                $0.path == identity.path || (identity.resourceID != nil && $0.resourceID == identity.resourceID)
            }) else { throw GalleryFilesystemError.alreadyLinked }
            let data = try Self.makeBookmark(for: url)
            all[index].bookmarkData = data
            all[index].lastKnownPathHint = url.path
            all[index].isAvailable = true
            all[index].name = url.lastPathComponent
        }
        try save(all)
        discardIndex(for: id)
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
        discardIndex(for: id)
    }

    private func discardIndex(for id: UUID) {
        recordIndex.removeValue(forKey: id)
        loadedRecordIndexes.remove(id)
        indexGenerations[id, default: 0] += 1
        try? FileManager.default.removeItem(at: indexURL(for: id))
    }

    func records(in id: UUID) async throws -> [GalleryFilesystemMediaRecord] {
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
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey, .fileResourceIdentifierKey]
        invalidateIndex(for: id)
        let generation = indexGenerations[id, default: 0]
        let cached = index(for: id)
        let cachedByPath = Dictionary(cached.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        let excludedRecycleRoot = try recycleRoot.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.resolvingSymlinksInPath().path
        if rootPath == excludedRecycleRoot.path || rootPath.hasPrefix(excludedRecycleRoot.path + "/") { return [] }
        var result = try await Task.detached(priority: .utility) {
            try Self.enumerateRecords(root: root, album: album, keys: keys,
                                      excludedRoot: excludedRecycleRoot, reusing: cachedByPath)
        }.value
        try Task.checkCancellation()
        for index in result.indices where result[index].mediaKind == .video {
            if let old = cachedByPath[result[index].relativePath],
               old.fileSize == result[index].fileSize, old.modificationDate == result[index].modificationDate,
               old.fileIdentity == result[index].fileIdentity {
                result[index].duration = old.duration
                continue
            }
            let asset = AVURLAsset(url: result[index].fileURL)
            let time = try? await asset.load(.duration)
            result[index].duration = time?.seconds.isFinite == true ? time?.seconds : nil
            try Task.checkCancellation()
        }
        result.sort { $0.creationDate > $1.creationDate }
        let currentAlbum = try? self.album(id)
        guard indexGenerations[id, default: 0] == generation,
              currentAlbum?.bookmarkData == album.bookmarkData else { throw CancellationError() }
        recordIndex[id] = result
        loadedRecordIndexes.insert(id)
        if result != cached { try? persistIndex(result, for: id) }
        return result
    }

    /// Returns the last persisted scan without touching the linked directory.
    /// The UI can show this immediately while `records(in:)` reconciles it.
    func cachedRecords(in id: UUID) -> [GalleryFilesystemMediaRecord] { index(for: id) }

    func invalidateIndex(for id: UUID) {
        indexGenerations[id, default: 0] += 1
    }

    /// Retire every album-local ID for the removed directory entry, including
    /// indexes that have not yet been opened since launch.
    func removeCachedRecord(_ source: GalleryFilesystemMediaRecord) {
        let identity = source.fileIdentity ?? GalleryFileIdentity(source.fileURL)
        var removed: Set<String> = [source.id]
        let albums = (try? loadStore()) ?? []
        let overlappingRoots = Set(albums.compactMap { album -> UUID? in
            guard let hint = album.lastKnownPathHint, identity.path.hasPrefix(hint + "/") else { return nil }
            return album.id
        })
        let ids = Set(albums.map(\.id)).union(recordIndex.keys).union([source.albumID, GalleryFilesystemAlbum.preCookedID])
        for id in ids {
            var records = index(for: id)
            let oldCount = records.count
            records.removeAll { record in
                let other = record.fileIdentity ?? GalleryFileIdentity(record.fileURL)
                let sameResource = identity.resourceID != nil && identity.resourceID == other.resourceID
                guard record.id == source.id || other.path == identity.path || sameResource else { return false }
                // A separate hard link can still be a live directory entry.
                if other.path != identity.path, record.id != source.id,
                   let lease = try? record.lease(), FileManager.default.fileExists(atPath: lease.url.path) {
                    return false
                }
                removed.insert(record.id)
                return true
            }
            // A first scan may have seen the file before the unlink but not yet
            // published its records. Reject that scan even with an empty cache.
            if records.count != oldCount || id == source.albumID || overlappingRoots.contains(id) {
                invalidateIndex(for: id)
            }
            guard records.count != oldCount else { continue }
            recordIndex[id] = records
            do { try persistIndex(records, for: id) }
            catch { try? FileManager.default.removeItem(at: indexURL(for: id)) }
        }
        #if os(visionOS)
        let aliases = removed.subtracting([source.id])
        if !aliases.isEmpty {
            Task { @MainActor in
                NotificationCenter.default.post(name: .galleryFilesystemDidRemoveItems, object: nil,
                    userInfo: ["sourceIdentifierSet": aliases])
            }
        }
        #endif
    }

    private func index(for id: UUID) -> [GalleryFilesystemMediaRecord] {
        if loadedRecordIndexes.contains(id) { return recordIndex[id] ?? [] }
        loadedRecordIndexes.insert(id)
        guard let data = try? Data(contentsOf: indexURL(for: id)),
              let records = try? JSONDecoder().decode([GalleryFilesystemMediaRecord].self, from: data) else { return [] }
        var rebound = records
        if let album = try? self.album(id) {
            let root = try? resolveRoot(album)
            for position in rebound.indices {
                rebound[position].albumBookmarkData = album.bookmarkData
                if let root { rebound[position].fileURL = root.appendingPathComponent(rebound[position].relativePath) }
            }
        }
        recordIndex[id] = rebound
        return rebound
    }

    private func persistIndex(_ records: [GalleryFilesystemMediaRecord], for id: UUID) throws {
        let portableRecords = records.map { record -> GalleryFilesystemMediaRecord in
            var copy = record
            copy.albumBookmarkData = nil
            return copy
        }
        let data = try JSONEncoder().encode(portableRecords)
        try data.write(to: indexURL(for: id), options: .atomic)
    }

    private func indexURL(for id: UUID) throws -> URL {
        let base: URL
        if let sandboxRoot { base = sandboxRoot.appendingPathComponent("FilesystemAlbumIndexes", isDirectory: true) }
        else { base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("FilesystemAlbumIndexes", isDirectory: true) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("\(id.uuidString).json")
    }

    nonisolated private static func enumerateRecords(root: URL, album: GalleryFilesystemAlbum, keys: Set<URLResourceKey>,
                                                     excludedRoot: URL?,
                                                     reusing cached: [String: GalleryFilesystemMediaRecord] = [:]) throws -> [GalleryFilesystemMediaRecord] {
        let id = album.id
        // Descendant symlinks are skipped. Resolve the common root once,
        // instead of walking the same ancestors for each file.
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in true }) else { return [] }
        var result: [GalleryFilesystemMediaRecord] = []
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let relative = String(url.path.dropFirst(root.path.count + (root.path.hasSuffix("/") ? 0 : 1)))
            if let excludedRoot, url.lastPathComponent == excludedRoot.lastPathComponent,
               url.standardizedFileURL.resolvingSymlinksInPath().path == excludedRoot.path {
                enumerator.skipDescendants()
                continue
            }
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
            let identity = GalleryFileIdentity(path: canonicalRoot.appendingPathComponent(relative).path, values: values)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let created = values?.creationDate ?? (attrs[.creationDate] as? Date) ?? .distantPast
            let modified = values?.contentModificationDate ?? (attrs[.modificationDate] as? Date) ?? created
            if let old = cached[relative], old.fileSize == size, old.modificationDate == modified,
               old.mediaKind == kind, old.fileIdentity == identity {
                var reused = old
                reused.fileURL = url
                reused.albumBookmarkData = album.bookmarkData
                result.append(reused)
                continue
            }
            var width: Int?, height: Int?, duration: TimeInterval?
            if kind == .photo, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                width = props[kCGImagePropertyPixelWidth] as? Int
                height = props[kCGImagePropertyPixelHeight] as? Int
            }
            result.append(GalleryFilesystemMediaRecord(id: "filesystem:\(id.uuidString):\(relative)", albumID: id,
                fileURL: url, filename: url.lastPathComponent, mediaKind: kind, creationDate: created, modificationDate: modified,
                fileSize: size, pixelWidth: width, pixelHeight: height, duration: duration, albumBookmarkData: album.bookmarkData, relativePath: relative, fileIdentity: identity))
        }
        return result
    }

    func importScene(_ url: URL) throws -> URL {
        guard Self.kind(for: url.pathExtension) == .sharpScene else { throw GalleryFilesystemError.unsupportedFile }
        return try write(url, filename: url.lastPathComponent, to: GalleryFilesystemAlbum.preCookedID)
    }

    func delete(_ record: GalleryFilesystemMediaRecord) async throws {
        #if os(visionOS)
        // Generate the journal preview even if this item was selected offscreen.
        _ = try? await GalleryFilesystemThumbnailCache.image(for: record)
        #endif
        _ = try moveToRecycleBin(record)
    }

    /// Retires a source after a destination copy has already committed. A failed
    /// verification preserves the source and reports the move as incomplete.
    func retireAfterTransfer(_ record: GalleryFilesystemMediaRecord,
                             expectedResourceID: (any NSCopying & NSSecureCoding & NSObjectProtocol)? = nil) throws {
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
        try FileManager.default.removeItem(at: target)
        removeCachedRecord(record)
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
        if move { try retireAfterTransfer(record, expectedResourceID: resourceID) }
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
        invalidateIndex(for: id)
        return target
    }

    func album(_ id: UUID) throws -> GalleryFilesystemAlbum {
        if id == GalleryFilesystemAlbum.preCookedID {
            return GalleryFilesystemAlbum(id: id, name: "Pre-Cooked Scenes", bookmarkData: nil, isBuiltInPreCooked: true,
                isAvailable: true, lastKnownPathHint: nil, dateAdded: .distantPast)
        }
        guard let value = try loadStore().first(where: { $0.id == id }) else { throw GalleryFilesystemError.missingAlbum }
        guard value.isAvailable else { throw GalleryFilesystemError.unavailableAlbum }
        return value
    }

    func resolveRoot(_ album: GalleryFilesystemAlbum) throws -> URL {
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

    func verifyUnchanged(_ record: GalleryFilesystemMediaRecord, at url: URL,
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
