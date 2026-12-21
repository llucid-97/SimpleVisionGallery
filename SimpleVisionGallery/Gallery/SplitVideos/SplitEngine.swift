import AVFoundation
import Foundation

/// Small AVFoundation-only splitter shared by the Album and Folder workflows.
nonisolated enum SplitEngine {
    static func plan(source: URL, seconds: Int) async throws -> [CMTimeRange] {
        guard seconds > 0 else { throw SplitError.invalidSettings }
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.load(.tracks)
        guard let video = tracks.first(where: { $0.mediaType == .video }) else {
            throw SplitError.noVideoTrack
        }
        let total = CMTimeGetSeconds(duration)
        guard total.isFinite, total > 0 else { throw SplitError.invalidDuration }
        let keyframes = try keyframeTimes(asset: asset, track: video, duration: total)
        var points: [Double] = [0]
        var start = 0.0
        var keyframeCursor = 0
        while start < total - 0.001 {
            let target = start + Double(seconds)
            let end: Double
            if target >= total { end = total }
            else {
                while keyframeCursor < keyframes.count, keyframes[keyframeCursor] <= start + 0.5 {
                    keyframeCursor += 1
                }
                while keyframeCursor + 1 < keyframes.count,
                      abs(keyframes[keyframeCursor + 1] - target) < abs(keyframes[keyframeCursor] - target) {
                    keyframeCursor += 1
                }
                end = keyframeCursor < keyframes.count ? keyframes[keyframeCursor] : target
            }
            guard end > start + 0.001 else { throw SplitError.invalidPlan }
            points.append(min(end, total))
            start = min(end, total)
        }
        return zip(points, points.dropFirst()).map {
            CMTimeRange(start: CMTime(seconds: $0, preferredTimescale: 600),
                        end: CMTime(seconds: $1, preferredTimescale: 600))
        }
    }

    static func export(source: URL, range: CMTimeRange, to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        // Export from the original asset to retain track associations, transforms
        // and multi-view format descriptions without decoding or re-encoding.
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw SplitError.exportUnavailable
        }
        session.timeRange = range
        session.metadata = try await asset.load(.metadata)
        try Task.checkCancellation()
        try await session.export(to: destination, as: .mov)
    }

    static func validate(_ url: URL, range: CMTimeRange, source: URL) async throws -> Double {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { throw SplitError.invalidOutput }
        let output = AVURLAsset(url: url)
        let tracks = try await output.load(.tracks)
        let original = AVURLAsset(url: source)
        let sourceTracks = try await original.load(.tracks)
        guard tracks.contains(where: { $0.mediaType == .video }) else { throw SplitError.invalidOutput }
        for type in [AVMediaType.audio, .video] {
            let inputs = sourceTracks.filter { $0.mediaType == type }
            let outputs = tracks.filter { $0.mediaType == type }
            guard inputs.count == outputs.count else { throw SplitError.invalidOutput }
            if type == .video {
                for (input, output) in zip(inputs, outputs) {
                    try await compareVideoFormat(source: input, output: output)
                }
            }
        }
        try await requireReadableSamples(asset: output, tracks: tracks)
        let actual = CMTimeGetSeconds(try await output.load(.duration))
        let expected = CMTimeGetSeconds(range.duration)
        guard actual.isFinite, actual > 0, abs(actual - expected) <= max(0.35, expected * 0.03) else {
            throw SplitError.durationMismatch
        }
        return actual
    }

    static func verifyBatch(ranges: [CMTimeRange], durations: [Double], source: URL) async throws {
        guard !ranges.isEmpty, ranges.count == durations.count else { throw SplitError.invalidPlan }
        let sourceDuration = CMTimeGetSeconds(try await AVURLAsset(url: source).load(.duration))
        var cursor = 0.0
        for (range, duration) in zip(ranges, durations) {
            let start = CMTimeGetSeconds(range.start), planned = CMTimeGetSeconds(range.duration)
            guard abs(start - cursor) <= 0.02, duration.isFinite,
                  abs(duration - planned) <= max(0.35, planned * 0.03) else { throw SplitError.batchMismatch }
            cursor += planned
        }
        guard abs(cursor - sourceDuration) <= max(0.5, sourceDuration * 0.01) else { throw SplitError.batchMismatch }
    }

    private static func keyframeTimes(asset: AVAsset, track: AVAssetTrack, duration: Double) throws -> [Double] {
        guard let reader = try? AVAssetReader(asset: asset) else { return estimate(duration) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return estimate(duration) }
        reader.add(output)
        guard reader.startReading() else { return estimate(duration) }
        var result = [0.0]
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
                let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                if time.isFinite, time > (result.last ?? -1) + 0.001 { result.append(time) }
            }
        }
        reader.cancelReading()
        return result.count > 1 ? result : estimate(duration)
    }

    private static func estimate(_ duration: Double) -> [Double] {
        stride(from: 0.0, to: duration, by: 2.0).map { $0 }
    }

    private static func requireReadableSamples(asset: AVAsset, tracks: [AVAssetTrack]) async throws {
        for track in tracks where track.mediaType == .video || track.mediaType == .audio {
            try Task.checkCancellation()
            // Isolate each reader so interleaved tracks cannot starve each other.
            let reader = try AVAssetReader(asset: asset)
            defer { if reader.status == .reading { reader.cancelReading() } }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw SplitError.invalidOutput }
            reader.add(output)
            guard reader.startReading() else { throw SplitError.invalidOutput }
            var hasData = false
            while true {
                try Task.checkCancellation()
                guard let sample = output.copyNextSampleBuffer() else { break }
                // Ignore zero-size edit markers, then drain to EOF to catch late errors.
                if CMSampleBufferGetNumSamples(sample) > 0, CMSampleBufferGetTotalSampleSize(sample) > 0 { hasData = true }
            }
            guard reader.status == .completed, hasData else {
                if reader.status == .failed { throw reader.error ?? SplitError.invalidOutput }
                throw SplitError.invalidOutput
            }
        }
    }

    private static func compareVideoFormat(source: AVAssetTrack, output: AVAssetTrack) async throws {
        let sourceDescriptions = try await source.load(.formatDescriptions)
        let outputDescriptions = try await output.load(.formatDescriptions)
        guard let sourceDescription = sourceDescriptions.first,
              let outputDescription = outputDescriptions.first,
              CMFormatDescriptionGetMediaSubType(sourceDescription) == CMFormatDescriptionGetMediaSubType(outputDescription),
              CMVideoFormatDescriptionGetDimensions(sourceDescription).width == CMVideoFormatDescriptionGetDimensions(outputDescription).width,
              CMVideoFormatDescriptionGetDimensions(sourceDescription).height == CMVideoFormatDescriptionGetDimensions(outputDescription).height
        else { throw SplitError.formatChanged }
        guard let sourceExtensions = CMFormatDescriptionGetExtensions(sourceDescription) as NSDictionary?,
              let outputExtensions = CMFormatDescriptionGetExtensions(outputDescription) as NSDictionary? else {
            throw SplitError.formatChanged
        }
        for key in sourceExtensions.allKeys {
            let name = String(describing: key).lowercased()
            guard name.contains("stereo") || name.contains("spatial") || name.contains("view") || name.contains("disparity") else { continue }
            guard let value = sourceExtensions[key], let copied = outputExtensions[key],
                  String(describing: value) == String(describing: copied) else { throw SplitError.formatChanged }
        }
    }
}

nonisolated enum SplitError: LocalizedError {
    case invalidSettings, noVideoTrack, invalidDuration, invalidPlan, exportUnavailable, invalidOutput, durationMismatch, batchMismatch, formatChanged
    var errorDescription: String? {
        switch self {
        case .invalidSettings: "Segment length must be positive."
        case .noVideoTrack: "The source has no video track."
        case .invalidDuration: "The source duration is invalid."
        case .invalidPlan: "The split plan is invalid."
        case .exportUnavailable: "AVFoundation could not create an export session."
        case .invalidOutput: "The exported chunk is empty or unreadable."
        case .durationMismatch: "The exported chunk duration does not match its planned range."
        case .batchMismatch: "The exported chunks do not cover the source continuously."
        case .formatChanged: "The exported chunk changed the source video format or spatial view metadata."
        }
    }
}
