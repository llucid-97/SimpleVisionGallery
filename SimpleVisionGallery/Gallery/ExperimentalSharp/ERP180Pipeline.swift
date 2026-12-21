import CoreGraphics
import Foundation
import simd
import Synchronization

/// Metadata supplied by the caller; the pipeline never invents model provenance.
struct ERP180ModelMetadata: Sendable {
    var modelHash: String?
    var sharpRevision: String?
    var coreMLVersion: String?
    var precision: String?
    var focalInputRoute: String

    init(modelHash: String? = nil, sharpRevision: String? = nil,
         coreMLVersion: String? = nil, precision: String? = nil,
         focalInputRoute: String) {
        self.modelHash = modelHash
        self.sharpRevision = sharpRevision
        self.coreMLVersion = coreMLVersion
        self.precision = precision
        self.focalInputRoute = focalInputRoute
    }
}

struct ERP180PipelineResult: Sendable {
    let plyURL: URL
    let cameraURL: URL
    let manifestURL: URL
    let diagnostics: ERP180MergeDiagnostics
}

enum ERP180PipelineError: Error, LocalizedError {
    case outputAlreadyExists(URL)
    case insufficientSpoolSpace

    var errorDescription: String? {
        switch self {
        case let .outputAlreadyExists(url): return "ERP180 output already exists: \(url.path)"
        case .insufficientSpoolSpace:
            return "Free at least 2.5 GiB of storage, then try creating the 180° scene again."
        }
    }
}

