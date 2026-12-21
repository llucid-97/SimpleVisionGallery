import CoreGraphics
import Darwin
import Foundation
import simd
import Synchronization

@inline(__always) func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError("FAIL: \(message)") }
}

func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-10) -> Bool {
    abs(a - b) <= tolerance
}

func matrix(_ q: simd_quatd) -> simd_double3x3 {
    let w=q.real, x=q.imag.x, y=q.imag.y, z=q.imag.z
    return simd_double3x3(columns: (
        SIMD3(1-2*(y*y+z*z), 2*(x*y+w*z), 2*(x*z-w*y)),
        SIMD3(2*(x*y-w*z), 1-2*(x*x+z*z), 2*(y*z+w*x)),
        SIMD3(2*(x*z+w*y), 2*(y*z-w*x), 1-2*(x*x+y*y))))
}

func quaternion(_ r: simd_double3x3) -> simd_quatd {
    // Independent trace/diagonal conversion, used to check multiplication order.
    let m00=r[0,0],m11=r[1,1],m22=r[2,2],tr=m00+m11+m22
    if tr > 0 {
        let s=sqrt(tr+1)*2
        return simd_quatd(ix:(r[2,1]-r[1,2])/s,iy:(r[0,2]-r[2,0])/s,iz:(r[1,0]-r[0,1])/s,r:s/4)
    }
    return ERP180Rig.quaternion(from:r)
}

func ray(phi: Double, theta: Double) -> SIMD3<Double> {
    SIMD3(cos(theta)*sin(phi), -sin(theta), cos(theta)*cos(phi))
}

func eligible(_ d: SIMD3<Double>, _ r: simd_double3x3, tangent: Double = 1) -> Bool {
    let c=r.transpose*d
    return c.z > 0 && max(abs(c.x/c.z),abs(c.y/c.z)) <= tangent + 1e-12
}

func readFloats(_ data: Data, at offset: Int) -> [Float] {
    (0..<14).map { i in
        // Read little-endian explicitly, independent of host endianness.
        let bytes=Array(data[offset+i*4..<offset+i*4+4])
        let little=UInt32(bytes[0]) | UInt32(bytes[1])<<8 | UInt32(bytes[2])<<16 | UInt32(bytes[3])<<24
        return Float(bitPattern: little)
    }
}

