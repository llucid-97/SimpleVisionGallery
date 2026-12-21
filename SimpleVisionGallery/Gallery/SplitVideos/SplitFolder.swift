#if os(visionOS) || os(macOS)
import Foundation

/// A folder video and the folder lease metadata captured by the gallery index.
/// The underlying lease keeps parent bookmarks active for child-folder links.
nonisolated struct SplitFolder: Sendable {
    let record: GalleryFilesystemMediaRecord
    private let service: GalleryFilesystemAlbumService

    init(record: GalleryFilesystemMediaRecord, service: GalleryFilesystemAlbumService = .shared) {
        self.record = record
        self.service = service
    }

    func withSource(_ body: @Sendable (URL) async throws -> Void) async throws {
        let lease = try record.lease()
        defer { withExtendedLifetime(lease) {} }
        try await service.verifyUnchanged(record, at: lease.url, expectedResourceID: record.fileIdentity?.resourceID)
        try await body(lease.url)
    }

    /// Publishes all chunks into the source folder. The source is recycled only
    /// after every destination is present and byte-identical to its verified cache file.
    func publish(_ chunks: [SplitChunk], source: URL, cache: URL) async throws {
        guard !chunks.isEmpty else { throw SplitFolderError.noChunks }
        let lease = try record.lease()
        defer { withExtendedLifetime(lease) {} }
        guard Self.sameFile(lease.url, source) else { throw SplitFolderError.sourceChanged }
        let root = lease.url.deletingLastPathComponent()
        let receiptURL = cache.appendingPathComponent("folder-publication.json")
        let prior = (try? Data(contentsOf: receiptURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        let before = try SplitOutputDirectorySnapshot.capture(root)
        var destinations: [URL] = []
        var published: [SplitPublishedOutputExpectation] = []
        var receipts = prior
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            let destination: URL
            if let recorded = prior[String(index)],
               URL(fileURLWithPath: recorded).deletingLastPathComponent() == root,
               FileManager.default.fileExists(atPath: recorded) {
                try chunk.verifyCopy(at: URL(fileURLWithPath: recorded))
                destination = URL(fileURLWithPath: recorded)
            } else {
                let proposed = Self.uniqueChunkURL(source: source, index: index)
                let temporary = root.appendingPathComponent(".split-\(UUID().uuidString).pending")
                do {
                    try FileManager.default.copyItem(at: chunk.url, to: temporary)
                    try chunk.verifyCopy(at: temporary)
                    try Self.preserveDates(from: source, to: temporary)
                    try FileManager.default.moveItem(at: temporary, to: proposed)
                    destination = proposed
                    receipts[String(index)] = proposed.path
                    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                    try JSONEncoder().encode(receipts).write(to: receiptURL, options: .atomic)
                } catch {
                    try? FileManager.default.removeItem(at: temporary)
                    throw error
                }
            }
            try chunk.verifyCopy(at: destination)
            destinations.append(destination)
            if before.regularFiles[destination.lastPathComponent] == nil {
                published.append(.init(leafName: destination.lastPathComponent, byteSize: chunk.bytes, evidence: .contentSHA256(chunk.digest)))
            }
        }
        guard Set(destinations).count == chunks.count else { throw SplitFolderError.sourceChanged }
        for (chunk, destination) in zip(chunks, destinations) where before.regularFiles[destination.lastPathComponent] != nil {
            try chunk.verifyCopy(at: destination)
        }
        let after = try SplitOutputDirectorySnapshot.capture(root, hashing: Set(published.map(\.leafName)))
        let integrity = SplitBatchIntegrityVerifier.evaluate(before: before, after: after, expectedPublishedOutputs: published)
        guard integrity.isVerified else { throw SplitFolderPublicationError.integrity(integrity) }
        guard Self.sameFile(lease.url, source) else { throw SplitFolderError.sourceChanged }

        try await service.verifyUnchanged(record, at: source, expectedResourceID: record.fileIdentity?.resourceID)
        try Task.checkCancellation()
        guard let manifest = SplitManifest.read(cache) else { throw SplitFolderError.sourceChanged }
        // Copying a large original into the bin can take time. Check the actual
        // recovery payload and the output identities again before unlinking it.
        _ = try await service.moveToRecycleBin(record) { [destinations] payload in
            guard try SplitChunk.hash(payload) == manifest.sourceDigest else { throw SplitFolderError.sourceChanged }
            let final = try SplitOutputDirectorySnapshot.capture(root)
            for url in destinations {
                let name = url.lastPathComponent
                guard let verified = after.regularFiles[name],
                      final.regularFiles[name]?.hasSameMetadata(as: verified) == true else {
                    throw SplitFolderError.destinationChanged
                }
            }
            try Task.checkCancellation()
        }
        // A failed refresh cannot undo a successful move.
        _ = try? await service.records(in: record.albumID)
    }

    static func videos(albumID: UUID, service: GalleryFilesystemAlbumService = .shared) async throws -> [SplitJob] {
        let records = try await service.records(in: albumID)
        var jobs: [SplitJob] = []
        for record in records where record.mediaKind == .video {
            try Task.checkCancellation()
            guard let duration = record.duration, duration.isFinite, duration > 0 else { continue }
            let fingerprint = [record.id, record.fileIdentity?.path ?? record.fileURL.path,
                String(record.fileSize), String(record.modificationDate.timeIntervalSince1970),
                record.fileIdentity?.resourceID?.base64EncodedString() ?? ""].joined(separator: "|")
            jobs.append(SplitJob(id: "folder:\(albumID.uuidString):\(record.id)", name: record.filename,
                duration: duration, bytes: record.fileSize, fingerprint: fingerprint, target: .folder(SplitFolder(record: record, service: service))))
        }
        return jobs
    }

    private static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.resolvingSymlinksInPath() == rhs.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func chunkURL(source: URL, index: Int) -> URL {
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = "mov"
        return source.deletingLastPathComponent().appendingPathComponent(
            String(format: "%@_part%03d.%@", stem, index + 1, ext))
    }

    private static func uniqueChunkURL(source: URL, index: Int) -> URL {
        let base = chunkURL(source: source, index: index)
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension
        var candidate = base
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = base.deletingLastPathComponent().appendingPathComponent("\(stem)-\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    private static func preserveDates(from source: URL, to destination: URL) throws {
        let values = try source.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        var attributes: [FileAttributeKey: Any] = [:]
        if let date = values.creationDate { attributes[.creationDate] = date }
        if let date = values.contentModificationDate { attributes[.modificationDate] = date }
        if !attributes.isEmpty { try FileManager.default.setAttributes(attributes, ofItemAtPath: destination.path) }
    }
}

nonisolated enum SplitFolderPublicationError: LocalizedError {
    case integrity(SplitBatchIntegrityEvaluation)
    var errorDescription: String? {
        switch self {
        case .integrity(let result):
            "Split output changed during publication (missing: \(result.missingExpectedLeafNames.count), unexpected: \(result.unexpectedAddedLeafNames.count), changed: \(result.changedPreexistingLeafNames.count))."
        }
    }
}

nonisolated enum SplitFolderError: LocalizedError {
    case noChunks, sourceChanged, destinationChanged
    var errorDescription: String? {
        switch self {
        case .noChunks: "No verified video chunks are available to publish."
        case .destinationChanged: "A video chunk changed. The original was kept."
        case .sourceChanged: "The source file changed. Scan the folder again."
        }
    }
}
#endif
