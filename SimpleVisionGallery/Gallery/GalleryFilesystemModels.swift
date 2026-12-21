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
    var relativePath: String
    var fileIdentity: GalleryFileIdentity?

    func lease() throws -> GalleryFilesystemLease {
        try GalleryFilesystemLease(record: self)
    }
}

/// Holds the folder's security scope for as long as a viewer/player needs it.
nonisolated final class GalleryFilesystemLease: Sendable {
    let url: URL
    private let scopedURL: URL?

    fileprivate init(record: GalleryFilesystemMediaRecord) throws {
        if let bookmark = record.albumBookmarkData {
            var stale = false
            let root = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            let started = root.startAccessingSecurityScopedResource()
            #if os(macOS)
            let allowed = started || FileManager.default.fileExists(atPath: root.path)
            #else
            let allowed = started
            #endif
            guard allowed else {
                throw GalleryFilesystemError.accessDenied
            }
            let file = root.appendingPathComponent(record.relativePath)
            guard file.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else {
                if started { root.stopAccessingSecurityScopedResource() }
                throw GalleryFilesystemError.accessDenied
            }
            scopedURL = started ? root : nil
            url = file
        } else {
            scopedURL = nil
            url = record.fileURL
        }
    }

    deinit { scopedURL?.stopAccessingSecurityScopedResource() }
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