func runMathGroups() {
    // 1. Signs and ERP array-index convention.
    let c=erpPixelToWorldRay(u:767,v:767,width:1536,height:1536)
    check(c.z > 0 && abs(c.x)<0.002 && abs(c.y)<0.002,"ERP center points +z")
    let left=worldRayToERPPixel(SIMD3(-1.0,0,0),width:100,height:50)
    let right=worldRayToERPPixel(SIMD3(1.0,0,0),width:100,height:50)
    check(near(left.u,-0.5) && near(right.u,99.5),"ERP edges preserve non-wrapped direction")
    let pole=worldRayToERPPixel(SIMD3(0,-1,0),width:100,height:50)
    check(near(pole.u,49.5) && near(pole.v,-0.5),"exact pole inverse chooses phi zero")
    check(near(erpPixelToWorldRay(u:49,v:24,width:100,height:50).z,1,0.02),"ERP center sample")
    check(erpPixelToWorldRay(u:49,v:10,width:100,height:50).y < 0,"upper image has negative y")
    check(ray(phi:-.pi/2,theta:0).x == -1 && ray(phi:.pi/2,theta:0).x == 1,"left/right equator edges map to -x/+x")
    check(ray(phi:0,theta:.pi/2).y == -1 && ray(phi:0,theta:-.pi/2).y == 1,"top/bottom poles map to -y/+y")
    check(near(ERP180Rig.defaultSevenView[1].forward.x,sqrt(3)/2) && near(ERP180Rig.defaultSevenView[1].forward.z,0.5),"crop 1 looks right")
    print("PASS invariant 1: signs")

    // 2. Exact rig, active rotations, analytic and matrix quaternion branches.
    for v in ERP180Rig.defaultSevenView {
        let r=v.rotation
        let identity=r.transpose*r
        for row in 0..<3 { for col in 0..<3 { check(near(identity[row,col],row==col ? 1:0),"RᵀR view \(v.index)") } }
        check(near(simd_determinant(r),1),"det(R)=+1")
        check(simd_length(simd_cross(v.right,v.down)-v.forward)<1e-10,"right cross down")
        check(simd_length(r*SIMD3(0,0,1)-v.forward)<1e-10,"R forward")
        check(simd_length(matrix(v.quaternion).columns.0-r.columns.0)<1e-10,"analytic quaternion parity")
        let matrixQ=ERP180Rig.quaternion(from:r)
        check(abs(v.quaternion.real-matrixQ.real)<1e-10 && simd_length(v.quaternion.vector-matrixQ.vector)<1e-10,"matrix quaternion parity")
    }
    let up=ERP180Rig.makeRotation(yaw:0,pitch:.pi/2)*SIMD3(0,0,1)
    check(simd_length(up-SIMD3(0,-1,0))<1e-10,"positive pitch sends +z to -y")
    let yaw=ERP180Rig.makeRotation(yaw:.pi/2,pitch:0)*SIMD3(0,0,1)
    check(simd_length(yaw-SIMD3(1,0,0))<1e-10,"positive yaw sends +z to +x")
    let yawQ=ERP180Rig.analyticQuaternion(yaw:.pi/2,pitch:0)
    check(near(yawQ.real,sqrt(0.5)) && near(yawQ.imag.x,0) && near(yawQ.imag.y,sqrt(0.5)) && near(yawQ.imag.z,0),"q_yaw90 WXYZ")
    print("PASS invariant 2: rig")

    // 3. Closed-hemisphere coverage at <=0.5 degree angular steps and five-view holes.
    let step=Double.pi/360
    var n=0
    for theta in stride(from:-Double.pi/2,through:Double.pi/2,by:step) {
        for phi in stride(from:-Double.pi/2,through:Double.pi/2,by:step) {
            let d=ray(phi:phi,theta:theta)
            let candidates=ERP180Rig.defaultSevenView.filter{eligible(d,$0.rotation)}
            check(!candidates.isEmpty,"seven-view coverage at \(phi),\(theta)")
            let nearest=ERP180Rig.defaultSevenView.map{acos(max(-1,min(1,simd_dot(d,$0.forward))))}.min()!
            check(nearest <= 41.409623 * .pi/180 + 1e-12,"nearest-axis coverage bound")
            n += 1
        }
    }
    for theta in [-Double.pi/2,-Double.pi/4,Double.pi/4,Double.pi/2] { for phi in [-Double.pi/2,Double.pi/2] { check(!ERP180Rig.defaultSevenView.filter{eligible(ray(phi:phi,theta:theta),$0.rotation)}.isEmpty,"rim and poles") } }
    let diagonal=SIMD3(1,-1,0)/sqrt(2.0)
    let fiveAxes:[SIMD3<Double>] = [SIMD3(0,0,1),SIMD3(sqrt(0.5),0,sqrt(0.5)),SIMD3(-sqrt(0.5),0,sqrt(0.5)),SIMD3(0,sqrt(0.5),sqrt(0.5)),SIMD3(0,-sqrt(0.5),sqrt(0.5))]
    for fov in [90.0,100.0] {
        let t=tan(fov * .pi / 360)
        let covered=fiveAxes.contains { axis in
            let h=atan2(axis.x,axis.z), p=atan2(-axis.y,hypot(axis.x,axis.z))
            return eligible(diagonal,ERP180Rig.makeRotation(yaw:h,pitch:p),tangent:t)
        }
        check(!covered,"five-view diagonal gap at \(fov) degrees")
    }
    check(n > 100_000,"coverage sweep sampled closed hemisphere")
    print("PASS invariant 3: coverage sweep (\(n) rays)")

    // 4. Crop/ERP/crop round-trip plus inverse similarity transform.
    for v in ERP180Rig.defaultSevenView {
        for (u,pixV) in [(120.25,230.75),(768.0,768.0),(1300.5,1400.25)] {
            let local=SIMD3((u+0.5-768)/768,(pixV+0.5-768)/768,1)
            let d=simd_normalize(v.rotation*simd_normalize(local))
            if d.z <= 0 { continue }
            let erp=worldRayToERPPixel(d,width:2048,height:1024)
            let d2=erpPixelToWorldRay(u:0,v:0,width:1,height:1) // replaced below by continuous angular reconstruction
            _=d2
            let phi=Double.pi*((erp.u+0.5)/2048-0.5), theta=Double.pi*(0.5-(erp.v+0.5)/1024)
            let dBack=ray(phi:phi,theta:theta)
            let lc=v.rotation.transpose*dBack
            let recovered=SIMD2(768*lc.x/lc.z+768-0.5,768*lc.y/lc.z+768-0.5)
            check(simd_length(recovered-SIMD2(u,pixV)) < 1e-6,"crop -> ERP -> crop <1e-6 px")
            let a=0.73, mu=simd_normalize(local)*2.4*a
            let world=v.rotation*mu
            let inverse=v.rotation.transpose*world/a
            check(simd_length(inverse-simd_normalize(local)*2.4)<1e-10,"inverse mean transform")
        }
    }
    print("PASS invariant 4: round trip")

    // 5. Nonidentity local orientation, unequal covariance axes, scales and signs.
    let qLocal=simd_quatd(ix:0.2,iy:-0.3,iz:0.1,r:sqrt(0.86)).normalized
    let sigmas=SIMD3(0.01,0.02,0.04)
    func covariance(_ r:simd_double3x3,_ s:SIMD3<Double>)->simd_double3x3 {
        r*simd_double3x3(diagonal:SIMD3(s.x*s.x,s.y*s.y,s.z*s.z))*r.transpose
    }
    for v in ERP180Rig.defaultSevenView { for a in [0.5,1.0,2.0] {
        let qWorld=(v.quaternion*qLocal).normalized
        let actual=covariance(matrix(qWorld),sigmas*a)
        let expected=a*a*v.rotation*covariance(matrix(qLocal),sigmas)*v.rotation.transpose
        func frobenius(_ m:simd_double3x3)->Double { sqrt((0..<3).reduce(0.0){s,c in s+(0..<3).reduce(0.0){$0+m[$1,c]*m[$1,c]}}) }
        check(frobenius(actual-expected)/max(frobenius(expected),1e-12) <= 1e-5,"covariance identity view \(v.index) scale \(a)")
        let local=ERP180LocalGaussian(x:0,y:0,z:1,fDC0:0,fDC1:0,fDC2:0,opacityLogit:0,
                scale0:Float(log(sigmas.x)),scale1:Float(log(sigmas.y)),scale2:Float(log(sigmas.z)),
                rotW:Float(qLocal.real),rotX:Float(qLocal.imag.x),rotY:Float(qLocal.imag.y),rotZ:Float(qLocal.imag.z))
        let transformed=ERP180GaussianMerger.transform(local,crop:v.index,scale:a)!
        let tq=simd_quatd(real:Double(transformed.rotW),imag:SIMD3(Double(transformed.rotX),Double(transformed.rotY),Double(transformed.rotZ)))
        let localQ=local.localQuaternion.normalized
        let localSigma=SIMD3(exp(Double(local.scale0)),exp(Double(local.scale1)),exp(Double(local.scale2)))
        let worldSigma=SIMD3(exp(Double(transformed.scale0)),exp(Double(transformed.scale1)),exp(Double(transformed.scale2)))
        let transformActual=covariance(matrix(tq),worldSigma)
        let transformExpected=a*a*v.rotation*covariance(matrix(localQ),localSigma)*v.rotation.transpose
        check(frobenius(transformActual-transformExpected)/max(frobenius(transformExpected),1e-12)<=1e-5,"production transform covariance")
        let negLocal=ERP180LocalGaussian(x:0,y:0,z:1,fDC0:0,fDC1:0,fDC2:0,opacityLogit:0,
                scale0:Float(log(sigmas.x)),scale1:Float(log(sigmas.y)),scale2:Float(log(sigmas.z)),
                rotW:Float(-qLocal.real),rotX:Float(-qLocal.imag.x),rotY:Float(-qLocal.imag.y),rotZ:Float(-qLocal.imag.z))
        let negTransform=ERP180GaussianMerger.transform(negLocal,crop:v.index,scale:a)!
        check(negTransform.rotW==transformed.rotW && negTransform.rotX==transformed.rotX && negTransform.rotY==transformed.rotY && negTransform.rotZ==transformed.rotZ,"local q/-q canonical output")
        let negCrop=ERP180Rig.canonicalized(simd_quatd(ix:-v.quaternion.imag.x,iy:-v.quaternion.imag.y,iz:-v.quaternion.imag.z,r:-v.quaternion.real))
        let qNegCrop=(negCrop*localQ).normalized
        check(abs(abs(simd_dot(qWorld.vector,qNegCrop.vector))-1)<1e-10,"crop q/-q invariance")
    }}
    for q180 in [simd_quatd(ix:1,iy:0,iz:0,r:0),simd_quatd(ix:0,iy:1,iz:0,r:0),simd_quatd(ix:0,iy:0,iz:1,r:0)] {
        check(abs(abs(simd_dot(q180.vector,ERP180Rig.quaternion(from:matrix(q180)).vector))-1)<1e-10,"matrix-to-quaternion 180-degree branches")
    }
    print("PASS invariant 5: covariance and quaternion order")

    // 8. Focal parity: at D=0.5 the unprojection affine map is identity.
    let f=768.0, dFactor=f/1536, A=simd_double3x3(diagonal:SIMD3(1/(2*dFactor),1/(2*dFactor),1))
    check(dFactor==0.5 && simd_length(A.columns.0-SIMD3(1,0,0))<1e-12 && simd_length(A.columns.1-SIMD3(0,1,0))<1e-12,"SHARP unprojection A=I")
    for (x,y) in [(0.2,-0.4),(-0.75,0.25)] { let direct=simd_normalize(SIMD3(x,y,1));check(simd_length(direct-simd_normalize(A*SIMD3(x,y,1)))<1e-12,"direct/unprojected ray parity") }
    let f35=f*sqrt(936.0)/sqrt(2.0*1536.0*1536.0)
    let loaded=f35*sqrt(2.0*1536.0*1536.0)/sqrt(936.0)
    check(abs(loaded-f)/f<1e-12,"SHARP EXIF focal route preserves 768 pixels")
    let loaded18=18.0*sqrt(2.0*1536.0*1536.0)/sqrt(936.0)
    check(abs(loaded18-f)/f>1e-7,"18mm EXIF tag fails square-image focal parity")
    print("PASS invariant 8: focal parity")
}

