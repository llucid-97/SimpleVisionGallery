import Foundation
#if canImport(Photos)
@preconcurrency import Photos
#endif

@MainActor
final class GalleryMoveHistory {
    static let shared = GalleryMoveHistory()
    static let limit = 3
    private static let defaultsKey = "gallery.recentMoveDestinations.v2"
    private static let legacyKey = "gallery.recentMoveDestinationIDs.v1"
    private static let albumPrefix = "album:"

    private let defaults: UserDefaults
    private var destinations: [String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.stringArray(forKey: Self.defaultsKey) {
            // Version 2 used a Photos-only prefix. Keep those entries and
            // normalize them into the shared album destination namespace.
            destinations = Array(saved.compactMap { value in
                if value.hasPrefix(Self.albumPrefix) { return value }
                if value.hasPrefix("photos:") { return Self.albumPrefix + String(value.dropFirst("photos:".count)) }
                return nil
            }.prefix(Self.limit))
        } else {
            destinations = Array((defaults.stringArray(forKey: Self.legacyKey) ?? [])
                .prefix(Self.limit).map { Self.albumPrefix + $0 })
        }
    }

    func recordSuccessfulMove(to albumID: String) {
        record(Self.albumPrefix + albumID, id: albumID)
    }

    private func record(_ destination: String, id: String) {
        guard !id.isEmpty else { return }
        destinations.removeAll { $0 == destination }
        destinations.insert(destination, at: 0)
        destinations = Array(destinations.prefix(Self.limit))
        defaults.set(destinations, forKey: Self.defaultsKey)
    }

    /// Resolve saved IDs against editable current albums to omit stale or reserved destinations.
    func recentAlbums(from albums: [GalleryAlbum], excluding albumID: String?) -> [GalleryAlbum] {
        var seen = Set<String>()
        let byID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return destinations.compactMap { destination in
            guard destination.hasPrefix(Self.albumPrefix) else { return nil }
            let id = String(destination.dropFirst(Self.albumPrefix.count))
            guard id != albumID, seen.insert(id).inserted,
                  let album = byID[id], !GalleryRecycleBin.isRecycleBin(album),
                  album.filesystemAlbum?.isAvailable == true || album.collection?.canPerform(.addContent) == true
            else { return nil }
            return album
        }
    }
}
