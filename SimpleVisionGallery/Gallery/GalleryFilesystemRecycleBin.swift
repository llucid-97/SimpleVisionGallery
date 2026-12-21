#if os(visionOS) || os(macOS)
import Foundation
import Darwin
import ImageIO

/// App-visible deleted folder payloads live under Documents/RecycleBin.
extension GalleryFilesystemAlbumService {
    private struct RecycleJournal: Codable {
        var id: UUID
        var albumID: UUID
        var originalRelativePath: String
        var filename: String
        var deletedAt: Date
        var mediaKind: GalleryFilesystemMediaKind
        var fileSize: Int64
        var modificationDate: Date
        var creationDate: Date
    }

    var recycleRoot: URL {
        get throws {
            let base: URL
            if let sandboxRoot { base = sandboxRoot }
            else { base = try FileManager.default.url(for: .documentDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true) }
            let url = base.appendingPathComponent("RecycleBin", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
    }

    /// Stages and journals the payload before removing its original file.
    func moveToRecycleBin(_ record: GalleryFilesystemMediaRecord) throws -> GalleryFilesystemMediaRecord {
        let album = try self.album(record.albumID)
        guard album.bookmarkData == record.albumBookmarkData else { throw GalleryFilesystemError.unavailableAlbum }
        let lease = try record.lease()
        defer { withExtendedLifetime(lease) {} }
        let identity = try lease.url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        try verifyUnchanged(record, at: lease.url, expectedResourceID: identity)

        let id = UUID()
        let directory = try recycleRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        let payload = directory.appendingPathComponent(record.filename)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try FileManager.default.copyItem(at: lease.url, to: payload)
            let values = try payload.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            let journal = RecycleJournal(id: id, albumID: record.albumID,
                originalRelativePath: record.relativePath, filename: record.filename,
                deletedAt: Date(), mediaKind: record.mediaKind,
                fileSize: Int64(values.fileSize ?? Int(record.fileSize)),
                modificationDate: values.contentModificationDate ?? record.modificationDate,
                creationDate: values.creationDate ?? record.creationDate)
            try JSONEncoder().encode(journal).write(to: directory.appendingPathComponent("journal.json"), options: .atomic)
            let previewDirectory = directory.appendingPathComponent("preview", isDirectory: true)
            try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: false)
            let previewURL = previewDirectory.appendingPathComponent("thumbnail.jpg")
            if let cached = GalleryFilesystemThumbnailDiskStore.load(
                key: GalleryFilesystemThumbnailDiskStore.key(for: record), root: sandboxRoot) {
                try cached.write(to: previewURL, options: .atomic)
            } else if record.mediaKind == .photo,
                      let source = CGImageSourceCreateWithURL(payload as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 512
                      ] as CFDictionary),
                      let target = CGImageDestinationCreateWithURL(previewURL as CFURL, "public.jpeg" as CFString, 1, nil) {
                CGImageDestinationAddImage(target, image, nil)
                _ = CGImageDestinationFinalize(target)
            }
            try verifyUnchanged(record, at: lease.url, expectedResourceID: identity)
            try FileManager.default.removeItem(at: lease.url)
            removeCachedRecord(record)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        let values = try payload.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
        return GalleryFilesystemMediaRecord(id: Self.recycleID(id), albumID: record.albumID,
            fileURL: payload, filename: record.filename, mediaKind: record.mediaKind,
            creationDate: values.creationDate ?? record.creationDate,
            modificationDate: values.contentModificationDate ?? record.modificationDate,
            fileSize: Int64(values.fileSize ?? Int(record.fileSize)), pixelWidth: record.pixelWidth,
            pixelHeight: record.pixelHeight, duration: record.duration,
            albumBookmarkData: nil, relativePath: payload.lastPathComponent)
    }

    func binRecords() throws -> [GalleryFilesystemMediaRecord] {
        let root = try recycleRoot
        let directories = try FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        var records: [GalleryFilesystemMediaRecord] = []
        for directory in directories {
            guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let data = try? Data(contentsOf: directory.appendingPathComponent("journal.json")),
                  let journal = try? JSONDecoder().decode(RecycleJournal.self, from: data),
                  UUID(uuidString: directory.lastPathComponent) == journal.id,
                  Self.isSafeRelativePath(journal.originalRelativePath),
                  URL(fileURLWithPath: journal.originalRelativePath).lastPathComponent == journal.filename else { continue }
            let payload = directory.appendingPathComponent(journal.filename)
            guard !journal.filename.isEmpty, URL(fileURLWithPath: journal.filename).lastPathComponent == journal.filename,
                  let values = try? payload.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true, values.fileSize != nil else { continue }
            records.append(GalleryFilesystemMediaRecord(id: Self.recycleID(journal.id), albumID: journal.albumID,
                fileURL: payload, filename: journal.filename, mediaKind: journal.mediaKind,
                creationDate: journal.deletedAt, modificationDate: journal.deletedAt,
                fileSize: Int64(values.fileSize ?? Int(journal.fileSize)), pixelWidth: nil,
                pixelHeight: nil, duration: nil, albumBookmarkData: nil, relativePath: payload.lastPathComponent))
        }
        return records.sorted { $0.modificationDate > $1.modificationDate }
    }