func runHighPPDRigGroup() {
    check(ERP180RigPreset(rawValue: "high_pp") == nil, "unknown presets are rejected")
    let preset = ERP180RigPreset.highPPD
    let views = preset.views
    check(preset.rawValue == "high_ppd", "high PPD preset name")
    check(preset.viewCount == 19 && views.count == 19, "high PPD has nineteen views")
    check(near(preset.fovRadians, 48 * .pi / 180) && near(preset.t, tan(24 * .pi / 180)), "high PPD FOV and tangent")
    check(near(preset.focalLengthPx, 1536 / (2 * tan(24 * .pi / 180))) && near(preset.focalLengthPx, 1724.956242358438, 1e-9), "high PPD focal length")
    check(near(preset.featherDeltaRadians, 4 * .pi / 180), "high PPD feather width")
    let betaDegrees = [39.0, 70.5, 78.0]
    for ring in 0..<3 {
        for m in 0..<6 {
            let index = 1 + 6 * ring + m
            let psi = (2 * Double(m) + (ring % 2 == 0 ? 0 : 1)) * .pi / 6
            let beta = betaDegrees[ring] * .pi / 180
            let expected = SIMD3(sin(beta) * cos(psi), sin(beta) * sin(psi), cos(beta))
            check(simd_length(views[index].forward - expected) < 1e-10, "high PPD ordered axis \(index)")
            check(near(views[index].yawRadians, atan2(expected.x, expected.z)) && near(views[index].pitchRadians, -asin(expected.y)), "high PPD yaw/pitch \(index)")
        }
    }
    var maps = Array(repeating: [Double?](repeating: nil, count: ERP180GaussianMerger.binCount), count: preset.viewCount)
    let cone = cos(preset.fovRadians / 2)
    for bin in 0..<ERP180GaussianMerger.binCount {
        let d = erpPixelToWorldRay(u: bin % 180, v: bin / 180, width: 180, height: 180)
        for view in views where simd_dot(d, view.forward) >= cone {
            maps[view.index][bin] = log(1 + Double(view.index) / 20)
        }
    }
    let aligned = ERP180GaussianMerger.solveScales(maps, preset: preset)
    check(aligned.edges.count == 42 && aligned.components.count == 1 && !aligned.components[0].solveFailed,
          "19-view cone overlaps connect the Cholesky solve")
    for i in views.indices {
        check(near(aligned.scales[i], 1 / (1 + Double(i) / 20)), "recovered scale for crop \(i)")
    }

    // At azimuth 30 degrees, intersect the first two rings' bisector with the symmetry plane.
    let u = sqrt(3.0) / 2
    let beta = 39 * Double.pi / 180
    let beta2 = 70.5 * Double.pi / 180
    let rho = atan2(cos(beta) - cos(beta2), sin(beta2) - u * sin(beta))
    let tripleRay = SIMD3(u * sin(rho), sin(rho) / 2, cos(rho))
    check(near(acos(simd_dot(views[1].forward, tripleRay)) * 180 / .pi, 22.389159718, 1e-8), "worst triple")
    let tripleBin = ERP180GaussianMerger.directionBin(tripleRay)
    var tripleMaps = Array(repeating: [Double?](repeating: nil, count: ERP180GaussianMerger.binCount), count: preset.viewCount)
    for crop in [1, 2, 7] { tripleMaps[crop][tripleBin] = 0 }
    let ownership = ERP180GaussianMerger.ownership(direction: tripleRay, maps: tripleMaps, preset: preset)
    let live = ownership?.weights.filter { $0 > 0 } ?? []
    check(ownership?.feathered == true && live.count == 3 && live.allSatisfy { near($0, 1.0 / 3, 1e-6) },
          "high PPD limiting three-way feather")

    // A 2° gap gives the second crop half the owner's unnormalized weight.
    let depths = ERP180GaussianMerger.alignedDepthMaps(maps, scales: aligned.scales)
    for (gap, expected) in [(2.0, 1.0 / 3), (4.01, 0.0)] {
        let d = ray(phi: (39 - gap) * .pi / 360, theta: 0)
        let seam = ERP180GaussianMerger.ownership(direction: d, maps: depths, preset: preset)!
        check(seam.feathered == (gap < 4) && near(seam.weights[seam.candidates.firstIndex(of: 1)!], expected),
              "high PPD feather at gap \(gap)")
    }
    check(!ERP180GaussianMerger.validate(gaussian(0.5, 0, 1), crop: 0, preset: preset),
          "reject means beyond the 48-degree crop")

    for view in views {
        let r = view.rotation
        let identity = r.transpose * r
        for row in 0..<3 { for col in 0..<3 { check(near(identity[row,col], row == col ? 1 : 0), "high PPD orthogonality \(view.index)") } }
        check(near(simd_determinant(r), 1) && simd_length(simd_cross(view.right, view.down) - view.forward) < 1e-10, "high PPD proper rotation \(view.index)")
        check(near(abs(simd_dot(ERP180Rig.quaternion(from: r).vector, view.quaternion.vector)), 1), "high PPD quaternion parity \(view.index)")
    }
    let step = Double.pi / 360
    for theta in stride(from: -.pi / 2, through: .pi / 2, by: step) {
        for phi in stride(from: -.pi / 2, through: .pi / 2, by: step) {
            let d = ray(phi: phi, theta: theta)
            check(views.contains { eligible(d, $0.rotation, tangent: preset.t) }, "high PPD crop coverage")
            let nearest = views.map { acos(max(-1, min(1, simd_dot(d, $0.forward)))) }.min()!
            check(nearest <= 22.389160 * .pi / 180 + 1e-9, "high PPD nearest-axis bound")
        }
    }
    print("PASS high_ppd rig, rotation, and closed-hemisphere coverage")
}

func gaussian(_ x: Float, _ y: Float, _ z: Float, _ color: Float = 0, _ opacity: Float = 0, _ scale: Float = -2, _ q: (Float,Float,Float,Float) = (1,0,0,0)) -> ERP180LocalGaussian {
    ERP180LocalGaussian(x:x,y:y,z:z,fDC0:color,fDC1:color,fDC2:color,opacityLogit:opacity,scale0:scale,scale1:scale,scale2:scale,rotW:q.0,rotX:q.1,rotY:q.2,rotZ:q.3)
}

func runWarpChecks() {
    let source = gaussian(0.24, -0.17, 1.3)
    let coefficients = SIMD8<Double>(0.4, 0.12, -0.18, 0.08, 0.03, -0.09, 0, 0)
    let t = ERP180RigPreset.highPPD.t
    let fit = ERP180Alignment.evaluate(coefficients, at: source.mean, tangent: t)
    let warped = ERP180GaussianWarp.apply(source, logScale: fit.value, gradient: fit.gradient)!

    // Use finite differences of the position map as an independent Jacobian.
    func position(_ p: SIMD3<Double>) -> SIMD3<Double> {
        let u = p.x / (p.z * t), v = p.y / (p.z * t)
        let g = 0.4 + 0.12*u - 0.18*v + 0.08*u*v + 0.03*u*u - 0.09*v*v
        return exp(g) * p
    }
    check(simd_distance(position(source.mean), warped.mean) < 1e-6, "quadratic log-depth position")
    var j = matrix_identity_double3x3
    for i in 0..<3 {
        let h = j[i] * 1e-5
        j[i] = (position(source.mean + h) - position(source.mean - h)) / 2e-5
    }
    let expected = exp(-4.0) * (j * j.transpose) // input sigma = exp(-2)
    let r = matrix(warped.localQuaternion.normalized)
    let variances = SIMD3(exp(2 * Double(warped.scale0)), exp(2 * Double(warped.scale1)), exp(2 * Double(warped.scale2)))
    let actual = r * simd_double3x3(diagonal: variances) * r.transpose
    for i in 0..<3 {
        check(simd_distance(actual[i], expected[i]) < 1e-6, "warped covariance column matches finite differences")
    }
    let shell = ERP180GaussianWarp.compressedRadius
    check(shell(58, 80) == 58 && near((shell(58.00001, 80) - 58) / 1e-5, 1, 1e-6),
          "far shell joins the identity with unit slope")
    check(near(ERP180GaussianWarp.compressedRadius(1000), 80), "default far shell approaches 80 m")
    print("PASS quadratic log-depth, covariance Jacobian and smooth radial shell")
}

