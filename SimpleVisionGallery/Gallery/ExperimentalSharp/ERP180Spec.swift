import Foundation
import simd

/// Constants and reference geometry for the Option A ERP180 pipeline.
nonisolated enum ERP180Spec {
    static let cropSize = 1536
    static let fovRadians = ERP180RigPreset.standard.fovRadians
    static let focalLengthPx = ERP180RigPreset.standard.focalLengthPx
    static let principalPoint = Double(cropSize) / 2
    static let binCountPhi = 180
    static let binCountTheta = 180
    static let evidenceMinAlpha = 0.05
    static let evidenceRadiusRange = 0.05...1000.0
    static let minSamplesPerBin = 3
    static let minOpacitySumPerBin = 0.15
    static let maxBinLogDepthIQR = 0.15
    static let minPairOverlapBins = 64
    static let maxPairLogRatioIQR = 0.20
    static let scaleClampRange = 0.5...2.0
    static let featherDeltaRadians = ERP180RigPreset.standard.featherDeltaRadians
    static let seamDepthDisagreementLog = log(1.10)
    static let alphaMin = 1.0 / 255.0
    static let epsilonAlpha = 1e-6
    static let shC0 = 0.28209479177387814
    static let angularBinCount = binCountPhi * binCountTheta
}

nonisolated public enum ERP180RigPreset: String, Sendable, CaseIterable, Hashable {
    case standard
    case highPPD = "high_ppd"

    var fovRadians: Double { self == .standard ? .pi / 2 : 48 * .pi / 180 }
    // Keep the exact unit tangent for the original rig, including its edge tests.
    var t: Double { self == .standard ? 1 : tan(fovRadians / 2) }
    var focalLengthPx: Double { ERP180Spec.principalPoint / t }
    var featherDeltaRadians: Double { (self == .standard ? 4.0 : 1.5) * .pi / 180 }
    var views: [ERP180RigView] {
        switch self {
        case .standard: ERP180Rig.defaultSevenView
        case .highPPD: ERP180Rig.highPPDViews
        }
    }
    var viewCount: Int { views.count }
}

nonisolated struct ERP180RigView: Sendable {
    let preset: ERP180RigPreset
    let index: Int
    let yawRadians: Double
    let pitchRadians: Double
    let forward: SIMD3<Double>
    let right: SIMD3<Double>
    let down: SIMD3<Double>
    let rotation: simd_double3x3
    /// simd_quatd uses scalar `real` and vector `imag`; PLY serialization is separately WXYZ.
    let quaternion: simd_quatd

    var axis: SIMD3<Double> { forward }
}

