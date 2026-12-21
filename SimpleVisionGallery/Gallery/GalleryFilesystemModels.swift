#if os(visionOS) || os(macOS)
import Foundation

nonisolated enum GalleryFilesystemMediaKind: String, Codable, Equatable, Sendable {
    case photo
    case video
    case sharpScene
}

nonisolated struct GalleryFilesystemAlbum: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var bookmarkData: Data?
    /// One immediate child of the bookmarked folder, or nil for direct links.
    var relativeSubpath: String?

    func matches(_ record: GalleryFilesystemMediaRecord) -> Bool {
        id == record.albumID && bookmarkData == record.albumBookmarkData && relativeSubpath == record.albumRelativeSubpath
    }
    var isBuiltInPreCooked: Bool
    var isAvailable: Bool
    var lastKnownPathHint: String?
    var dateAdded: Date

    static let preCookedID = UUID(uuidString: "6E2D4F76-5D28-4F9C-8D66-A7487CC7EE13")!
}

/// Captured while the picker or scan owns the security scope. Indexed reads
/// must not reopen each file just to assemble the Photos grid.
nonisolated struct GalleryFileIdentity: Codable, Equatable, Sendable {
    let path: String
    let resourceID: Data?

    init(path: String, values: URLResourceValues?) {
        self.path = path
        if let identifier = values?.fileResourceIdentifier {
            // Foundation normally supplies NSData. Other file providers can
            // return a different secure-coding object.
            resourceID = (identifier as? Data) ??
                (try? NSKeyedArchiver.archivedData(withRootObject: identifier, requiringSecureCoding: true))
        } else {
            resourceID = nil
        }
    }

    init(_ url: URL) {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        self.init(path: canonical.path, values: try? canonical.resourceValues(forKeys: [.fileResourceIdentifierKey]))
    }
}

nonisolated struct GalleryFilesystemMediaRecord: Identifiable, Codable, Equatable, Sendable {
    /// Stable within the album and namespaced so it cannot collide with Photos IDs.
    var id: String
    var albumID: UUID
    var fileURL: URL
    var filename: String
    var mediaKind: GalleryFilesystemMediaKind
    var creationDate: Date
    var modificationDate: Date
    var fileSize: Int64
    var pixelWidth: Int?
    var pixelHeight: Int?
    var duration: TimeInterval?
    var albumBookmarkData: Data?
    var albumRelativeSubpath: String?
    var relativePath: String
    var fileIdentity: GalleryFileIdentity?

    func lease() throws -> GalleryFilesystemLease {
        try GalleryFilesystemLease(record: self)
    }
}

nonisolated struct GalleryFolderChoice: Sendable {
    let name: String
    let alreadyLinked: Bool
}

nonisolated struct GalleryFolderImport: Identifiable, Sendable {
    let id = UUID()
    let bookmarkData: Data
    let root: GalleryFolderChoice
    let children: [GalleryFolderChoice]
}

/// Only the picked parent owns a security scope. Keep it alive for the whole
/// operation, including asynchronous scans and playback.
nonisolated final class GalleryFolderAccess: Sendable {
    let parent: URL
    let root: URL
    let stale: Bool
    private let started: Bool

    init(builtIn: URL) {
        parent = builtIn
        root = builtIn
        stale = false
        started = false
    }

    init(bookmark: Data, relativeSubpath: String?) throws {
        var stale = false
        let parent = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        let started = parent.startAccessingSecurityScopedResource()
        do {
            #if !os(macOS)
            guard started else { throw GalleryFilesystemError.accessDenied }
            #endif
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &directory), directory.boolValue else {
                throw GalleryFilesystemError.unavailableAlbum
            }
            self.parent = parent
            self.root = try relativeSubpath.map { try Self.child($0, of: parent) } ?? parent
            self.stale = stale
            self.started = started
        } catch {
            if started { parent.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    static let packageExtensions: Set<String> = ["app", "bundle", "framework", "photoslibrary", "playground", "xcassets"]
    static let folderKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey, .isPackageKey, .isAliasFileKey]

    static func isVisibleFolder(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: folderKeys)
        return values.isDirectory == true && values.isSymbolicLink == false && values.isAliasFile != true &&
            values.isHidden != true && !url.lastPathComponent.hasPrefix(".") &&
            values.isPackage != true && !packageExtensions.contains(url.pathExtension.lowercased())
    }

    static func child(_ name: String, of parent: URL) throws -> URL {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0") else {
            throw GalleryFilesystemError.accessDenied
        }
        let child = parent.appendingPathComponent(name, isDirectory: true)
        guard try isVisibleFolder(child),
              child.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path ==
              parent.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw GalleryFilesystemError.unavailableAlbum
        }
        return child
    }

    deinit { if started { parent.stopAccessingSecurityScopedResource() } }
}

nonisolated final class GalleryFilesystemLease: Sendable {
    let url: URL
    private let access: GalleryFolderAccess?

    fileprivate init(record: GalleryFilesystemMediaRecord) throws {
        if let bookmark = record.albumBookmarkData {
            let access = try GalleryFolderAccess(bookmark: bookmark, relativeSubpath: record.albumRelativeSubpath)
            let file = access.root.appendingPathComponent(record.relativePath)
            guard file.resolvingSymlinksInPath().path.hasPrefix(access.root.resolvingSymlinksInPath().path + "/") else {
                throw GalleryFilesystemError.accessDenied
            }
            self.access = access
            url = file
        } else {
            access = nil
            url = record.fileURL
        }
    }
}

nonisolated enum GalleryFilesystemError: LocalizedError {
    case alreadyLinked, sourceChanged, missingAlbum, unavailableAlbum, accessDenied, unsupportedFile, sceneDestination, corruptStore

    var errorDescription: String? {
        switch self {
        case .alreadyLinked: "This folder is already linked. Choose another folder."
        case .sourceChanged: "The copy was saved. The original changed or could not be deleted from Photos."
        case .missingAlbum: "This folder album is no longer available."
        case .unavailableAlbum: "The folder is unavailable. Relink it to continue."
        case .accessDenied: "Simple Vision Gallery could not access this folder."
        case .unsupportedFile: "This file type is not supported."
        case .sceneDestination: "SHARP scenes can only be stored in a Filesystem Album."
        case .corruptStore: "Filesystem Album settings could not be read. They were kept unchanged."
        }
    }
}

nonisolated enum GalleryFilesystemTransferPolicy {
    enum Store: Equatable { case photos, filesystem }

    static func allows(_ kind: GalleryFilesystemMediaKind, from source: Store, to destination: Store) -> Bool {
        switch kind {
        case .photo, .video: true
        case .sharpScene:
            if case .filesystem = source, case .filesystem = destination { true } else { false }
        }
    }
}
#endif