func runMergeGroups() throws {
    // 6. Scale solve signs, exact weighted order statistics, graph components and clamp.
    check(ERP180GaussianMerger.weightedQuantile([(value:1,weight:1),(value:2,weight:1),(value:2,weight:1),(value:3,weight:1)],p:0.5)==2,"weighted equal values combine")
    check(ERP180GaussianMerger.unweightedQuantile([4,1,3,2],p:0.5)==2,"even median is lower middle")
    check(ERP180GaussianMerger.weightedQuantile([],p:0.5)==nil,"empty quantile")
    var stress:[(value:Double,weight:Double)]=[]
    for i in 0..<257 {
        let value=Double((i*37)%113)/19
        let weight=Double((i%7)+1)/13
        stress.append((value:value,weight:weight))
    }
    let ordered=stress.sorted{$0.value<$1.value}
    let total=ordered.reduce(0.0){$0+$1.weight}
    for p in [0.0,0.25,0.5,0.75,1.0] {
        var sum=0.0, expected:Double?=nil
        for sample in ordered { sum += sample.weight; if sum >= p*total { expected=sample.value;break } }
        check(ERP180GaussianMerger.weightedQuantile(stress,p:p)==expected,"weighted quantile sorted oracle p=\(p)")
    }
    let direction=ray(phi:0.4,theta:0.1)
    let localPoint=direction
    let base=gaussian(Float(localPoint.x),Float(localPoint.y),Float(localPoint.z),0,Float(ERP180LocalGaussian.logit(0.5)))
    let three=Array(repeating:base,count:3)
    let evidence=ERP180GaussianMerger.evidenceMap(for:three,crop:0)
    let bin=ERP180GaussianMerger.directionBin(simd_normalize(base.mean))
    check(evidence[bin] != nil && near(evidence[bin]!,log(simd_length(base.mean)),1e-7),"evidence uses radial range, not axial z")
    check(ERP180GaussianMerger.evidenceMap(for:Array(three.prefix(2)),crop:0)[bin]==nil,"two evidence samples rejected")
    let weak=Array(repeating:gaussian(base.x,base.y,base.z,0,Float(ERP180LocalGaussian.logit(0.04))),count:3)
    check(ERP180GaussianMerger.evidenceMap(for:weak,crop:0)[bin]==nil,"alpha below evidence minimum rejected")
    let tooNear=Array(repeating:gaussian(0,0,0.04,0,0),count:3)
    let tooFar=Array(repeating:gaussian(0,0,1001,0,0),count:3)
    check(ERP180GaussianMerger.evidenceMap(for:tooNear,crop:0).allSatisfy{$0==nil} && ERP180GaussianMerger.evidenceMap(for:tooFar,crop:0).allSatisfy{$0==nil},"radial evidence range limits")
    let spread=[1.0,2.0,3.0].map{gaussian(Float(direction.x*$0),Float(direction.y*$0),Float(direction.z*$0),0,0)}
    check(ERP180GaussianMerger.evidenceMap(for:spread,crop:0)[bin]==nil,"within-bin log-depth IQR rejection")
    check(!ERP180GaussianMerger.validate(gaussian(0,0,1,0,0,-1000),crop:0),"underflowing scale rejected")
    check(!ERP180GaussianMerger.validate(gaussian(0,0,1,0,0,1000),crop:0),"overflowing scale rejected")
    check(!ERP180GaussianMerger.validate(gaussian(0,0,1,0,0,0,(0,0,0,0)),crop:0),"zero quaternion rejected")
    check(!ERP180GaussianMerger.validate(gaussian(.nan,0,1),crop:0),"nonfinite field rejected")
    let malformed=ERP180MergedGaussian(gaussian:gaussian(0,0,1,.infinity),cropID:0,vertexID:0,alpha:1)
    do { _ = try ERP180GaussianMerger.plyData([malformed]); fatalError("PLY must reject float overflow") } catch ERP180MergeError.invalidPLY { } catch { fatalError("unexpected overflow error: \(error)") }
    var maps=Array(repeating:[Double?](repeating:nil,count:ERP180GaussianMerger.binCount),count:7)
    for b in 0..<64 { maps[0][b]=0;maps[1][b]=log(2) }
    let solved=ERP180GaussianMerger.solveScales(maps)
    check(solved.edges.contains{$0.i==0 && $0.j==1 && $0.sharedBins==64},"64-bin edge kept")
    check(near(solved.scales[1],0.5,1e-10),"scale sign crop 1 predicts twice radius => 0.5")
    for b in 0..<64 { maps[1][b]=nil }
    for b in 0..<63 { maps[0][b]=0;maps[1][b]=log(2) }
    check(!ERP180GaussianMerger.solveScales(maps).edges.contains{$0.i==0 && $0.j==1},"63 bins rejected")
    for b in 100..<164 { maps[2][b]=0.4;maps[3][b]=0.4+log(3) }
    let dis=ERP180GaussianMerger.solveScales(maps)
    check(dis.components.contains{$0.unanchored && $0.members == [2,3]},"disconnected component recorded")
    check(near(dis.scales[2],1) && near(dis.scales[3],1.0/3),"disconnected component locally anchored")
    check(!dis.clamped[3] && near(dis.unclampedLogScales[3],-log(3),1e-10),"threefold correction survives")
    for b in 100..<164 { maps[3][b]=0.4+log(30); maps[4][b]=0.4-log(120) }
    let bounded = ERP180GaussianMerger.solveScales(maps)
    check(bounded.clamped[3] && bounded.clamped[4] && near(bounded.scales[3],0.05) && near(bounded.scales[4],100),
          "independent scale clipping at 0.05 and 100")
    let empty=ERP180GaussianMerger.solveScales(Array(repeating:[Double?](repeating:nil,count:ERP180GaussianMerger.binCount),count:7))
    check(empty.scales.allSatisfy{$0==1} && empty.edges.isEmpty,"empty evidence maps")
    print("PASS invariant 6: scale alignment")

    // 7. Direction-only ownership, feather/hard fallback and geometry rejections.
    let emptyMaps=Array(repeating:[Double?](repeating:nil,count:ERP180GaussianMerger.binCount),count:7)
    let center=SIMD3<Double>(0,0,1)
    let unique=ERP180GaussianMerger.ownership(direction:center,maps:emptyMaps)!
    check(unique.owner==0 && unique.weights.reduce(0,+)==1 && unique.weights.filter{$0>0}.count==1,"unique hard owner with missing-bin fallback")
    let bisector=simd_normalize(ERP180Rig.defaultSevenView[0].forward+ERP180Rig.defaultSevenView[1].forward)
    let b=ERP180GaussianMerger.directionBin(bisector)
    var good=emptyMaps
    good[0][b]=0;good[1][b]=0
    let tie=ERP180GaussianMerger.ownership(direction:bisector,maps:good)!
    check(tie.feathered && tie.weights.filter{$0>0}.count==2 && tie.weights.filter{$0>0}.allSatisfy{near($0,0.5,1e-6)},"two-way bisector tie")
    let missing=ERP180GaussianMerger.ownership(direction:bisector,maps:emptyMaps)!
    check(!missing.feathered && missing.owner==0 && missing.weights.filter{$0>0}.count==1,"missing-depth tie uses deterministic hard fallback")
    let tangent=simd_normalize(ERP180Rig.defaultSevenView[1].forward - 0.5*ERP180Rig.defaultSevenView[0].forward)
    var gapParameter=(.pi/3-ERP180Spec.featherDeltaRadians)/2
    func makeGapRay(_ t:Double)->SIMD3<Double> { ERP180Rig.defaultSevenView[0].forward*cos(t)+tangent*sin(t) }
    var gapDirection=makeGapRay(gapParameter)
    // acos(dot) may round the analytic boundary one ulp inward. Walk by a
    // few representable values until the production angle subtraction is >= δ.
    for _ in 0..<32 {
        let g0=acos(simd_dot(gapDirection,ERP180Rig.defaultSevenView[0].forward))
        let g1=acos(simd_dot(gapDirection,ERP180Rig.defaultSevenView[1].forward))
        if g1-g0 >= ERP180Spec.featherDeltaRadians { break }
        gapParameter=gapParameter.nextDown
        gapDirection=makeGapRay(gapParameter)
    }
    let computedGap=acos(simd_dot(gapDirection,ERP180Rig.defaultSevenView[1].forward))-acos(simd_dot(gapDirection,ERP180Rig.defaultSevenView[0].forward))
    check(computedGap >= ERP180Spec.featherDeltaRadians && computedGap-ERP180Spec.featherDeltaRadians < 1e-12,"test direction lies at representable gap=delta boundary")
    var gapMaps=emptyMaps
    let gapBin=ERP180GaussianMerger.directionBin(gapDirection)
    for crop in 0..<7 { gapMaps[crop][gapBin]=0 }
    let atGap=ERP180GaussianMerger.ownership(direction:gapDirection,maps:gapMaps)!
    let gapOne=atGap.candidates.firstIndex(of:0)!, gapTwo=atGap.candidates.firstIndex(of:1)!
    check(near(atGap.weights[gapOne],1,1e-12) && atGap.weights[gapTwo]==0,"gap=delta excludes the second contender")
    let insideParameter=(.pi/3-(ERP180Spec.featherDeltaRadians-1e-4))/2
    let insideDirection=makeGapRay(insideParameter)
    let insideGap=acos(simd_dot(insideDirection,ERP180Rig.defaultSevenView[1].forward))-acos(simd_dot(insideDirection,ERP180Rig.defaultSevenView[0].forward))
    let insideBin=ERP180GaussianMerger.directionBin(insideDirection)
    var insideMaps=emptyMaps
    for crop in 0..<7 { insideMaps[crop][insideBin]=0 }
    let insideOwner=ERP180GaussianMerger.ownership(direction:insideDirection,maps:insideMaps)!
    let insideSecond=insideOwner.candidates.firstIndex(of:1)!
    check(insideGap<ERP180Spec.featherDeltaRadians && insideGap>ERP180Spec.featherDeltaRadians-1e-3 && insideOwner.weights[insideSecond]>0,"just inside delta gives the second contender positive weight (gap=\(insideGap), weights=\(insideOwner.weights))")
    let tripleDirection=simd_normalize(SIMD3(0,2.0/sqrt(13),3.0/sqrt(13)))
    let tripleBin=ERP180GaussianMerger.directionBin(tripleDirection)
    var tripleMaps=emptyMaps
    for crop in [0,2,3] { tripleMaps[crop][tripleBin]=0 }
    let triple=ERP180GaussianMerger.ownership(direction:tripleDirection,maps:tripleMaps)!
    check(triple.feathered && triple.weights.filter{$0>0}.count==3 && triple.weights.filter{$0>0}.allSatisfy{near($0,1.0/3,1e-6)},"three-way tie")
    let hard=ERP180GaussianMerger.ownership(direction:bisector,maps:good,mode:.hard)!
    check(!hard.feathered && hard.weights.filter{$0>0}.count==1,"hard mode")
    good[1][b]=log(1.10)
    check(ERP180GaussianMerger.ownership(direction:bisector,maps:good)!.feathered,"depth disagreement exactly log(1.10) still feathers")
    good[1][b]=log(1.50)
    check(!ERP180GaussianMerger.ownership(direction:bisector,maps:good)!.feathered,"50% depth conflict fallback")
    check(ERP180GaussianMerger.ownership(direction:SIMD3(1,0,0),maps:emptyMaps)==nil,"z=0 rejected")
    let local=gaussian(2,0,1)
    check(!ERP180GaussianMerger.validate(local,crop:0),"outside source crop rejected")
    let back=gaussian(0,0,-1)
    check(!ERP180GaussianMerger.validate(back,crop:0),"nonpositive z rejected")
    let own=ERP180GaussianMerger.ownership(direction:bisector,maps:good)!
    check(own.weights.allSatisfy{$0>=0} && near(own.weights.reduce(0,+),1,1e-6),"weights normalized")
    let centerRingBisector=simd_normalize(ERP180Rig.defaultSevenView[0].forward+ERP180Rig.defaultSevenView[2].forward)
    let local2=ERP180Rig.defaultSevenView[2].rotation.transpose*centerRingBisector
    let duplicateAlpha=Float(ERP180LocalGaussian.logit(0.9))
    let centerRingLocal=ERP180Rig.defaultSevenView[0].rotation.transpose*centerRingBisector
    let duplicateInputs:[[ERP180LocalGaussian]]=[[gaussian(Float(centerRingLocal.x),Float(centerRingLocal.y),Float(centerRingLocal.z),0,duplicateAlpha),
                          gaussian(Float(centerRingLocal.x),Float(centerRingLocal.y),Float(centerRingLocal.z),0,duplicateAlpha),
                          gaussian(Float(centerRingLocal.x),Float(centerRingLocal.y),Float(centerRingLocal.z),0,duplicateAlpha)],
                         [],[gaussian(Float(local2.x),Float(local2.y),Float(local2.z),0,duplicateAlpha),
                             gaussian(Float(local2.x),Float(local2.y),Float(local2.z),0,duplicateAlpha),
                             gaussian(Float(local2.x),Float(local2.y),Float(local2.z),0,duplicateAlpha)]] + Array(repeating:[],count:4)
    let duplicates=try ERP180GaussianMerger.merge(duplicateInputs).records.filter{$0.vertexID==0}
    check(duplicates.count==2 && duplicates.allSatisfy{near($0.alpha,1 - sqrt(0.1),1e-5)},"bisector duplicate opacity is feathered")
    print("PASS ownership duplicate merge")
    print("PASS invariant 7: ownership and rejection")

    // 9. Independent byte parse, explicit WXYZ, little-endian, SH color and opacity.
    let q=simd_quatd(ix:0.1,iy:0.2,iz:0.3,r:sqrt(0.86)).normalized
    let g=gaussian(0.1,0.2,1,0.25,Float(ERP180LocalGaussian.logit(0.73)),Float(log(0.04)),(Float(q.real),Float(q.imag.x),Float(q.imag.y),Float(q.imag.z)))
    let merged=ERP180MergedGaussian(gaussian:g,cropID:0,vertexID:0,alpha:0.73)
    let ply=try ERP180GaussianMerger.plyData([merged])
    let offset=ply.range(of:Data("end_header\n".utf8))!.upperBound
    check(ply.count-offset==56,"PLY vertex stride is 56 bytes")
    let parsed=readFloats(ply,at:offset)
    check(Array(ply[offset..<offset+4]) == [0xcd,0xcc,0xcc,0x3d],"first float is encoded little-endian")
    check(parsed.count==14 && abs(parsed[10]-g.rotW)<1e-7 && abs(parsed[11]-g.rotX)<1e-7 && abs(parsed[12]-g.rotY)<1e-7 && abs(parsed[13]-g.rotZ)<1e-7,"PLY WXYZ order")
    check(abs(parsed[7]-Float(log(0.04)))<1e-7,"scale stores log standard deviation")
    check(abs(ERP180LocalGaussian.sigmoid(Double(parsed[6]))-0.73)<1e-6,"opacity logit round trip")
    check(near((0.5-0.5)/ERP180Spec.shC0,0),"sRGB middle gray maps to zero SH")
    check(abs((1.0-0.5)/ERP180Spec.shC0-1.7724538509)<1e-9,"sRGB white SH value")
    let camera=try JSONSerialization.jsonObject(with:ERP180GaussianMerger.cameraJSON(sourceImage:"Input.ERP.PNG")) as! [String:Any]
    check(camera.count==11 && camera["imageWidth"] as? Int==1536 && camera["imageHeight"] as? Int==1536 && camera["projection"] as? String=="immersive180" && camera["sourceImage"] as? String=="Input.ERP.PNG" && camera["metricScale"] as? Bool==true,"camera sidecar exact fields")
    check(camera["fx"] as? Double==768 && camera["fy"] as? Double==768 && camera["cx"] as? Double==768 && camera["cy"] as? Double==768 && camera["horizontalFovDegrees"] as? Int==180 && camera["verticalFovDegrees"] as? Int==180,"camera nominal intrinsics/FOV")
    print("PASS invariant 9: PLY bytes and color")

    // Device cap ranks by pre-feather alpha, then restores crop and source-vertex order.
    let capInputs:[[ERP180LocalGaussian]]=[[gaussian(0,0,1,0,Float(ERP180LocalGaussian.logit(0.7))),gaussian(0,0,1,0,Float(ERP180LocalGaussian.logit(0.9))),gaussian(0,0,1,0,Float(ERP180LocalGaussian.logit(0.8)))]] + Array(repeating:[],count:6)
    let capped=try ERP180GaussianMerger.merge(capInputs,maxSplats:2).records
    print("PASS maxSplats in-memory merge")
    check(capped.count==2 && capped.map{$0.vertexID} == [1,2],"maxSplats ranks alpha then restores vertex order")
    check(capped.allSatisfy{$0.cropID==0},"maxSplats crop identity")
    print("PASS optional invariant: deterministic maxSplats cap")
    let alphaInputs:[[ERP180LocalGaussian]]=[[gaussian(0,0,1,0,Float(ERP180LocalGaussian.logit(0.9))),
          gaussian(0,0,1,0,Float(ERP180LocalGaussian.logit(0.9))),
          gaussian(0,0,1,0,Float(ERP180LocalGaussian.logit(0.9))),
          gaussian(0,0,1,0,Float(ERP180LocalGaussian.logit(0.0039)))]] + Array(repeating:[],count:6)
    let alphaMerge=try ERP180GaussianMerger.merge(alphaInputs)
    print("PASS final alpha merge")
    check(alphaMerge.records.count==3 && alphaMerge.diagnostics.rejectedAlpha==1,"final alpha below 1/255 is pruned")

    let capRoot=FileManager.default.temporaryDirectory.appendingPathComponent("erp180-cap-\(UUID().uuidString)",isDirectory:true)
    try FileManager.default.createDirectory(at:capRoot,withIntermediateDirectories:true)
    try Data().write(to:capRoot.appendingPathComponent(".delete"))
    defer { try? FileManager.default.removeItem(at:capRoot) }
    // This interior splat has alpha 0.7. The 0.9 seam splats feather to about 0.684,
    // so a cap must keep them ahead of the brighter rendered interior.
    var seamInputs = duplicateInputs
    seamInputs[0] = [gaussian(0, 0, 1, 0, Float(ERP180LocalGaussian.logit(0.7)))] + seamInputs[0]
    let seamCap = try ERP180GaussianMerger.merge(seamInputs, maxSplats: 4).records
    check(seamCap.map(\.cropID) == [0, 0, 0, 2] && seamCap.map(\.vertexID) == [1, 2, 3, 0],
          "pre-feather cap keeps seam splats and uses crop/vertex ties")
    check(seamCap.allSatisfy { near($0.alpha, 1 - sqrt(0.1), 1e-5) }, "cap preserves feathered output opacity")
    let seamSpool = try ERP180GaussianSpool(in: capRoot)
    for (crop, records) in seamInputs.enumerated() { try seamSpool.append(cropID: crop, records: records) }
    let seamURL = capRoot.appendingPathComponent("seam.ply")
    _ = try seamSpool.finish(toPLYURL: seamURL, sourceImage: "source.png", maxSplats: 4)
    let seamPLY = try Data(contentsOf: seamURL)
    let expectedSeamPLY = try ERP180GaussianMerger.plyData(seamCap)
    check(seamPLY == expectedSeamPLY, "streamed cap matches pre-feather ranked PLY")

    let spool=try ERP180GaussianSpool()
    let tiedAlpha=Float(ERP180LocalGaussian.logit(0.8))
    try spool.append(cropID:0,records:[gaussian(0.01,0,1,0,tiedAlpha),gaussian(0.02,0,1,0,tiedAlpha)])
    try spool.append(cropID:1,records:[gaussian(0,0,1,0.25,tiedAlpha),gaussian(0,0,1,0.5,tiedAlpha)])
    for crop in 2..<7 { try spool.append(cropID:crop,records:[]) }
    let streamedURL=capRoot.appendingPathComponent("capped.ply")
    try Data().write(to:streamedURL)
    _=try spool.finish(toPLYURL:streamedURL,sourceImage:"source.png",maxSplats:3)
    print("PASS streaming cap merge")
    let streamBytes=try Data(contentsOf:streamedURL)
    let streamOffset=streamBytes.range(of:Data("end_header\n".utf8))!.upperBound
    func streamX(_ index:Int)->Float {
        let i=streamOffset+index*56
        let b=Array(streamBytes[i..<i+4])
        return Float(bitPattern:UInt32(b[0])|UInt32(b[1])<<8|UInt32(b[2])<<16|UInt32(b[3])<<24)
    }
    func streamColor(_ index:Int)->Float {
        let i=streamOffset+index*56+12
        let b=Array(streamBytes[i..<i+4])
        return Float(bitPattern:UInt32(b[0])|UInt32(b[1])<<8|UInt32(b[2])<<16|UInt32(b[3])<<24)
    }
    check(streamBytes.count-streamOffset==3*56,"streaming cap writes exact bounded output")
    check(abs(streamX(0)-0.01)<1e-7 && abs(streamX(1)-0.02)<1e-7 && abs(streamX(2)-Float(sqrt(3)/2))<1e-6,
          "stream cap restores crop/vertex order after ranking: [\(streamX(0)), \(streamX(1)), \(streamX(2))]")
    check(streamColor(0)==0 && streamColor(1)==0 && streamColor(2)==0.25,"stream cap tie retains crop 1 original vertex 0")
    print("PASS optional invariant: streaming top-M tie order")
}

