import Darwin
import Foundation

extension SplitOutputDirectorySnapshot {
    // Snapshot metadata for existing entries. Only the new files need content
    // hashes. Never follow a symlink out of the selected folder.
    nonisolated static func capture(_ directory: URL, hashing names: Set<String> = []) throws -> Self {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var entries: [String: SplitDirectoryEntryFingerprint] = [:]
        for file in files {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(file.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            let name = file.lastPathComponent
            entries[name] = try SplitDirectoryEntryFingerprint(
                fileSystemNumber: UInt64(bitPattern: Int64(info.st_dev)), fileNumber: info.st_ino,
                byteSize: info.st_size, modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                statusChangeSeconds: Int64(info.st_ctimespec.tv_sec),
                statusChangeNanoseconds: Int64(info.st_ctimespec.tv_nsec),
                contentSHA256: names.contains(name) ? SplitChunk.hash(file) : nil
            )
        }
        return Self(regularFiles: entries)
    }
}

nonisolated struct SplitDirectoryEntryFingerprint: Equatable, Sendable {
    let fileSystemNumber: UInt64
    let fileNumber: UInt64
    let byteSize: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let statusChangeSeconds: Int64
    let statusChangeNanoseconds: Int64
    let contentSHA256: String?

    func hasSameMetadata(as other: SplitDirectoryEntryFingerprint) -> Bool {
        fileSystemNumber == other.fileSystemNumber
            && fileNumber == other.fileNumber
            && byteSize == other.byteSize
            && modificationSeconds == other.modificationSeconds
            && modificationNanoseconds == other.modificationNanoseconds
            && statusChangeSeconds == other.statusChangeSeconds
            && statusChangeNanoseconds == other.statusChangeNanoseconds
    }
}

nonisolated struct SplitOutputDirectorySnapshot: Equatable, Sendable {
    let regularFiles: [String: SplitDirectoryEntryFingerprint]

    var regularFileCount: Int { regularFiles.count }
}

nonisolated struct SplitPublishedOutputExpectation: Equatable, Sendable {
    let leafName: String
    let byteSize: Int64
    let evidence: SplitPublishedOutputEvidence
}

nonisolated enum SplitPublishedOutputEvidence: Equatable, Sendable {
    case contentSHA256(String)
    case fileIdentity(fileSystemNumber: UInt64, fileNumber: UInt64)
}

nonisolated struct SplitBatchIntegrityEvaluation: Equatable, Sendable {
    let beforeRegularFileCount: Int
    let afterRegularFileCount: Int
    let expectedPublishedSegmentCount: Int
    let observedRegularFileDelta: Int
    let missingExpectedLeafNames: [String]
    let unexpectedAddedLeafNames: [String]
    let changedPreexistingLeafNames: [String]
    let conflictingExpectedLeafNames: [String]
    let duplicateExpectedLeafNames: [String]

    var isVerified: Bool {
        observedRegularFileDelta == expectedPublishedSegmentCount
            && afterRegularFileCount == beforeRegularFileCount + expectedPublishedSegmentCount
            && missingExpectedLeafNames.isEmpty
            && unexpectedAddedLeafNames.isEmpty
            && changedPreexistingLeafNames.isEmpty
            && conflictingExpectedLeafNames.isEmpty
            && duplicateExpectedLeafNames.isEmpty
    }
}

nonisolated enum SplitBatchIntegrityVerifier {
    static func evaluate(
        before: SplitOutputDirectorySnapshot,
        after: SplitOutputDirectorySnapshot,
        expectedPublishedOutputs: [SplitPublishedOutputExpectation]
    ) -> SplitBatchIntegrityEvaluation {
        let expectedNames = expectedPublishedOutputs.map(\.leafName)
        let expectedNameSet = Set(expectedNames)
        let beforeNameSet = Set(before.regularFiles.keys)
        let afterNameSet = Set(after.regularFiles.keys)
        let addedNameSet = afterNameSet.subtracting(beforeNameSet)

        let duplicateExpectedNames = duplicateValues(in: expectedNames)
        let conflictingExpectedNames = expectedNameSet.intersection(beforeNameSet).sorted()
        let unexpectedAddedNames = addedNameSet.subtracting(expectedNameSet).sorted()

        let changedPreexistingNames = before.regularFiles.compactMap { leafName, fingerprint in
            guard let afterFingerprint = after.regularFiles[leafName],
                afterFingerprint.hasSameMetadata(as: fingerprint)
            else { return leafName }
            return nil
        }.sorted()

        let expectedByName = Dictionary(
            expectedPublishedOutputs.map { ($0.leafName, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let missingExpectedNames = expectedNameSet.compactMap { leafName -> String? in
            guard !beforeNameSet.contains(leafName),
                let afterFingerprint = after.regularFiles[leafName],
                afterFingerprint.byteSize > 0,
                let expectation = expectedByName[leafName],
                afterFingerprint.byteSize == expectation.byteSize,
                matchesEvidence(expectation.evidence, fingerprint: afterFingerprint)
            else {
                return leafName
            }
            return nil
        }.sorted()

        return SplitBatchIntegrityEvaluation(
            beforeRegularFileCount: before.regularFileCount,
            afterRegularFileCount: after.regularFileCount,
            expectedPublishedSegmentCount: expectedPublishedOutputs.count,
            observedRegularFileDelta: after.regularFileCount - before.regularFileCount,
            missingExpectedLeafNames: missingExpectedNames,
            unexpectedAddedLeafNames: unexpectedAddedNames,
            changedPreexistingLeafNames: changedPreexistingNames,
            conflictingExpectedLeafNames: conflictingExpectedNames,
            duplicateExpectedLeafNames: duplicateExpectedNames
        )
    }

    private static func duplicateValues(in values: [String]) -> [String] {
        var seen: Set<String> = []
        var duplicates: Set<String> = []
        for value in values where !seen.insert(value).inserted {
            duplicates.insert(value)
        }
        return duplicates.sorted()
    }

    private static func matchesEvidence(
        _ evidence: SplitPublishedOutputEvidence,
        fingerprint: SplitDirectoryEntryFingerprint
    ) -> Bool {
        switch evidence {
        case .contentSHA256(let expected):
            return fingerprint.contentSHA256 == expected
        case .fileIdentity(let fileSystemNumber, let fileNumber):
            return fingerprint.fileSystemNumber == fileSystemNumber
                && fingerprint.fileNumber == fileNumber
        }
    }
}
