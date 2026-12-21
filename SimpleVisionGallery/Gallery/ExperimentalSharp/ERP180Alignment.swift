import Foundation
import simd

/// All depths are logarithms of capture-eye radius, never camera Z.
nonisolated struct ERP180Alignment {
    let diagnostics: ERP180ScaleDiagnostics
    let coefficients: [SIMD8<Double>]
    let aligned: [[Double?]]

    static func scaffold(_ maps: [[Double?]], scales: [Double]) -> [Float]? {
        guard !maps.isEmpty else { return nil }
        // Combine in log space with a median to reject isolated predictions.
        var samples = [Double]()
        return maps[0].indices.map { bin in
            samples.removeAll(keepingCapacity: true)
            for i in maps.indices {
                if let depth = maps[i][bin] { samples.append(depth + scales[i]) }
            }
            guard !samples.isEmpty else { return .nan }
            samples.sort()
            let mid = samples.count / 2
            return Float((samples[mid] + samples[(samples.count - 1) / 2]) / 2)
        }
    }

    init(maps: [[Double?]], preset: ERP180RigPreset, coarse: [[Double?]] = []) {
        let graph = ERP180GaussianMerger.solveScales(maps, preset: preset)
        guard preset == .highPPD else {
            diagnostics = graph
            coefficients = graph.logScales.map { SIMD8($0, 0, 0, 0, 0, 0, 0, 0) }
            aligned = ERP180GaussianMerger.alignedDepthMaps(maps, scales: graph.scales)
            return
        }
        let coarseScales = coarse.isEmpty ? [] : ERP180GaussianMerger.solveScales(coarse).logScales
        let fit = ERP180DepthFit.solve(maps: maps.map { $0.map { Float($0 ?? .nan) } },
                                       scaffold: Self.scaffold(coarse, scales: coarseScales))
        coefficients = fit
        let raw = fit.map { $0[0] }
        let centers = raw.map(Self.clamp)
        diagnostics = ERP180ScaleDiagnostics(logDepthCoefficients: fit.map { c in (0..<6).map { c[$0] } },
            scaffoldScales: coarseScales.map(exp), logScales: centers, scales: centers.map(exp),
            unclampedLogScales: raw, clamped: zip(raw, centers).map { $0 != $1 },
            componentIDs: graph.componentIDs, components: graph.components, edges: graph.edges)
        let n = ERP180DepthFit.dimension
        aligned = maps.enumerated().map { i, map in
            let inverse = preset.views[i].rotation.transpose
            return map.enumerated().map { bin, depth in
                guard let depth else { return nil }
                let ray = erpPixelToWorldRay(u: bin % n, v: bin / n, width: n, height: n)
                let correction = Self.evaluate(fit[i], at: inverse * ray, tangent: preset.t).value
                return log(ERP180GaussianWarp.compressedRadius(exp(depth + correction)))
            }
        }
    }

    private static func clamp(_ value: Double) -> Double {
        min(ERP180Spec.scaleBounds.upperBound, max(ERP180Spec.scaleBounds.lowerBound, value))
    }

    static func evaluate(_ c: SIMD8<Double>, at p: SIMD3<Double>, tangent: Double)
        -> (value: Double, gradient: SIMD3<Double>) {
        let inv = 1 / (p.z * tangent)
        let u = p.x * inv, v = p.y * inv
        let raw = c[0] + c[1]*u + c[2]*v + c[3]*u*v + c[4]*u*u + c[5]*v*v
        let value = clamp(raw)
        guard value == raw else { return (value, .zero) }
        let du = c[1] + c[3]*v + 2*c[4]*u
        let dv = c[2] + c[3]*u + 2*c[5]*v
        return (value, SIMD3(du * inv, dv * inv, -(du*u + dv*v) / p.z))
    }

    func transform(_ g: ERP180LocalGaussian, crop: Int, preset: ERP180RigPreset) -> ERP180LocalGaussian? {
        let correction = Self.evaluate(coefficients[crop], at: g.mean, tangent: preset.t)
        guard let local = ERP180GaussianWarp.apply(g, logScale: correction.value,
                                                   gradient: correction.gradient) else { return nil }
        return ERP180GaussianMerger.transform(local, crop: crop, scale: 1, preset: preset)
    }
}