func makeRGBAImage(_ rgba:[UInt8], width:Int, height:Int) -> CGImage {
    let data=Data(rgba) as CFData
    let provider=CGDataProvider(data:data)!
    return CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,
                   space:CGColorSpace(name:CGColorSpace.sRGB)!,
                   bitmapInfo:CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue:CGImageAlphaInfo.last.rawValue)),provider:provider,
                   decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
}

/// Small independent implementation of the §4.1 sampling equations for one
/// crop pixel. It intentionally avoids ERP180CropResampler and its ray helpers.
func referenceCropPixel(_ source:ERP180PreparedImage, view:ERP180RigView, u:Int, v:Int)->[UInt8] {
    let px=Double(u), py=Double(v)
    let f = view.preset == .standard ? 768.0 : 1724.956242358438
    let ax=(px+0.5-768.0)/f, by=(py+0.5-768.0)/f
    let n=sqrt(ax*ax+by*by+1)
    let d=view.rotation*SIMD3(ax/n,by/n,1/n)
    let phi=atan2(d.x,abs(d.z))
    let theta=atan2(-d.y,sqrt(d.x*d.x+d.z*d.z))
    var x=Double(source.width)*(phi/Double.pi+0.5)-0.5
    var y=Double(source.height)*(0.5-theta/Double.pi)-0.5
    x=max(0,min(Double(source.width-1),x));y=max(0,min(Double(source.height-1),y))
    let x0=Int(floor(x)),y0=Int(floor(y)),x1=min(source.width-1,x0+1),y1=min(source.height-1,y0+1)
    let tx=x-Double(x0),ty=y-Double(y0)
    var output=[UInt8]()
    for channel in 0..<3 {
        let p00=Double(source.rgb8[(y0*source.width+x0)*3+channel])
        let p10=Double(source.rgb8[(y0*source.width+x1)*3+channel])
        let p01=Double(source.rgb8[(y1*source.width+x0)*3+channel])
        let p11=Double(source.rgb8[(y1*source.width+x1)*3+channel])
        let value=(1-tx)*(1-ty)*p00+tx*(1-ty)*p10+(1-tx)*ty*p01+tx*ty*p11
        output.append(UInt8(max(0,min(255,floor(value+0.5)))) )
    }
    return output
}

