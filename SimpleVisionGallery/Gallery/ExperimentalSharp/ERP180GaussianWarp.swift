import Foundation
import simd

/// Applies a smooth radial log-depth warp to a Gaussian in its crop's view space.
/// The covariance is transformed as a full 3x3 matrix and then factored back into
/// positive principal scales and a right-handed rotation.
nonisolated enum ERP180GaussianWarp {
    static let defaultFarShellRadius = 80.0
    private static let farShellStart = 58.0
    private static let maximumCovarianceScale = 64.0

    /// Maps radii smoothly toward the far shell. Values below 58 m are unchanged,
    /// and larger values approach the requested radius asymptotically.
    static func compressedRadius(_ radius: Double, farShellRadius: Double = defaultFarShellRadius) -> Double {
        guard radius.isFinite, radius > 0, farShellRadius > farShellStart else { return radius }
        guard radius > farShellStart else { return radius }
        let width = farShellRadius - farShellStart
        let mapped = farShellStart + width * (1 - exp(-(radius - farShellStart) / width))
        return min(farShellRadius, mapped)
    }

    /// `gradient` is the derivative of log-depth warp g with respect to local x/y/z.
    static func apply(_ gaussian: ERP180LocalGaussian, logScale: Double,
                      gradient: SIMD3<Double>, farShellRadius: Double = defaultFarShellRadius) -> ERP180LocalGaussian? {
        guard logScale.isFinite, gradient.x.isFinite, gradient.y.isFinite, gradient.z.isFinite,
              gaussian.x.isFinite, gaussian.y.isFinite, gaussian.z.isFinite else { return nil }
        let lowerLogScale = ERP180Spec.scaleBounds.lowerBound
        let upperLogScale = ERP180Spec.scaleBounds.upperBound
        let logScaleClamped = min(upperLogScale, max(lowerLogScale, logScale))
        let effectiveGradient = logScale == logScaleClamped ? gradient : SIMD3<Double>(repeating: 0)
        let factor = exp(logScaleClamped)
        let p = SIMD3(Double(gaussian.x), Double(gaussian.y), Double(gaussian.z))
        let warpedPosition = factor * p
        if effectiveGradient == .zero {
            let radius = simd_length(warpedPosition)
            let shellScale = radius > 0 && radius.isFinite
                ? compressedRadius(radius, farShellRadius: farShellRadius) / radius : 1
            let position = warpedPosition * shellScale
            let scaleFactorLog = logScaleClamped + log(shellScale)
            let maximumLogScale = log(maximumCovarianceScale)
            let outputLogs = SIMD3(
                min(maximumLogScale, Double(gaussian.scale0) + scaleFactorLog),
                min(maximumLogScale, Double(gaussian.scale1) + scaleFactorLog),
                min(maximumLogScale, Double(gaussian.scale2) + scaleFactorLog))
            let q = gaussian.localQuaternion.normalized
            return ERP180LocalGaussian(
                x: Float(position.x), y: Float(position.y), z: Float(position.z),
                fDC0: gaussian.fDC0, fDC1: gaussian.fDC1, fDC2: gaussian.fDC2,
                opacityLogit: gaussian.opacityLogit,
                scale0: Float(outputLogs.x), scale1: Float(outputLogs.y), scale2: Float(outputLogs.z),
                rotW: Float(q.real), rotX: Float(q.imag.x), rotY: Float(q.imag.y), rotZ: Float(q.imag.z))
        }
        var jacobian = simd_double3x3(diagonal: SIMD3(repeating: 1))
        for row in 0..<3 {
            for column in 0..<3 {
                jacobian[column][row] += p[row] * effectiveGradient[column]
            }
        }
        jacobian *= factor

        let q = gaussian.localQuaternion.normalized
        let rotation = simd_double3x3(q)
        let scales = SIMD3(exp(Double(gaussian.scale0)), exp(Double(gaussian.scale1)), exp(Double(gaussian.scale2)))
        guard scales.x.isFinite, scales.y.isFinite, scales.z.isFinite,
              scales.min() > 0 else { return nil }
        let factorMatrix = jacobian * rotation * simd_double3x3(diagonal: scales)
        let covariance = factorMatrix * factorMatrix.transpose
        guard finite(covariance) else { return nil }

        guard let (eigenvalues, basis) = symmetricEigen(covariance) else { return nil }
        var eigenvectors = basis
        for index in 0..<3 {
            guard eigenvalues[index].isFinite, eigenvalues[index] > 1e-20 else { return nil }
        }
        if simd_determinant(eigenvectors) < 0 { eigenvectors.columns.2 *= -1 }
        let newScales = SIMD3(sqrt(eigenvalues.x), sqrt(eigenvalues.y), sqrt(eigenvalues.z))
        let newQuaternion = simd_quatd(eigenvectors).normalized

        var outputPosition = warpedPosition
        let radius = simd_length(outputPosition)
        var shellScale = 1.0
        if radius.isFinite, radius > 0 {
            let compressed = compressedRadius(radius, farShellRadius: farShellRadius)
            shellScale = compressed / radius
            outputPosition *= shellScale
        }
        var finalScales = newScales * shellScale
        finalScales = SIMD3(min(maximumCovarianceScale, finalScales.x),
                            min(maximumCovarianceScale, finalScales.y),
                            min(maximumCovarianceScale, finalScales.z))
        guard outputPosition.x.isFinite, outputPosition.y.isFinite, outputPosition.z.isFinite,
              finalScales.x.isFinite, finalScales.y.isFinite, finalScales.z.isFinite,
              finalScales.min() > 0 else { return nil }
        return ERP180LocalGaussian(
            x: Float(outputPosition.x), y: Float(outputPosition.y), z: Float(outputPosition.z),
            fDC0: gaussian.fDC0, fDC1: gaussian.fDC1, fDC2: gaussian.fDC2,
            opacityLogit: gaussian.opacityLogit,
            scale0: Float(log(finalScales.x)), scale1: Float(log(finalScales.y)), scale2: Float(log(finalScales.z)),
            rotW: Float(newQuaternion.real), rotX: Float(newQuaternion.imag.x),
            rotY: Float(newQuaternion.imag.y), rotZ: Float(newQuaternion.imag.z))
    }

    private static func finite(_ matrix: simd_double3x3) -> Bool {
        for column in 0..<3 { for row in 0..<3 where !matrix[column][row].isFinite { return false } }
        return true
    }

    /// Jacobi diagonalization of a symmetric positive semidefinite 3x3 matrix.
    private static func symmetricEigen(_ input: simd_double3x3) -> (SIMD3<Double>, simd_double3x3)? {
        var a = input
        for row in 0..<3 {
            for column in (row + 1)..<3 {
                let value = 0.5 * (input[column, row] + input[row, column])
                a[column, row] = value
                a[row, column] = value
            }
        }
        var v = simd_double3x3(diagonal: SIMD3(repeating: 1))
        for _ in 0..<32 {
            var p = 0, q = 1
            if abs(a[2, 0]) > abs(a[1, 0]) { p = 0; q = 2 }
            if abs(a[2, 1]) > abs(a[q, p]) { p = 1; q = 2 }
            let scale = max(abs(a[0, 0]), max(abs(a[1, 1]), abs(a[2, 2])))
            let apq = a[q, p]
            if abs(apq) <= max(Double.leastNormalMagnitude, 1e-13 * scale) { break }
            let tau = (a[q, q] - a[p, p]) / (2 * apq)
            let t = (tau >= 0 ? 1.0 : -1.0) / (abs(tau) + sqrt(1 + tau * tau))
            let c = 1 / sqrt(1 + t * t), s = t * c
            let app = a[p, p], aqq = a[q, q]
            a[p, p] = app - t * apq
            a[q, q] = aqq + t * apq
            a[q, p] = 0; a[p, q] = 0
            for k in 0..<3 where k != p && k != q {
                let akp = a[p, k], akq = a[q, k]
                a[p, k] = c * akp - s * akq; a[k, p] = a[p, k]
                a[q, k] = s * akp + c * akq; a[k, q] = a[q, k]
            }
            for k in 0..<3 {
                let vkp = v[p, k], vkq = v[q, k]
                v[p, k] = c * vkp - s * vkq
                v[q, k] = s * vkp + c * vkq
            }
        }
        let values = SIMD3(a[0, 0], a[1, 1], a[2, 2])
        let vectors = v
        guard values.x.isFinite, values.y.isFinite, values.z.isFinite else { return nil }
        return (values, vectors)
    }
}
