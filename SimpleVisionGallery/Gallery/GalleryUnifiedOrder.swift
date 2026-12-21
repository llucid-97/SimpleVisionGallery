import Foundation

/// PhotoKit indexes are nonnegative. A complemented folder offset shares the
/// same order array without materializing PHAssets or changing their indexes.
nonisolated enum GalleryUnifiedOrder {
    static func albumPrecedes(_ left: String, _ right: String) -> Bool {
        left.localizedStandardCompare(right) == .orderedAscending
    }

    /// Keep the shortest path from a linked root, then break ties by stable
    /// record ID. Changing album sort order never changes the chosen source.
    static func uniqueFiles(_ snapshots: [[GalleryFilesystemMediaRecord]]) -> [GalleryFilesystemMediaRecord] {
        var result: [GalleryFilesystemMediaRecord] = []
        var byResource: [Data: Int] = [:]
        var byPath: [String: Int] = [:]
        for records in snapshots {
            for file in records {
                let identity = file.fileIdentity ?? GalleryFileIdentity(file.fileURL)
                let index = identity.resourceID.flatMap { byResource[$0] } ?? byPath[identity.path] ?? result.count
                byPath[identity.path] = index
                if let resourceID = identity.resourceID { byResource[resourceID] = index }
                if index == result.count {
                    result.append(file)
                } else {
                    let previous = result[index]
                    let depth = file.relativePath.count { $0 == "/" }
                    let previousDepth = previous.relativePath.count { $0 == "/" }
                    if depth < previousDepth || (depth == previousDepth && file.id < previous.id) {
                        result[index] = file
                    }
                }
            }
        }
        return result
    }

    static func sorted<Key>(
        photos: [Int], folders: [Key], photoKey: (Int) -> Key,
        precedes: (Key, Key) -> Bool
    ) -> [Int] {
        var keys = photos.map(photoKey)
        keys.append(contentsOf: folders)
        let sources = photos + folders.indices.map { ~$0 }
        // Swift's stable sort preserves the native order for equal keys.
        return keys.indices.sorted { precedes(keys[$0], keys[$1]) }.map { sources[$0] }
    }

    static func removing(_ ids: Set<String>, from records: [GalleryFilesystemMediaRecord],
                         order: [Int]) -> ([GalleryFilesystemMediaRecord], [Int]) {
        var retained: [GalleryFilesystemMediaRecord] = []
        var remap: [Int: Int] = [:]
        for (offset, record) in records.enumerated() where !ids.contains(record.id) {
            remap[~offset] = ~retained.count
            retained.append(record)
        }
        return (retained, order.compactMap { $0 >= 0 ? $0 : remap[$0] })
    }
}