func runResamplerGroup() throws {
    // Distinct top/bottom rows expose vertical flips; half alpha must composite
    // over exact sRGB 0.5 before any sampling.
    let image=makeRGBAImage([
        255,0,0,255, 0,0,0,0,
        0,0,255,255, 0,255,0,128
    ],width:2,height:2)
    let prepared=try ERP180PreparedImage.prepare(image)
    check(Array(prepared.rgb8[0..<3]) == [255,0,0],"ERP source top row orientation: \(Array(prepared.rgb8[0..<3]))")
    check(Array(prepared.rgb8[6..<9]) == [0,0,255],"ERP source bottom row orientation: \(Array(prepared.rgb8[6..<9]))")
    check(Array(prepared.rgb8[3..<6]) == [128,128,128],"transparent input composites over gray")
    check(prepared.rgb8[10] == 192,"half-alpha green composite quantized over gray")
    let center=try ERP180CropResampler.resample(prepared:prepared,view:ERP180Rig.defaultSevenView[0])
    let top=(0*1536+768)*3, bottom=(1535*1536+768)*3
    let topSample=Array(center.rgb8[top..<top+3]), bottomSample=Array(center.rgb8[bottom..<bottom+3])
    check(topSample == referenceCropPixel(prepared,view:ERP180Rig.defaultSevenView[0],u:768,v:0),"top crop orientation and bilinear oracle")
    check(bottomSample == referenceCropPixel(prepared,view:ERP180Rig.defaultSevenView[0],u:768,v:1535),"bottom crop orientation and bilinear oracle")
    let centerSample=(768*1536+768)*3
    check(Array(center.rgb8[centerSample..<centerSample+3]) == referenceCropPixel(prepared,view:ERP180Rig.defaultSevenView[0],u:768,v:768),"bilinear interpolation agrees with independent oracle")
    check(center.validityMask?.allSatisfy{$0==1} == true,"forward crop validity mask")
    let highView = ERP180RigPreset.highPPD.views[0]
    let high = try ERP180CropResampler.resample(prepared: prepared, view: highView)
    check(Array(high.rgb8[top..<top+3]) == referenceCropPixel(prepared, view: highView, u: 768, v: 0),
          "high PPD resampling uses the narrow forward crop")
    let clampSource=ERP180PreparedImage(width:1,height:1,rgb8:[17,88,203])
    let clamped=try ERP180CropResampler.resample(prepared:clampSource,view:ERP180Rig.defaultSevenView[0])
    check(Array(clamped.rgb8[0..<3]) == [17,88,203] && Array(clamped.rgb8[(1535*1536+1535)*3..<(1535*1536+1535)*3+3]) == [17,88,203],"bilinear sampling clamps coordinates to 1x1 bounds")
    check(clamped.validityMask?.allSatisfy{$0==1} == true,"clamped source still records valid geometric rays")
    let right=try ERP180CropResampler.resample(prepared:prepared,view:ERP180Rig.defaultSevenView[1])
    let back=(768*1536+1535), offset=back*3
    check(right.validityMask?[back] == 0 && Array(right.rgb8[offset..<offset+3]) ==
          referenceCropPixel(prepared, view: ERP180Rig.defaultSevenView[1], u: 1535, v: 768),
          "reflected rim context stays outside the validity mask")
    print("PASS resampler: row orientation, alpha composite, validity fill")
}