nonisolated enum ERP180Pipeline {
    struct PreparedCrop: Sendable {
        let image: CGImage
        let validPixels: Int
    }

    typealias WriteCrop = ([ERP180LocalGaussian]) throws -> Int

    private enum CropEvent<Cloud: Sendable>: Sendable {
        case prepared(index: Int, crop: PreparedCrop, started: Double, seconds: Double)
        case predicted(index: Int, cloud: Cloud, started: Double, seconds: Double)
        case spooled(index: Int, count: Int, elapsedMs: Double)
    }

    static func prepareCrop(_ prepared: ERP180PreparedImage, view: ERP180RigView) throws -> PreparedCrop {
        try autoreleasepool {
            let crop = try ERP180CropResampler.resample(prepared: prepared, view: view, includeValidityMask: true)
            let validPixels = crop.validityMask?.reduce(into: 0) { count, valid in
                if valid != 0 { count += 1 }
            } ?? 0
            return PreparedCrop(image: crop.image, validPixels: validPixels)
        }
    }

    /// Overlap single-crop CPU prep and spooling with serial inference. The
    /// spool stage encodes canonical local metric Gaussians and calls its writer once.
    /// The spool callback reports elapsed time from prep start through the write.
    static func generate<Cloud: Sendable>(
        erp: consuming CGImage,
        inputURL: URL,
        plyURL: URL,
        model: ERP180ModelMetadata,
        preset: ERP180RigPreset = .standard,
        mode: ERP180OwnershipMode = .feathered,
        maxSplats: Int? = nil,
        pipelined: Bool = true,
        cropWillStart: (_ cropIndex: Int) -> Void = { _ in },
        cropDidSpool: (_ cropIndex: Int, _ cropCount: Int, _ cropMs: Double) -> Void = { _, _, _ in },
        inferenceDidFinish: () async -> Void = {},
        prepare: @escaping @Sendable (ERP180PreparedImage, ERP180RigView) async throws -> PreparedCrop = {
            try prepareCrop($0, view: $1)
        },
        spoolCrop: @escaping @Sendable (Int, Cloud, WriteCrop) async throws -> Int,
        inference: @escaping @Sendable (Int, CGImage, Float) async throws -> Cloud
    ) async throws -> ERP180PipelineResult {
        var inferenceFinished = false
        defer {
            if !inferenceFinished { await inferenceDidFinish() }
        }
        try Task.checkCancellation()
        let fileManager = FileManager.default
        let outputDirectory = plyURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let cameraURL = plyURL.deletingPathExtension().appendingPathExtension("camera.json")
        let manifestURL = plyURL.deletingPathExtension().appendingPathExtension("manifest.json")
        for url in [plyURL, cameraURL, manifestURL] where fileManager.fileExists(atPath: url.path) {
            throw ERP180PipelineError.outputAlreadyExists(url)
        }
        if preset == .highPPD {
            let freeBytes = try outputDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                .volumeAvailableCapacity
            let minimumSpoolBytes = 5 * 1024 * 1024 * 1024 / 2
            guard let freeBytes, freeBytes >= minimumSpoolBytes else {
                throw ERP180PipelineError.insufficientSpoolSpace
            }
        }

        let token = UUID().uuidString
        let stagingDirectory = outputDirectory
            .appendingPathComponent(".erp180-stage-\(token)", isDirectory: true)
        try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stagingDirectory) }
        try Data().write(to: stagingDirectory.appendingPathComponent(".delete"))
        let stagedPLY = stagingDirectory.appendingPathComponent(plyURL.lastPathComponent)
        let stagedCamera = stagedPLY.deletingPathExtension().appendingPathExtension("camera.json")
        let stagedManifest = stagedPLY.deletingPathExtension().appendingPathExtension("manifest.json")

        let wholeStart = ProcessInfo.processInfo.systemUptime
        let prepareStart = wholeStart
        let width = erp.width
        let height = erp.height
        // Transfer ownership so only the flat RGB buffer remains during inference.
        let prepared = try ERP180PreparedImage.prepare(consume erp)
        let prepareSeconds = ProcessInfo.processInfo.systemUptime - prepareStart
        let spool = Mutex(try ERP180GaussianSpool(in: stagingDirectory, preset: preset))
        // Scaffold predictions supply depth evidence only. Never spool or bake
        // their splats alongside the high-resolution crops.
        let coarseCount = preset == .highPPD ? ERP180Rig.defaultSevenView.count : 0
        let views = (preset == .highPPD ? ERP180Rig.defaultSevenView : []) + preset.views
        var resampleSeconds = 0.0
        var inferenceSeconds = Array(repeating: 0.0, count: views.count)
        var inputCounts = Array(repeating: 0, count: views.count)
        var validCropPixels = Array(repeating: 0, count: views.count)

        try await withThrowingTaskGroup(of: CropEvent<Cloud>.self) { group in
            var preparedCrop: (index: Int, image: CGImage, started: Double)?
            var predictedCrop: (index: Int, cloud: Cloud, started: Double)?
            var predicting = false
            var spooling = false

            func startPrep(_ index: Int) {
                guard index < views.count else { return }
                let view = views[index]
                group.addTask {
                    try Task.checkCancellation()
                    let start = ProcessInfo.processInfo.systemUptime
                    let crop = try await prepare(prepared, view)
                    try Task.checkCancellation()
                    return .prepared(index: index, crop: crop, started: start,
                                     seconds: ProcessInfo.processInfo.systemUptime - start)
                }
            }

            startPrep(0)
            // A cloud waiting for the spool still occupies the inference slot.
            // Consume each result before refilling its slot.
            while let event = try await group.next() {
                try Task.checkCancellation()
                switch event {
                case let .prepared(index, crop, started, seconds):
                    resampleSeconds += seconds
                    validCropPixels[index] = crop.validPixels
                    preparedCrop = (index, crop.image, started)
                case let .predicted(index, cloud, started, seconds):
                    predicting = false
                    inferenceSeconds[index] = seconds
                    if index + 1 == views.count {
                        inferenceFinished = true
                        await inferenceDidFinish()
                        try Task.checkCancellation()
                    }
                    predictedCrop = (index, cloud, started)
                case let .spooled(index, count, elapsedMs):
                    spooling = false
                    inputCounts[index] = count
                    cropDidSpool(index, views.count, elapsedMs)
                    if !pipelined { startPrep(index + 1) }
                }

                if !spooling, let job = predictedCrop {
                    predictedCrop = nil
                    spooling = true
                    group.addTask {
                        try Task.checkCancellation()
                        let count = try await spoolCrop(job.index, job.cloud) { records in
                            try Task.checkCancellation()
                            try spool.withLock { spool in
                                if job.index < coarseCount {
                                    try spool.appendScaffold(cropID: job.index, records: records)
                                } else {
                                    try spool.append(cropID: job.index - coarseCount, records: records)
                                }
                            }
                            return records.count
                        }
                        return .spooled(index: job.index, count: count,
                                        elapsedMs: (ProcessInfo.processInfo.systemUptime - job.started) * 1_000)
                    }
                }

                if !predicting, predictedCrop == nil, let job = preparedCrop {
                    preparedCrop = nil
                    predicting = true
                    cropWillStart(job.index)
                    group.addTask {
                        try Task.checkCancellation()
                        let start = ProcessInfo.processInfo.systemUptime
                        let cloud = try await inference(job.index, job.image, Float(views[job.index].preset.focalLengthPx))
                        return .predicted(index: job.index, cloud: cloud, started: job.started,
                                          seconds: ProcessInfo.processInfo.systemUptime - start)
                    }
                    if pipelined { startPrep(job.index + 1) }
                }
            }
        }

        try Task.checkCancellation()
        let mergeStart = ProcessInfo.processInfo.systemUptime
        // The camera travels in the shared archive. Keep local folder names private.
        let inputName = inputURL.lastPathComponent
        let diagnostics = try spool.withLock {
            try $0.finish(toPLYURL: stagedPLY, sourceImage: inputName, mode: mode, maxSplats: maxSplats)
        }
        let mergeSeconds = ProcessInfo.processInfo.systemUptime - mergeStart
        guard diagnostics.retainedCounts.reduce(0, +) > 0 else {
            throw ERP180MergeError.noValidOutput
        }

        let totalSeconds = ProcessInfo.processInfo.systemUptime - wholeStart
        let manifest = makeManifest(
            width: width, height: height, inputURL: inputURL, inputName: inputName, model: model, preset: preset,
            diagnostics: diagnostics, mode: mode, maxSplats: maxSplats,
            inputCounts: Array(inputCounts.dropFirst(coarseCount)), validCropPixels: Array(validCropPixels.dropFirst(coarseCount)),
            timings: ["prepareSRGBSeconds": prepareSeconds,
                      "resamplingSeconds": resampleSeconds,
                      "scaffoldInferenceSeconds": Array(inferenceSeconds.prefix(coarseCount)),
                      "inferenceSecondsByCrop": Array(inferenceSeconds.dropFirst(coarseCount)),
                      "mergeAndWriteSeconds": mergeSeconds,
                      "totalSeconds": totalSeconds]
        )
        let json = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: stagedManifest, options: .atomic)
        try Task.checkCancellation()

        // All artifacts are complete before any final path becomes visible.
        var published: [URL] = []
        do {
            try fileManager.moveItem(at: stagedPLY, to: plyURL)
            published.append(plyURL)
            try fileManager.moveItem(at: stagedCamera, to: cameraURL)
            published.append(cameraURL)
            try fileManager.moveItem(at: stagedManifest, to: manifestURL)
            published.append(manifestURL)
        } catch {
            // Never remove a path that another concurrent invocation created.
            for url in published { try? fileManager.removeItem(at: url) }
            throw error
        }
        return ERP180PipelineResult(plyURL: plyURL, cameraURL: cameraURL,
                                    manifestURL: manifestURL, diagnostics: diagnostics)
    }

    private static func makeManifest(
        width: Int, height: Int, inputURL: URL, inputName: String, model: ERP180ModelMetadata, preset: ERP180RigPreset,
        diagnostics: ERP180MergeDiagnostics, mode: ERP180OwnershipMode,
        maxSplats: Int?, inputCounts: [Int], validCropPixels: [Int], timings: [String: Any]
    ) -> [String: Any] {
        let rig: [[String: Any]] = preset.views.map { view in
            ["crop": view.index, "yawRadians": view.yawRadians,
             "pitchRadians": view.pitchRadians,
             "forward": [view.forward.x, view.forward.y, view.forward.z],
             "rotationColumns": [
                [view.rotation.columns.0.x, view.rotation.columns.0.y, view.rotation.columns.0.z],
                [view.rotation.columns.1.x, view.rotation.columns.1.y, view.rotation.columns.1.z],
                [view.rotation.columns.2.x, view.rotation.columns.2.y, view.rotation.columns.2.z]
             ],
             "quaternionWXYZ": [view.quaternion.real, view.quaternion.imag.x,
                                view.quaternion.imag.y, view.quaternion.imag.z]]
        }
        let scales = diagnostics.scales
        let scaleInfo: [String: Any] = [
            "factors": scales.scales,
            "logDepthCoefficients": scales.logDepthCoefficients,
            "scaffoldScales": scales.scaffoldScales,
            "logScales": scales.logScales,
            "unclampedLogScales": scales.unclampedLogScales,
            "clamped": scales.clamped,
            "componentIDs": scales.componentIDs,
            "components": scales.components.map { component in
                ["id": component.id, "anchor": component.anchor, "members": component.members,
                 "unanchored": component.unanchored, "solveFailed": component.solveFailed,
                 "inconsistent": component.inconsistent,
                 "weightedRMS": component.weightedRMS.map { $0 as Any } ?? NSNull()]
            },
            "edges": scales.edges.map { edge in
                ["i": edge.i, "j": edge.j, "sharedBins": edge.sharedBins,
                 "delta": edge.delta, "iqr": edge.iqr, "weight": edge.weight]
            }
        ]
        return [
            "specVersion": 1,
            "preset": preset.rawValue,
            "input": ["path": inputURL.path, "relativePath": inputName,
                      "width": width, "height": height],
            "crop": ["size": ERP180Spec.cropSize, "viewCount": preset.viewCount,
                     "t": preset.t, "featherDeltaRadians": preset.featherDeltaRadians,
                     "fovRadians": preset.fovRadians,
                     "focalLengthPx": preset.focalLengthPx,
                     "disparityFactor": preset.focalLengthPx / Double(ERP180Spec.cropSize),
                     "principalPoint": ERP180Spec.principalPoint,
                     "binCountPhi": preset == .highPPD ? ERP180DepthFit.dimension : ERP180Spec.binCountPhi,
                     "binCountTheta": preset == .highPPD ? ERP180DepthFit.dimension : ERP180Spec.binCountTheta],
            "rig": rig,
            "model": ["checkpointHash": model.modelHash.map { $0 as Any } ?? NSNull(),
                      "sharpRevision": model.sharpRevision.map { $0 as Any } ?? NSNull(),
                      "coreMLVersion": model.coreMLVersion.map { $0 as Any } ?? NSNull(),
                      "precision": model.precision.map { $0 as Any } ?? NSNull(),
                      "focalInputRoute": model.focalInputRoute,
                      "localGaussianBoundary": "metric OpenCV; colors/opacity/scales encoded as ERP180LocalGaussian"],
            "stageTimings": timings,
            "ownershipMode": mode == .hard ? "hard" : "feathered",
            "budget": ["policy": maxSplats.map { $0 > 0 ? "global_top_pre_feather_alpha_then_crop_vertex" : "uncapped_reference" }
                ?? "uncapped_reference",
                       "maxSplats": maxSplats.map { $0 as Any } ?? NSNull(),
                       "inputCounts": inputCounts,
                       "validatedCounts": diagnostics.validatedCounts,
                       "validCropPixels": validCropPixels,
                       "retainedCounts": diagnostics.retainedCounts,
                       "preBudgetCount": diagnostics.preBudgetCount,
                       "postBudgetCount": diagnostics.postBudgetCount,
                       "budgetPruned": diagnostics.budgetPruned,
                       "retainedTotal": diagnostics.retainedCounts.reduce(0, +)],
            "rejections": ["invalid": diagnostics.rejectedInvalid,
                           "geometry": diagnostics.rejectedGeometry,
                           "ownership": diagnostics.rejectedOwnership,
                           "backHemisphere": diagnostics.rejectedBackHemisphere,
                           "sourceCrop": diagnostics.rejectedSourceCrop,
                           "seamConflictFallbacks": diagnostics.seamConflictFallbacks,
                           "alpha": diagnostics.rejectedAlpha],
            "scaleDiagnostics": scaleInfo,
            "metricScale": true
        ]
    }
}
