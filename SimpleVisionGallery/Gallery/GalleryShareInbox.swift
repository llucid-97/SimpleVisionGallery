import Foundation

/// Durable handoff from the share extension to the app for filesystem imports.
/// Each batch is published by one directory rename, so the app never sees a partial batch.
nonisolated enum GalleryShareInbox {
    struct Input: Sendable {
        let url: URL
        let filename: String
        let typeIdentifier: String
    }

    struct Item: Codable, Sendable {
        let filename: String
        let typeIdentifier: String
        let storedFilename: String
        var imported = false
    }

    struct Batch: Codable, Sendable, Identifiable {
        let id: String
        var items: [Item]
    }

    static func container() throws -> URL {
        #if os(iOS) || os(visionOS) || os(macOS)
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.llucid.simplevisiongallery") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url.appendingPathComponent("ShareInbox", isDirectory: true)
        #else
        throw CocoaError(.fileNoSuchFile)
        #endif
    }

    static func save(_ staged: [Input], in suppliedRoot: URL? = nil) throws {
        guard !staged.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let root = try suppliedRoot ?? container()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let staging = root.appendingPathComponent(".staging-" + id, isDirectory: true)
        let published = root.appendingPathComponent("batch-" + id, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            let items = try staged.enumerated().map { index, value -> Item in
                let ext = URL(fileURLWithPath: value.filename).pathExtension
                let stored = "item-\(index)" + (ext.isEmpty ? ".bin" : ".\(ext)")
                try FileManager.default.copyItem(at: value.url, to: staging.appendingPathComponent(stored))
                return Item(filename: value.filename, typeIdentifier: value.typeIdentifier, storedFilename: stored)
            }
            let data = try JSONEncoder().encode(Batch(id: id, items: items))
            try data.write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
            try FileManager.default.moveItem(at: staging, to: published)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    static func pendingBatches(in suppliedRoot: URL? = nil) throws -> [Batch] {
        let root = try suppliedRoot ?? container()
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("batch-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { folder in
                let data = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
                let batch = try JSONDecoder().decode(Batch.self, from: data)
                guard batch.id == String(folder.lastPathComponent.dropFirst("batch-".count)), !batch.items.isEmpty else { return nil }
                return batch
            }
    }

    static func file(for item: Item, in batch: Batch, root suppliedRoot: URL? = nil) throws -> URL {
        guard !item.storedFilename.contains("/"), item.storedFilename != ".", item.storedFilename != ".." else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return try (suppliedRoot ?? container()).appendingPathComponent("batch-" + batch.id, isDirectory: true)
            .appendingPathComponent(item.storedFilename)
    }

    static func remove(_ batch: Batch, in suppliedRoot: URL? = nil) throws {
        try FileManager.default.removeItem(at: (suppliedRoot ?? container()).appendingPathComponent("batch-" + batch.id, isDirectory: true))
    }

    static func markImported(_ item: Item, in batch: Batch, root suppliedRoot: URL? = nil) throws {
        let folder = try (suppliedRoot ?? container()).appendingPathComponent("batch-" + batch.id, isDirectory: true)
        let manifest = folder.appendingPathComponent("manifest.json")
        var current = try JSONDecoder().decode(Batch.self, from: Data(contentsOf: manifest))
        guard let index = current.items.firstIndex(where: { $0.storedFilename == item.storedFilename }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        current.items[index].imported = true
        try JSONEncoder().encode(current).write(to: manifest, options: .atomic)
    }
}
