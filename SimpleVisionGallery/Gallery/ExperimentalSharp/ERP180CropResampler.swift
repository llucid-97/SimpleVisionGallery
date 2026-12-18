import CoreGraphics
import Dispatch
import Foundation
import simd

enum ERP180ResamplingError: Error, LocalizedError {
    case invalidDimensions
    case sourceConversionFailed
    case cropImageCreationFailed

    var errorDescription: String? {
        switch self {
        case .invalidDimensions: return "The ERP image dimensions must be positive."
        case .sourceConversionFailed: return "Could not convert the ERP image to sRGB RGBA8."
        case .cropImageCreationFailed: return "Could not create the RGB8 crop image."
        }
    }
}

/// An ERP converted once to top-down, contiguous, composited sRGB RGB8 pixels.
nonisolated struct ERP180PreparedImage: Sendable {
    let width: Int
    let height: Int
    let rgb8: [UInt8]

    static func prepare(_ image: consuming CGImage) throws -> ERP180PreparedImage {
        try autoreleasepool {
            let width = image.width
            let height = image.height
            guard width > 0, height > 0 else { throw ERP180ResamplingError.invalidDimensions }

            let pixelCount = width.multipliedReportingOverflow(by: height)
            guard !pixelCount.overflow, pixelCount.partialValue <= Int.max / 4 else {
                throw ERP180ResamplingError.invalidDimensions
            }
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            let bytesPerRow = width * 4
            var rgba = [UInt8](repeating: 0, count: pixelCount.partialValue * 4)
            let info = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
            let rendered = rgba.withUnsafeMutableBytes { storage -> Bool in
                guard let baseAddress = storage.baseAddress,
                      let context = CGContext(
                        data: baseAddress,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: bytesPerRow,
                        space: colorSpace,
                        bitmapInfo: info.rawValue
                      ) else { return false }

                // CGImage drawing into a bitmap context already writes row zero as the
                // source's top row. Keep the default transform to preserve ERP row order.
                context.interpolationQuality = .none
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard rendered else { throw ERP180ResamplingError.sourceConversionFailed }

            // The RGBA context stores premultiplied RGB. Blend over exact sRGB 0.5, then
            // quantize once to RGB8 using floor(255*c + 0.5).
            var rgb = [UInt8](repeating: 0, count: pixelCount.partialValue * 3)
            for pixel in 0..<pixelCount.partialValue {
                let source = pixel * 4
                let target = pixel * 3
                let alpha = Double(rgba[source + 3]) / 255.0
                for channel in 0..<3 {
                    let premultiplied = Double(rgba[source + channel]) / 255.0
                    let composited = premultiplied + 0.5 * (1 - alpha)
                    rgb[target + channel] = UInt8(min(255, max(0, floor(composited * 255 + 0.5))))
                }
            }
            return ERP180PreparedImage(width: width, height: height, rgb8: rgb)
        }
    }
}

nonisolated struct ERP180Crop {
    let image: CGImage
    /// One byte per crop pixel; nil when the caller did not request the validity mask.
    let validityMask: [UInt8]?
    /// Packed row-major RGB8 crop bytes, useful for inference adapters that consume raw pixels.
    let rgb8: [UInt8]
}

nonisolated enum ERP180CropResampler {
    static func resample(
        image: CGImage,
        view: ERP180RigView,
        includeValidityMask: Bool = true
    ) throws -> ERP180Crop {
        try resample(prepared: ERP180PreparedImage.prepare(image), view: view, includeValidityMask: includeValidityMask)
    }

    static func resample(
        prepared: ERP180PreparedImage,
        view: ERP180RigView,
        includeValidityMask: Bool = true
    ) throws -> ERP180Crop {
        try autoreleasepool {
            let sourceWidth = prepared.width
            let sourceHeight = prepared.height
            guard sourceWidth > 0, sourceHeight > 0,
                  prepared.rgb8.count == sourceWidth * sourceHeight * 3 else {
                throw ERP180ResamplingError.invalidDimensions
            }

            let size = ERP180Spec.cropSize
            let cropPixelCount = size * size
            var output = [UInt8](repeating: 0, count: cropPixelCount * 3)
            var mask = includeValidityMask ? [UInt8](repeating: 0, count: cropPixelCount) : nil
            let rotation = view.rotation

            try prepared.rgb8.withUnsafeBufferPointer { source in
                try output.withUnsafeMutableBufferPointer { destination in
                    if includeValidityMask {
                        try mask!.withUnsafeMutableBufferPointer { maskBuffer in
                            try renderRows(
                                size: size,
                                sourceWidth: sourceWidth,
                                sourceHeight: sourceHeight,
                                rotation: rotation, focalLengthPx: view.preset.focalLengthPx,
                                source: source,
                                destination: destination,
                                mask: maskBuffer
                            )
                        }
                    } else {
                        try renderRows(
                            size: size,
                            sourceWidth: sourceWidth,
                            sourceHeight: sourceHeight,
                            rotation: rotation, focalLengthPx: view.preset.focalLengthPx,
                            source: source,
                            destination: destination,
                            mask: nil
                        )
                    }
                }
            }

            try Task.checkCancellation()
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            let provider = CGDataProvider(data: Data(output) as CFData)
            guard let provider,
                  let cropImage = CGImage(
                    width: size,
                    height: size,
                    bitsPerComponent: 8,
                    bitsPerPixel: 24,
                    bytesPerRow: size * 3,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                  ) else {
                throw ERP180ResamplingError.cropImageCreationFailed
            }
            return ERP180Crop(image: cropImage, validityMask: mask, rgb8: output)
        }
    }

    private static func renderRows(
        size: Int,
        sourceWidth: Int,
        sourceHeight: Int,
        rotation: simd_double3x3,
        focalLengthPx: Double,
        source: UnsafeBufferPointer<UInt8>,
        destination: UnsafeMutableBufferPointer<UInt8>,
        mask: UnsafeMutableBufferPointer<UInt8>?
    ) throws {
        // concurrentPerform returns before the borrowed buffers expire. Each
        // worker writes a disjoint output row and only reads the source.
        nonisolated(unsafe) let source = source
        nonisolated(unsafe) let destination = destination
        nonisolated(unsafe) let mask = mask
        let renderRow: @Sendable (Int) -> Void = { row in
            let v = Double(row)
            for column in 0..<size {
                let a = ((Double(column) + 0.5) - ERP180Spec.principalPoint) / focalLengthPx
                let b = ((v + 0.5) - ERP180Spec.principalPoint) / focalLengthPx
                let local = SIMD3(a, b, 1) / sqrt(a * a + b * b + 1)
                let world = rotation * local
                let outputPixel = row * size + column
                let outputOffset = outputPixel * 3

                guard world.z >= 0 else {
                    destination[outputOffset] = 128
                    destination[outputOffset + 1] = 128
                    destination[outputOffset + 2] = 128
                    mask?[outputPixel] = 0
                    continue
                }

                let erp = worldRayToERPPixel(world, width: sourceWidth, height: sourceHeight)
                let x = min(Double(sourceWidth - 1), max(0, erp.u))
                let y = min(Double(sourceHeight - 1), max(0, erp.v))
                let x0 = Int(floor(x))
                let y0 = Int(floor(y))
                let x1 = min(x0 + 1, sourceWidth - 1)
                let y1 = min(y0 + 1, sourceHeight - 1)
                let tx = x - Double(x0)
                let ty = y - Double(y0)
                let w00 = (1 - tx) * (1 - ty)
                let w10 = tx * (1 - ty)
                let w01 = (1 - tx) * ty
                let w11 = tx * ty
                let p00 = (y0 * sourceWidth + x0) * 3
                let p10 = (y0 * sourceWidth + x1) * 3
                let p01 = (y1 * sourceWidth + x0) * 3
                let p11 = (y1 * sourceWidth + x1) * 3

                for channel in 0..<3 {
                    let value = w00 * Double(source[p00 + channel])
                        + w10 * Double(source[p10 + channel])
                        + w01 * Double(source[p01 + channel])
                        + w11 * Double(source[p11 + channel])
                    destination[outputOffset + channel] = UInt8(min(255, max(0, floor(value + 0.5))))
                }
                mask?[outputPixel] = 1
            }
        }
        // GCD workers do not inherit Swift task cancellation. Check between batches.
        let rowsPerBatch = 128
        for firstRow in stride(from: 0, to: size, by: rowsPerBatch) {
            try Task.checkCancellation()
            DispatchQueue.concurrentPerform(iterations: min(rowsPerBatch, size - firstRow)) { offset in
                renderRow(firstRow + offset)
            }
        }
    }

    private static func quantize(_ value: Double) -> UInt8 {
        UInt8(min(255, max(0, floor(value * 255 + 0.5))))
    }
}