nonisolated enum ERP180Rig {
    static let defaultSevenView: [ERP180RigView] = makeViews(.standard, tilts: [.pi / 3])

    static let highPPDViews = makeViews(.highPPD, tilts: [39.0, 70.5, 78.0].map { $0 * .pi / 180 })

    static func makeRotation(yaw h: Double, pitch p: Double) -> simd_double3x3 {
        let right = SIMD3(cos(h), 0, -sin(h))
        let down = SIMD3(sin(h) * sin(p), cos(p), cos(h) * sin(p))
        let forward = SIMD3(sin(h) * cos(p), -sin(p), cos(h) * cos(p))
        return simd_double3x3(columns: (right, down, forward))
    }

    /// Analytic Ry(yaw) Rx(pitch) quaternion, normalized and canonicalized in WXYZ order.
    static func analyticQuaternion(yaw h: Double, pitch p: Double) -> simd_quatd {
        let q = simd_quatd(
            ix: cos(h / 2) * sin(p / 2),
            iy: sin(h / 2) * cos(p / 2),
            iz: -sin(h / 2) * sin(p / 2),
            r: cos(h / 2) * cos(p / 2)
        )
        return canonicalized(q)
    }

    /// Full matrix-to-quaternion branch algorithm. Largest diagonal ties choose 0, then 1, then 2.
    static func quaternion(from r: simd_double3x3) -> simd_quatd {
        // simd matrix subscripting is [column, row]; name entries in row/column form.
        let m00 = r[0, 0], m01 = r[1, 0], m02 = r[2, 0]
        let m10 = r[0, 1], m11 = r[1, 1], m12 = r[2, 1]
        let m20 = r[0, 2], m21 = r[1, 2], m22 = r[2, 2]
        let trace = m00 + m11 + m22
        var w: Double
        var x: Double
        var y: Double
        var z: Double

        if trace > 0 {
            let l = 2 * sqrt(1 + trace)
            w = l / 4
            x = (m21 - m12) / l
            y = (m02 - m20) / l
            z = (m10 - m01) / l
        } else if m00 >= m11 && m00 >= m22 {
            let l = 2 * sqrt(1 + m00 - m11 - m22)
            w = (m21 - m12) / l
            x = l / 4
            y = (m01 + m10) / l
            z = (m02 + m20) / l
        } else if m11 >= m22 {
            let l = 2 * sqrt(1 + m11 - m00 - m22)
            w = (m02 - m20) / l
            x = (m01 + m10) / l
            y = l / 4
            z = (m12 + m21) / l
        } else {
            let l = 2 * sqrt(1 + m22 - m00 - m11)
            w = (m10 - m01) / l
            x = (m02 + m20) / l
            y = (m12 + m21) / l
            z = l / 4
        }
        return canonicalized(simd_quatd(ix: x, iy: y, iz: z, r: w))
    }

    static func canonicalized(_ q: simd_quatd) -> simd_quatd {
        // simd_quat's `vector` is the complete (x,y,z,w) SIMD4, not its imaginary part.
        let n = simd_length(q.vector)
        guard n.isFinite, n > 0, q.real.isFinite else { return simd_quatd(ix: 0, iy: 0, iz: 0, r: 1) }
        let inv = 1.0 / n
        var w = q.real * inv
        var x = q.imag.x * inv
        var y = q.imag.y * inv
        var z = q.imag.z * inv
        let ordered = [w, x, y, z]
        if let first = ordered.first(where: { $0 != 0 }), first < 0 {
            w = -w; x = -x; y = -y; z = -z
        }
        return simd_quatd(ix: x, iy: y, iz: z, r: w)
    }

    private static func makeViews(_ preset: ERP180RigPreset, tilts: [Double]) -> [ERP180RigView] {
        (0...(6 * tilts.count)).map { index in
            let yaw: Double
            let pitch: Double
            if index == 0 {
                yaw = 0
                pitch = 0
            } else {
                let ring = (index - 1) / 6
                let m = (index - 1) % 6
                let beta = tilts[ring]
                let psi = Double(2 * m + ring % 2) * Double.pi / 6
                let forward = SIMD3(sin(beta) * cos(psi), sin(beta) * sin(psi), cos(beta))
                yaw = atan2(forward.x, forward.z)
                pitch = -asin(min(1, max(-1, forward.y)))
            }

            let rotation = makeRotation(yaw: yaw, pitch: pitch)
            let right = rotation.columns.0
            let down = rotation.columns.1
            let forward = rotation.columns.2
            return ERP180RigView(
                preset: preset, index: index,
                yawRadians: yaw,
                pitchRadians: pitch,
                forward: forward,
                right: right,
                down: down,
                rotation: rotation,
                quaternion: analyticQuaternion(yaw: yaw, pitch: pitch)
            )
        }
    }
}

nonisolated struct ERP180Pixel: Equatable {
    let u: Double
    let v: Double
}

/// Converts integer ERP array indices to a world ray. Pixel centers are at `index + 0.5`.
nonisolated func erpPixelToWorldRay(u: Int, v: Int, width: Int, height: Int) -> SIMD3<Double> {
    let phi = Double.pi * ((Double(u) + 0.5) / Double(width) - 0.5)
    let theta = Double.pi * (0.5 - (Double(v) + 0.5) / Double(height))
    return SIMD3(cos(theta) * sin(phi), -sin(theta), cos(theta) * cos(phi))
}

/// Inverts a front-hemisphere ray into continuous ERP array-index coordinates.
nonisolated func worldRayToERPPixel(_ ray: SIMD3<Double>, width: Int, height: Int) -> ERP180Pixel {
    let phi = (ray.x == 0 && ray.z == 0) ? 0 : atan2(ray.x, ray.z)
    let theta = atan2(-ray.y, hypot(ray.x, ray.z))
    return ERP180Pixel(
        u: Double(width) * (phi / Double.pi + 0.5) - 0.5,
        v: Double(height) * (0.5 - theta / Double.pi) - 0.5
    )
}