    func restore(_ record: GalleryFilesystemMediaRecord) throws {
        guard let id = Self.recycleUUID(record.id) else { throw GalleryFilesystemError.unsupportedFile }
        let directory = try recycleRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        let journal = try JSONDecoder().decode(RecycleJournal.self,
            from: Data(contentsOf: directory.appendingPathComponent("journal.json")))
        guard journal.id == id, journal.albumID == record.albumID, journal.filename == record.filename,
              Self.isSafeRelativePath(journal.originalRelativePath) else {
            throw GalleryFilesystemError.corruptStore
        }
        guard URL(fileURLWithPath: journal.originalRelativePath).lastPathComponent == journal.filename,
              let payloadValues = try? directory.appendingPathComponent(journal.filename)
                .resourceValues(forKeys: [.isSymbolicLinkKey]), payloadValues.isSymbolicLink != true else {
            throw GalleryFilesystemError.corruptStore
        }
        let album = try self.album(journal.albumID)
        let root = try resolveRoot(album)
        let access = root.startAccessingSecurityScopedResource()
        let scoped = album.bookmarkData != nil
        #if os(macOS)
        let valid = access || !scoped || FileManager.default.fileExists(atPath: root.path)
        #else
        let valid = access || !scoped
        #endif
        guard valid else { throw GalleryFilesystemError.accessDenied }
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        let relative = journal.originalRelativePath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        let parent = root.appendingPathComponent(relative).deletingLastPathComponent().standardizedFileURL
        let resolvedParent = parent.resolvingSymlinksInPath().path
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolvedParent == resolvedRoot || resolvedParent.hasPrefix(resolvedRoot + "/") else {
            throw GalleryFilesystemError.accessDenied
        }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let original = parent.appendingPathComponent(journal.filename)
        var target = original
        if FileManager.default.fileExists(atPath: target.path) {
            let ext = original.pathExtension
            let stem = original.deletingPathExtension().lastPathComponent
            var suffix = 2
            repeat {
                let name = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
                target = parent.appendingPathComponent(name)
                suffix += 1
            } while FileManager.default.fileExists(atPath: target.path)
        }
        try FileManager.default.copyItem(at: directory.appendingPathComponent(journal.filename), to: target)
        try removeKnownBinFiles(in: directory, journal: journal)
        invalidateIndex(for: journal.albumID)
    }

    func deletePermanently(_ record: GalleryFilesystemMediaRecord) throws {
        guard let id = Self.recycleUUID(record.id) else { throw GalleryFilesystemError.unsupportedFile }
        let root = try recycleRoot
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        guard directory.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL else {
            throw GalleryFilesystemError.accessDenied
        }
        let journal = try JSONDecoder().decode(RecycleJournal.self,
            from: Data(contentsOf: directory.appendingPathComponent("journal.json")))
        guard journal.id == id, journal.albumID == record.albumID, journal.filename == record.filename else {
            throw GalleryFilesystemError.corruptStore
        }
        try removeKnownBinFiles(in: directory, journal: journal)
    }

    func emptyFolderRecycleBin() throws {
        for record in try binRecords() { try deletePermanently(record) }
    }

    private static func recycleID(_ id: UUID) -> String { "filesystem.recycle.\(id.uuidString)" }
    private static func recycleUUID(_ id: String) -> UUID? {
        let prefix = "filesystem.recycle."
        return id.hasPrefix(prefix) ? UUID(uuidString: String(id.dropFirst(prefix.count))) : nil
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") &&
            !path.split(separator: "/").contains("..") && !path.split(separator: "/").contains(".")
    }

    private func removeKnownBinFiles(in directory: URL, journal: RecycleJournal) throws {
        let root = try recycleRoot.standardizedFileURL
        guard directory.deletingLastPathComponent().standardizedFileURL == root,
              UUID(uuidString: directory.lastPathComponent) == journal.id,
              Self.isSafeRelativePath(journal.originalRelativePath),
              URL(fileURLWithPath: journal.originalRelativePath).lastPathComponent == journal.filename else {
            throw GalleryFilesystemError.accessDenied
        }
        let payload = directory.appendingPathComponent(journal.filename)
        let values = try payload.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
              values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize.map(Int64.init) == journal.fileSize,
              values.contentModificationDate == journal.modificationDate else {
            throw GalleryFilesystemError.corruptStore
        }
        try FileManager.default.removeItem(at: payload)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("journal.json"))
        let preview = directory.appendingPathComponent("preview", isDirectory: true)
        if (try? preview.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false {
            let thumbnail = preview.appendingPathComponent("thumbnail.jpg")
            if (try? thumbnail.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? FileManager.default.removeItem(at: thumbnail)
            }
            _ = rmdir(preview.path)
        }
        _ = rmdir(directory.path)
    }
}
#endif