func runPipelineGroup() async throws {
    let root=FileManager.default.temporaryDirectory.appendingPathComponent("erp180-e2e-\(UUID().uuidString)",isDirectory:true)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    try Data().write(to:root.appendingPathComponent(".delete"))
    defer { try? FileManager.default.removeItem(at:root) }
    let input=root.appendingPathComponent("Synthetic.ERP.PNG")
    try Data([1,2,3]).write(to:input)
    let outputDirectory=root.appendingPathComponent("out",isDirectory:true)
    try FileManager.default.createDirectory(at:outputDirectory,withIntermediateDirectories:true)
    let plyURL=outputDirectory.appendingPathComponent("scene.ply")
    let erp=makeRGBAImage([255,20,40,255,40,200,20,255,20,50,240,255,220,180,30,255],width:2,height:2)
    var started: [Int] = []
    var spooled: [Int] = []
    var cleanupCalls = 0
    let result=try await ERP180Pipeline.generate(erp:erp,inputURL:input,plyURL:plyURL,
          model:ERP180ModelMetadata(modelHash:"synthetic",sharpRevision:"host-test",precision:"float32",focalInputRoute:"explicit-f_px"),
          cropWillStart: { started.append($0) },
          cropDidSpool: { index, _, _ in spooled.append(index) },
          inferenceDidFinish: {
              cleanupCalls += 1
              check(started == Array(0..<7), "cleanup follows the last inference")
              check(!spooled.contains(6), "cleanup precedes the final spool")
              check(!FileManager.default.fileExists(atPath: plyURL.path), "cleanup runs before publishing the PLY")
          }, spoolCrop: { _, records, write in try write(records) }, inference: { index, crop, focal in
              check(focal == 768, "pipeline supplies explicit f=768")
              return syntheticPrediction(index: index, crop: crop)
          })
    check(cleanupCalls == 1, "pipeline awaits one inference cleanup")
    check(started == Array(0..<7) && spooled == started, "pipeline starts and spools each crop in order")

    let serial = try await ERP180Pipeline.generate(erp: erp, inputURL: input,
        plyURL: outputDirectory.appendingPathComponent("serial.ply"),
        model: ERP180ModelMetadata(focalInputRoute: "explicit-f_px"), pipelined: false,
        spoolCrop: { _, records, write in try write(records) },
        inference: { index, crop, _ in syntheticPrediction(index: index, crop: crop) })
    let serialPLY = try Data(contentsOf: serial.plyURL)
    let pipelinedPLY = try Data(contentsOf: result.plyURL)
    let serialCamera = try Data(contentsOf: serial.cameraURL)
    let pipelinedCamera = try Data(contentsOf: result.cameraURL)
    check(serialPLY == pipelinedPLY, "pipelined and sequential PLY bytes match")
    check(serialCamera == pipelinedCamera, "pipelined and sequential camera JSON bytes match")
    print("PASS exact sequential/pipelined PLY (\(serialPLY.count) bytes) and camera JSON (\(serialCamera.count) bytes)")
    check(FileManager.default.fileExists(atPath:result.plyURL.path) && FileManager.default.fileExists(atPath:result.cameraURL.path) && FileManager.default.fileExists(atPath:result.manifestURL.path),"pipeline emits PLY, camera and manifest")
    let data=try Data(contentsOf:result.plyURL)
    let vertexOffset=data.range(of:Data("end_header\n".utf8))!.upperBound
    let retainedCount=result.diagnostics.retainedCounts.reduce(0,+)
    let vertexBytes=data.count-vertexOffset
    check(vertexBytes==56*retainedCount,"streamed spool PLY has exact vertex bytes")
    check(retainedCount>0,"spooled end-to-end merge retains geometry")
    let sidecar=try JSONSerialization.jsonObject(with:Data(contentsOf:result.cameraURL)) as! [String:Any]
    check(sidecar["projection"] as? String=="immersive180" && sidecar["sourceImage"] as? String=="Synthetic.ERP.PNG","streamed camera sidecar source and projection")
    let manifest=try JSONSerialization.jsonObject(with:Data(contentsOf:result.manifestURL)) as! [String:Any]
    check(manifest["specVersion"] as? Int==1 && manifest["metricScale"] as? Bool==true,"pipeline manifest provenance")
    print("PASS invariant 10: CGImage to seven crops to spooled PLY")

    let highDirectory = root.appendingPathComponent("high", isDirectory: true)
    try FileManager.default.createDirectory(at: highDirectory, withIntermediateDirectories: true)
    let highPLY = highDirectory.appendingPathComponent("high.ply")
    var highCalls = 0
    var highCleanups = 0
    let high = try await ERP180Pipeline.generate(erp: erp, inputURL: input, plyURL: highPLY,
        model: ERP180ModelMetadata(focalInputRoute: "explicit_f_px"), preset: .highPPD,
        cropWillStart: { _ in highCalls += 1 },
        inferenceDidFinish: {
            highCleanups += 1
            check(highCalls == 26 && !FileManager.default.fileExists(atPath: highPLY.path), "high PPD unload hook precedes merge output")
        }, spoolCrop: { _, records, write in try write(records) }, inference: { index, _, focal in
            let preset: ERP180RigPreset = index < 7 ? .standard : .highPPD
            check(near(Double(focal), preset.focalLengthPx, 1e-4), "high PPD inference focal length")
            return [gaussian(0, 0, 1, 0, Float(ERP180LocalGaussian.logit(0.8)), -2)]
        })
    check(highCleanups == 1 && highCalls == 26, "high PPD executes seven scaffold then nineteen detail crops")
    let highSidecar = try JSONSerialization.jsonObject(with: Data(contentsOf: high.cameraURL)) as! [String: Any]
    check(near(highSidecar["fx"] as! Double, ERP180RigPreset.highPPD.focalLengthPx, 1e-9) && near(highSidecar["fy"] as! Double, ERP180RigPreset.highPPD.focalLengthPx, 1e-9), "high PPD camera focal fields")
    check(highSidecar["projection"] as? String == "immersive180" && highSidecar["cx"] as? Double == 768 && highSidecar["cy"] as? Double == 768, "high PPD camera projection and center")
    let highManifest = try JSONSerialization.jsonObject(with: Data(contentsOf: high.manifestURL)) as! [String: Any]
    check(highManifest["preset"] as? String == "high_ppd", "high PPD preset recorded in manifest")
    check(high.diagnostics.scales.scaffoldScales.count == 7 &&
          high.diagnostics.scales.logDepthCoefficients.map(\.count) == Array(repeating: 6, count: 19),
          "seven scaffold scales and six coefficients per detail view")
    check(high.diagnostics.retainedCounts == Array(repeating: 1, count: 19), "every axis survives uncapped")
    let highData = try Data(contentsOf: high.plyURL)
    let highVertexOffset = highData.range(of: Data("end_header\n".utf8))!.upperBound
    check(highData.count - highVertexOffset == 56 * high.diagnostics.retainedCounts.reduce(0, +), "19 crop streaming spool has packed PLY stride")
    var cancelledCleanups = 0
    let cancelledURL = highDirectory.appendingPathComponent("cancelled.ply")
    do {
        _ = try await ERP180Pipeline.generate(erp: erp, inputURL: input, plyURL: cancelledURL,
            model: ERP180ModelMetadata(focalInputRoute: "synthetic"), preset: .highPPD,
            inferenceDidFinish: { cancelledCleanups += 1 },
            spoolCrop: { (_: Int, records: [ERP180LocalGaussian], write) in try write(records) },
            inference: { _, _, _ in throw CancellationError() })
        fatalError("cancelled inference returned a scene")
    } catch is CancellationError {
        check(cancelledCleanups == 1 && !FileManager.default.fileExists(atPath: cancelledURL.path),
              "cancelled inference awaits cleanup without publishing")
    }
    print("PASS high_ppd 19-crop streaming pipeline and camera")
}

