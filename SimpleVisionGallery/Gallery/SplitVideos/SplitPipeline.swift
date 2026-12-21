import CoreMedia
import CryptoKit
import Foundation

nonisolated struct SplitSettings: Codable, Equatable, Sendable {
    var seconds: Int = 30
    var maximum: Int = 60
    var workers: Int = 2

    private static let key = "gallery.splitVideos.v1"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              var value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        value.seconds = min(300, max(1, value.seconds))
        value.maximum = min(86400, max(1, value.maximum))
        value.workers = min(4, max(1, value.workers))
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    func matches(_ duration: Double) -> Bool {
        duration.isFinite && duration > Double(maximum)
    }
}

nonisolated struct SplitJob: Identifiable, Sendable {
    enum Target: Sendable {
        case folder(SplitFolder)
        case photos(SplitPhotos)
    }

    let id: String
    let name: String
    let duration: Double
    let bytes: Int64
    let fingerprint: String
    let target: Target
}

nonisolated enum SplitProgress: Sendable {
    case working(completed: Int, total: Int)
    case publishing, done, failed(String), cancelled
}

nonisolated struct SplitChunk: Sendable {
    let index: Int
    let url: URL
    let duration: Double
    let bytes: Int64
    let digest: String

    func verifyCopy(at file: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              bytes > 0, attributes[.size] as? Int64 == bytes,
              try Self.hash(file) == digest else { throw CocoaError(.fileReadCorruptFile) }
    }

    static func hash(_ file: URL) throws -> String {
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        var hash = SHA256()
        while let data = try stream.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated struct SplitManifest: Codable {
    struct Entry: Codable {
        let index: Int
        let filename: String
        let start: Double
        let length: Double
        let duration: Double
        let bytes: Int64
        let digest: String

        func chunk(in directory: URL) -> SplitChunk {
            SplitChunk(index: index, url: directory.appendingPathComponent(filename),
                       duration: duration, bytes: bytes, digest: digest)
        }
    }

    let fingerprint: String
    let sourceDigest: String
    let settings: SplitSettings
    var completed: [Entry] = []

    static func read(_ directory: URL) -> Self? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(_ directory: URL) throws {
        try JSONEncoder().encode(self).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
    }
}

// Only one sheet can publish at a time, including sheets in other Gallery windows.
private actor SplitSession {
    static let shared = SplitSession()
    private var running = false

    func begin() -> Bool {
        guard !running else { return false }
        running = true
        return true
    }

    func finish() { running = false }
}

nonisolated enum SplitPipeline {
    private static let cacheRoot = URL.cachesDirectory.appendingPathComponent("SplitVideosCache")

    private static func directory(_ job: SplitJob, _ settings: SplitSettings, _ root: URL) -> URL {
        let key = ["v1", job.id, job.fingerprint, String(settings.seconds),
                   String(settings.maximum), String(settings.workers)].joined(separator: "\u{0}")
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(name, isDirectory: true)
    }

    static func cachedCount(_ job: SplitJob, settings: SplitSettings, root: URL = cacheRoot) -> Int {
        let folder = directory(job, settings, root)
        guard let manifest = SplitManifest.read(folder), manifest.settings == settings,
              manifest.fingerprint == job.fingerprint else { return 0 }
        return manifest.completed.filter {
            $0.filename == filename($0.index) && FileManager.default.fileExists(atPath: $0.chunk(in: folder).url.path)
        }.count
    }

    typealias ExportHook = @Sendable (String, Int) async throws -> Void
    typealias Progress = @Sendable (String, SplitProgress) -> Void

    @concurrent static func run(
        _ jobs: [SplitJob], settings: SplitSettings, root: URL = cacheRoot,
        beforeExport: @escaping ExportHook = { _, _ in }, progress: @escaping Progress
    ) async {
        guard await SplitSession.shared.begin() else {
            for job in jobs { progress(job.id, .failed("Another window is splitting videos.")) }
            return
        }
        for job in jobs {
            do {
                try Task.checkCancellation()
                guard settings.matches(job.duration), settings.seconds > 0, settings.seconds <= settings.maximum,
                      (1...4).contains(settings.workers) else { throw CocoaError(.fileReadCorruptFile) }
                progress(job.id, .working(completed: 0, total: 0))
                let folder = directory(job, settings, root)
                let split: @Sendable (URL) async throws -> Void = { source in
                    let chunks = try await prepare(job, source: source, settings: settings, folder: folder,
                                                   beforeExport: beforeExport, progress: progress)
                    try Task.checkCancellation()
                    progress(job.id, .publishing)
                    switch job.target {
                    case .folder(let file): try await file.publish(chunks, source: source, cache: folder)
                    case .photos(let asset): try await asset.publish(chunks, source: source, cache: folder)
                    }
                }
                switch job.target {
                case .folder(let file): try await file.withSource(split)
                case .photos(let asset): try await asset.withSource(split)
                }
                try? FileManager.default.removeItem(at: folder)
                progress(job.id, .done)
            } catch {
                progress(job.id, Task.isCancelled || error is CancellationError ? .cancelled : .failed(error.localizedDescription))
            }
        }
        await SplitSession.shared.finish()
    }

    private static func filename(_ index: Int) -> String { "chunk-\(index).mov" }

    private static func prepare(
        _ job: SplitJob, source: URL, settings: SplitSettings, folder: URL,
        beforeExport: @escaping ExportHook, progress: @escaping Progress
    ) async throws -> [SplitChunk] {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let ranges = try await SplitEngine.plan(source: source, seconds: settings.seconds)
        guard ranges.count > 1 else { throw CocoaError(.fileReadCorruptFile) }
        let digest = try SplitChunk.hash(source)
        var manifest = SplitManifest(fingerprint: job.fingerprint, sourceDigest: digest, settings: settings)
        if let previous = SplitManifest.read(folder), previous.settings == settings,
           previous.fingerprint == job.fingerprint, previous.sourceDigest == digest {
            for entry in previous.completed {
                try Task.checkCancellation()
                guard ranges.indices.contains(entry.index), entry.filename == filename(entry.index),
                      !manifest.completed.contains(where: { $0.index == entry.index }) else { continue }
                let range = ranges[entry.index]
                let chunk = entry.chunk(in: folder)
                guard entry.start == range.start.seconds, entry.length == range.duration.seconds,
                      (try? chunk.verifyCopy(at: chunk.url)) != nil,
                      let actual = try? await SplitEngine.validate(chunk.url, range: range, source: source),
                      actual == entry.duration else { continue }
                manifest.completed.append(entry)
            }
        }
        try Task.checkCancellation()
        try manifest.save(folder)
        let finished = Set(manifest.completed.map(\.index))
        var pending = ranges.indices.filter { !finished.contains($0) }.makeIterator()
        progress(job.id, .working(completed: finished.count, total: ranges.count))

        // Workers own separate files. Only the parent updates the atomic checkpoint.
        // Drain successes even if a sibling fails or cancellation arrives during validation.
        try await withThrowingTaskGroup(of: SplitManifest.Entry.self) { group in
            func schedule(_ index: Int) {
                group.addTask {
                    try Task.checkCancellation()
                    try await beforeExport(job.id, index)
                    let range = ranges[index]
                    let name = filename(index)
                    let url = folder.appendingPathComponent(name)
                    if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
                    try await SplitEngine.export(source: source, range: range, to: url)
                    let duration = try await SplitEngine.validate(url, range: range, source: source)
                    let attributes = try files.attributesOfItem(atPath: url.path)
                    guard let size = attributes[.size] as? Int64, size > 0 else { throw CocoaError(.fileReadCorruptFile) }
                    return try SplitManifest.Entry(index: index, filename: name, start: range.start.seconds,
                                                   length: range.duration.seconds, duration: duration,
                                                   bytes: size, digest: SplitChunk.hash(url))
                }
            }
            for _ in 0..<settings.workers {
                if let index = pending.next() { schedule(index) }
            }
            var failure: Error?
            while let result = await group.nextResult() {
                switch result {
                case .success(let entry):
                    manifest.completed.append(entry)
                    try manifest.save(folder)
                    progress(job.id, .working(completed: manifest.completed.count, total: ranges.count))
                    if failure == nil, !Task.isCancelled, let index = pending.next() { schedule(index) }
                case .failure(let error):
                    if failure == nil { failure = error }
                    group.cancelAll()
                }
            }
            if let failure { throw failure }
        }
        try Task.checkCancellation()
        let chunks = manifest.completed.sorted { $0.index < $1.index }.map { $0.chunk(in: folder) }
        guard chunks.map(\.index) == Array(ranges.indices), try SplitChunk.hash(source) == digest else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try await SplitEngine.verifyBatch(ranges: ranges, durations: chunks.map(\.duration), source: source)
        return chunks
    }
}
