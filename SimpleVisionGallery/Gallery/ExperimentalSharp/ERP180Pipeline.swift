import CoreGraphics
import Foundation
import simd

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
    /// Inference receives the crop plus explicit focal length in pixels.
    /// The closure must return canonical local metric Gaussians in the PLY field
    /// convention; it must not return raw decoder tensors or unproject twice.
    typealias Inference = (CGImage, Float) async throws -> [ERP180LocalGaussian]

    /// Runs serial model calls, spools each crop immediately, solves scale,
    /// and streams the merged output to a staged PLY before publishing the files.
    static func generate(
        erp: consuming CGImage,
        inputURL: URL,
        plyURL: URL,
        model: ERP180ModelMetadata,
        preset: ERP180RigPreset = .standard,
        mode: ERP180OwnershipMode = .feathered,
        maxSplats: Int? = nil,
        cropWillStart: (_ cropIndex: Int) -> Void = { _ in },
        cropDidSpool: (_ cropIndex: Int, _ cropCount: Int, _ cropMs: Double) -> Void = { _, _, _ in },
        inferenceDidFinish: () async -> Void = {},
        inference: Inference
    ) async throws -> ERP180PipelineResult {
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
        let spool = try ERP180GaussianSpool(in: stagingDirectory, preset: preset)
        var resampleSeconds = 0.0
        var inferenceSeconds = Array(repeating: 0.0, count: preset.viewCount)
        var inputCounts = Array(repeating: 0, count: preset.viewCount)
        var validCropPixels = Array(repeating: 0, count: preset.viewCount)

        do {
            defer { await inferenceDidFinish() }
            for view in preset.views {
                cropWillStart(view.index)
                try Task.checkCancellation()
                let resampleStart = ProcessInfo.processInfo.systemUptime
                do {
                    let crop = try ERP180CropResampler.resample(prepared: prepared, view: view, includeValidityMask: true)
                    resampleSeconds += ProcessInfo.processInfo.systemUptime - resampleStart
                    validCropPixels[view.index] = crop.validityMask?.reduce(into: 0) { count, valid in
                        if valid != 0 { count += 1 }
                    } ?? 0

                    let inferenceStart = ProcessInfo.processInfo.systemUptime
                    let local = try await inference(crop.image, Float(preset.focalLengthPx))
                    inferenceSeconds[view.index] = ProcessInfo.processInfo.systemUptime - inferenceStart
                    inputCounts[view.index] = local.count
                    try Task.checkCancellation()
                    try spool.append(cropID: view.index, records: local)
                }
                cropDidSpool(view.index, preset.viewCount,
                             (ProcessInfo.processInfo.systemUptime - resampleStart) * 1_000)
            }
        }

        try Task.checkCancellation()
        let mergeStart = ProcessInfo.processInfo.systemUptime
        let inputName = relativeSourcePath(inputURL, relativeTo: outputDirectory)
        let diagnostics = try spool.finish(toPLYURL: stagedPLY, sourceImage: inputName,
                                           mode: mode, maxSplats: maxSplats)
        let mergeSeconds = ProcessInfo.processInfo.systemUptime - mergeStart
        guard diagnostics.retainedCounts.reduce(0, +) > 0 else {
            throw ERP180MergeError.noValidOutput
        }

        let totalSeconds = ProcessInfo.processInfo.systemUptime - wholeStart
        let manifest = makeManifest(
            width: width, height: height, inputURL: inputURL, inputName: inputName, model: model, preset: preset,
            diagnostics: diagnostics, mode: mode, maxSplats: maxSplats,
            inputCounts: inputCounts, validCropPixels: validCropPixels,
            timings: ["prepareSRGBSeconds": prepareSeconds,
                      "resamplingSeconds": resampleSeconds,
                      "inferenceSecondsByCrop": inferenceSeconds,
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

    private static func relativeSourcePath(_ source: URL, relativeTo directory: URL) -> String {
        let sourceParts = source.standardizedFileURL.pathComponents
        let baseParts = directory.standardizedFileURL.pathComponents
        var shared = 0
        while shared < min(sourceParts.count, baseParts.count), sourceParts[shared] == baseParts[shared] {
            shared += 1
        }
        let upward = Array(repeating: "..", count: baseParts.count - shared)
        return (upward + sourceParts.dropFirst(shared)).joined(separator: "/")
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
                     "binCountPhi": ERP180Spec.binCountPhi,
                     "binCountTheta": ERP180Spec.binCountTheta],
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
