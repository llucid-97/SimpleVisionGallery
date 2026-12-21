import Foundation
import simd

/// Fits a smooth log radial-depth correction in each high-resolution view.
/// Missing or multimodal bins are represented by NaN before reaching this solver.
nonisolated enum ERP180DepthFit {
    static let dimension = 720
    private static let terms = 6

    /// The second view is -1 for a metric scaffold anchor. Coordinates and
    /// observations stay Float-sized, while accumulation and fitting use Double.
    private struct Observation {
        var coordinates: SIMD4<Float>
        var target: Float
        var weight: Float
        var first: Int16
        var second: Int16
    }

    private struct Sample {
        var view: Int
        var coordinates: SIMD2<Float>
        var depth: Float
    }

    private static func basis(_ u: Float, _ v: Float) -> SIMD8<Double> {
        let x = Double(u)
        let y = Double(v)
        return SIMD8(1, x, y, x * y, x * x, y * y, 0, 0)
    }

    private static func evaluate(_ coefficients: SIMD8<Double>, _ basis: SIMD8<Double>) -> Double {
        var result = 0.0
        for term in 0..<terms { result += coefficients[term] * basis[term] }
        return result
    }

    /// Each input is a pixel-center 720×720 ERP log radial-depth map. All finite
    /// overlap samples participate, including anchors in views without a horizon.
    /// The six active lanes are a, b, c, d, e, f for 1, u, v, uv, u², v².
    static func solve(maps: [[Float]], scaffold: [Float]?) -> [SIMD8<Double>] {
        let rig = ERP180RigPreset.highPPD
        let count = rig.viewCount
        let binCount = dimension * dimension
        guard maps.count == count, maps.allSatisfy({ $0.count == binCount }),
              scaffold == nil || scaffold?.count == binCount else {
            return Array(repeating: .zero, count: count)
        }

        let rotations = rig.views.map { $0.rotation.transpose }
        let tangent = rig.t
        let longitude = (0..<dimension).map { Double.pi * ((Double($0) + 0.5) / Double(dimension) - 0.5) }
        let latitude = (0..<dimension).map { Double.pi * (0.5 - (Double($0) + 0.5) / Double(dimension)) }
        let sinLongitude = longitude.map(sin)
        let cosLongitude = longitude.map(cos)
        let sinLatitude = latitude.map(sin)
        let cosLatitude = latitude.map(cos)
        var observations = [Observation]()
        observations.reserveCapacity(binCount * 3)
        var support = Array(repeating: 0.0, count: count)
        var anchorResiduals = Array(repeating: [Float](), count: count)
        var samples = [Sample]()
        samples.reserveCapacity(count)

        for row in 0..<dimension {
            for column in 0..<dimension {
                let bin = row * dimension + column
                let direction = SIMD3(cosLatitude[row] * sinLongitude[column],
                                      -sinLatitude[row],
                                      cosLatitude[row] * cosLongitude[column])
                samples.removeAll(keepingCapacity: true)
                for view in 0..<count {
                    let depth = maps[view][bin]
                    guard depth.isFinite else { continue }
                    let local = rotations[view] * direction
                    guard local.z > 0 else { continue }
                    let u = local.x / (local.z * tangent)
                    let v = local.y / (local.z * tangent)
                    guard abs(u) <= 1.001, abs(v) <= 1.001 else { continue }
                    samples.append(Sample(view: view, coordinates: SIMD2(Float(u), Float(v)), depth: depth))
                }
                guard !samples.isEmpty else { continue }

                if let depth = scaffold?[bin], depth.isFinite {
                    for sample in samples {
                        let target = depth - sample.depth
                        observations.append(Observation(
                            coordinates: SIMD4(sample.coordinates.x, sample.coordinates.y, 0, 0),
                            target: target, weight: 0.35,
                            first: Int16(sample.view), second: -1))
                        support[sample.view] += 0.35
                        // A deterministic subset gives a robust starting scale
                        // without sorting every scaffold observation.
                        if bin.isMultiple(of: 16) { anchorResiduals[sample.view].append(target) }
                    }
                }

                guard samples.count > 1 else { continue }
                let weight = Float(1.0 / Double(samples.count - 1))
                for first in 0..<(samples.count - 1) {
                    let a = samples[first]
                    for second in (first + 1)..<samples.count {
                        let b = samples[second]
                        observations.append(Observation(
                            coordinates: SIMD4(a.coordinates.x, a.coordinates.y, b.coordinates.x, b.coordinates.y),
                            target: b.depth - a.depth, weight: weight,
                            first: Int16(a.view), second: Int16(b.view)))
                        support[a.view] += Double(weight)
                        support[b.view] += Double(weight)
                    }
                }
            }
        }

        var coefficients = Array(repeating: SIMD8<Double>.zero, count: count)
        for view in 0..<count where !anchorResiduals[view].isEmpty {
            anchorResiduals[view].sort()
            coefficients[view][0] = Double(anchorResiduals[view][anchorResiduals[view].count / 2])
        }
        let initial = coefficients
        guard !observations.isEmpty else { return coefficients }

        let unknowns = count * terms
        let huberDelta = 0.10
        // The system has only 114 unknowns. Sparse rows contribute two 6×6
        // diagonal blocks and one cross block, with no dense observation matrix.
        for _ in 0..<8 {
            var normal = Array(repeating: Array(repeating: 0.0, count: unknowns), count: unknowns)
            var rhs = Array(repeating: 0.0, count: unknowns)
            for observation in observations {
                let first = Int(observation.first)
                let second = Int(observation.second)
                let xy = observation.coordinates
                let a = basis(xy.x, xy.y)
                let b = second >= 0 ? basis(xy.z, xy.w) : .zero
                let predicted = evaluate(coefficients[first], a)
                    - (second >= 0 ? evaluate(coefficients[second], b) : 0)
                let target = Double(observation.target)
                let residual = abs(predicted - target)
                let weight = Double(observation.weight) * min(1, huberDelta / max(residual, 1e-12))
                let offsetA = first * terms
                let offsetB = second * terms
                for term in 0..<terms {
                    let wa = weight * a[term]
                    rhs[offsetA + term] += wa * target
                    for other in 0..<terms {
                        normal[offsetA + term][offsetA + other] += wa * a[other]
                    }
                    if second >= 0 {
                        let wb = weight * b[term]
                        rhs[offsetB + term] -= wb * target
                        for other in 0..<terms {
                            normal[offsetB + term][offsetB + other] += wb * b[other]
                            normal[offsetA + term][offsetB + other] -= wa * b[other]
                            normal[offsetB + other][offsetA + term] -= wa * b[other]
                        }
                    }
                }
            }

            for view in 0..<count {
                let effectiveSupport = max(1, support[view])
                for term in 0..<terms {
                    // A weak intercept gauge keeps disconnected views finite.
                    // Linear drift is penalized mildly, curvature more strongly.
                    let strength: Double
                    switch term {
                    case 0: strength = effectiveSupport * 1e-6
                    case 1, 2: strength = effectiveSupport * 1e-4
                    default: strength = effectiveSupport * 1e-3
                    }
                    let index = view * terms + term
                    normal[index][index] += strength
                    if term == 0 { rhs[index] += strength * initial[view][0] }
                }
            }
            if scaffold == nil {
                // Without metric anchors the front view defines the global
                // scale gauge. Its angular correction can still vary smoothly.
                let strength = max(1, support[0])
                normal[0][0] += strength
            }
            guard let solution = ERP180GaussianMerger.choleskySolve(normal, rhs) else { break }
            var maxChange = 0.0
            for view in 0..<count {
                for term in 0..<terms {
                    let value = solution[view * terms + term]
                    maxChange = max(maxChange, abs(value - coefficients[view][term]))
                    coefficients[view][term] = value
                }
            }
            if maxChange < 1e-5 { break }
        }
        // A crop spanning a reflective surface and sky can have incompatible
        // scales on its two halves. A steep fit then pulls even well-resolved
        // sky toward the eye. Bound the center slope in normalized coordinates
        // and shrink the curvature with it, keeping a single quadratic.
        // Pivot at the outward end of the fitted slope on the unit disk.
        // Pivoting at the center would undo the large correction needed
        // on the collapsed side of a mixed water/sky crop.
        for i in coefficients.indices {
            let slope = hypot(coefficients[i][1], coefficients[i][2])
            if slope > 1 {
                let c = coefficients[i]
                let u = c[1] / slope, v = c[2] / slope
                let rise = slope + c[3]*u*v + c[4]*u*u + c[5]*v*v
                let outward = min(ERP180Spec.scaleBounds.upperBound, c[0] + rise)
                coefficients[i][0] += max(0, outward - c[0]) * (1 - 1 / slope)
                for term in 1..<terms { coefficients[i][term] /= slope }
            }
        }
        return coefficients
    }
}