func syntheticPrediction(index: Int, crop: CGImage) -> [ERP180LocalGaussian] {
    let bytes = crop.dataProvider!.data! as Data
    let color = Float(bytes[bytes.count / 2]) / 255
    return (0..<8).map { vertex in
        gaussian(Float(vertex) * 0.001, 0, 1 + Float(index) * 0.01, color,
                 Float(ERP180LocalGaussian.logit(0.8)), -2)
    }
}

private final class StageProbe: Sendable {
    enum Stage: CaseIterable { case prep, predict, spool }

    struct State: Sendable {
        var active: [Stage: Set<Int>] = [:]
        var peaks: [Stage: Int] = [:]
        var tripleOverlap = Set<Int>()
    }

    let state = Mutex(State())

    func measure<T>(_ stage: Stage, crop: Int, operation: () async throws -> T) async rethrows -> T {
        state.withLock { state in
            state.active[stage, default: []].insert(crop)
            state.peaks[stage] = max(state.peaks[stage, default: 0], state.active[stage, default: []].count)
            for predicting in state.active[.predict, default: []] {
                if state.active[.prep, default: []].contains(predicting + 1),
                   state.active[.spool, default: []].contains(predicting - 1) {
                    state.tripleOverlap.insert(predicting)
                }
            }
        }
        defer { state.withLock { _ = $0.active[stage]?.remove(crop) } }
        return try await operation()
    }
}

func runPipelineSchedulingChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("erp180-scheduling-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data().write(to: root.appendingPathComponent(".delete"))
    let image = makeRGBAImage([17, 88, 203, 255], width: 1, height: 1)
    let src = root.appendingPathComponent("synthetic.png")
    let model = ERP180ModelMetadata(focalInputRoute: "host-test")
    let clock = ContinuousClock()

    func timedRun(pipelined: Bool) async throws -> Duration {
        let probe = StageProbe()
        let start = clock.now
        _ = try await ERP180Pipeline.generate(erp: image, inputURL: src,
            plyURL: root.appendingPathComponent("timed-\(pipelined).ply"),
            model: model, pipelined: pipelined,
            prepare: { _, view in
                try await probe.measure(.prep, crop: view.index) {
                    try await Task.sleep(for: .milliseconds(80))
                    return .init(image: image, validPixels: 1)
                }
            }, spoolCrop: { index, records, write in
                try await probe.measure(.spool, crop: index) {
                    try await Task.sleep(for: .milliseconds(80))
                    return try write(records)
                }
            }, inference: { index, crop, _ in
                try await probe.measure(.predict, crop: index) {
                    try await Task.sleep(for: .milliseconds(120))
                    return syntheticPrediction(index: index, crop: crop)
                }
            })
        probe.state.withLock { state in
            check(StageProbe.Stage.allCases.allSatisfy { state.peaks[$0] == 1 }, "each stage peaks at one item")
            check(state.active.values.allSatisfy(\.isEmpty), "stage tasks have exited")
            check(state.tripleOverlap.isEmpty != pipelined, "prep(k+1), predict(k) and spool(k-1) overlap only in pipeline")
        }
        return start.duration(to: clock.now)
    }

    let sequential = try await timedRun(pipelined: false)
    let pipelined = try await timedRun(pipelined: true)
    check(pipelined < sequential, "overlap reduces wall time (\(pipelined) vs \(sequential))")
    print("PASS three-stage overlap over seven crops, peaks 1/1/1, pipelined \(pipelined), sequential \(sequential)")

    let probe = StageProbe()
    let cancelled = root.appendingPathComponent("cancelled")
    let cleanupCalls = Mutex(0)
    let work = Task {
        try await ERP180Pipeline.generate(erp: image, inputURL: src,
            plyURL: cancelled.appendingPathComponent("scene.ply"), model: model,
            inferenceDidFinish: { cleanupCalls.withLock { $0 += 1 } },
            prepare: { _, view in
                try await probe.measure(.prep, crop: view.index) {
                    if view.index >= 3 { try await Task.sleep(for: .seconds(30)) }
                    return .init(image: image, validPixels: 1)
                }
            }, spoolCrop: { index, records, write in
                try await probe.measure(.spool, crop: index) {
                    if index >= 1 { try await Task.sleep(for: .seconds(30)) }
                    return try write(records)
                }
            }, inference: { index, crop, _ in
                try await probe.measure(.predict, crop: index) {
                    if index >= 2 { try await Task.sleep(for: .seconds(30)) }
                    return syntheticPrediction(index: index, crop: crop)
                }
            })
    }
    // Wait for crop 0 to reach disk and all three stages to be active around
    // prediction 2. The long sleeps keep that state stable until cancellation.
    let deadline = clock.now.advanced(by: .seconds(5))
    while clock.now < deadline, !probe.state.withLock({ $0.tripleOverlap.contains(2) }) {
        try await Task.sleep(for: .milliseconds(10))
    }
    let reachedOverlap = probe.state.withLock { $0.tripleOverlap.contains(2) }
    work.cancel()
    do {
        _ = try await work.value
        fatalError("cancelled pipeline returned a scene")
    } catch is CancellationError {
        check(reachedOverlap, "cancelled with prep(3), predict(2), spool(1) active")
        check(probe.state.withLock { $0.active.values.allSatisfy(\.isEmpty) }, "awaited every stage before throwing")
        check(cleanupCalls.withLock { $0 == 1 }, "cancelled pipeline awaited model cleanup once")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: cancelled.path)
        check(leftovers.isEmpty, "cancelled pipeline removed every staging and spool file")
    }
    print("PASS mid-pipeline cancellation drains all stages and removes spool files")
}

@main struct ERP180HostTests {
    static func main() async throws {
        setbuf(stdout,nil)
        runMathGroups()
        runHighPPDRigGroup()
        runWarpChecks()
        try runMergeGroups()
        try runResamplerGroup()
        try await runPipelineGroup()
        try await runPipelineSchedulingChecks()
        print("PASS ERP180 host invariants")
    }
}
