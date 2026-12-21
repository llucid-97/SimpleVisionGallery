#if os(visionOS) || os(macOS)
import Foundation

/// Foundation-only cache storage so identity, hit, invalidation, and eviction
/// can be exercised by the host regression suite without an image framework.
nonisolated enum GalleryFilesystemThumbnailDiskStore {
    private static let diskLimit = 96 * 1024 * 1024
    private static let fileLimit = 512

    static func key(for record: GalleryFilesystemMediaRecord) -> String {
        let identity = "\(record.albumID.uuidString)|\(record.relativePath)|\(record.fileURL.standardizedFileURL.path)|\(record.mediaKind.rawValue)|\(record.fileSize)|\(record.modificationDate.timeIntervalSince1970)|\(record.fileIdentity?.resourceID?.base64EncodedString() ?? "")|\(record.albumBookmarkData?.base64EncodedString() ?? "")"
        return "\(record.albumID.uuidString)-\(stableHash(identity))"
    }

    static func load(key: String, root: URL? = nil) -> Data? {
        guard let url = cacheURL(key: key, root: root), let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    static func store(_ data: Data, key: String, root: URL? = nil) {
        guard let url = cacheURL(key: key, root: root) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func enforceLimits() {
        guard let directory = directory(nil) else { return }
        evictIfNeeded(in: directory)
    }

    static func invalidate(albumID: UUID, root: URL? = nil) {
        guard let directory = directory(root),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.lastPathComponent.hasPrefix(albumID.uuidString + "-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func cacheURL(key: String, root: URL?) -> URL? {
        directory(root)?.appendingPathComponent(key + ".jpg")
    }

    private static func directory(_ root: URL?) -> URL? {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let base else { return nil }
        let directory = base.appendingPathComponent("FolderThumbnails", isDirectory: true)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); return directory }
        catch { return nil }
    }

    private static func stableHash(_ key: String) -> String {
        // FNV-1a produces a stable name without exposing relative paths.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return String(hash, radix: 16)
    }

    private static func evictIfNeeded(in directory: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else { return }
        var entries: [(URL, Int, Date)] = files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        entries.sort { $0.2 < $1.2 }
        while total > diskLimit || entries.count > fileLimit {
            guard !entries.isEmpty else { break }
            let oldest = entries.removeFirst()
            try? FileManager.default.removeItem(at: oldest.0)
            total -= oldest.1
        }
    }
}
#endif
