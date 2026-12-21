import Foundation
import simd

/// Packed semantic representation of one SHARP local metric Gaussian. The explicit
/// quaternion scalars are WXYZ (the PLY contract), never simd_quat's XYZW storage.
nonisolated public struct ERP180LocalGaussian: Sendable, Equatable {
    public var x, y, z: Float
    public var fDC0, fDC1, fDC2: Float
    public var opacityLogit: Float
    public var scale0, scale1, scale2: Float
    public var rotW, rotX, rotY, rotZ: Float

    public init(x: Float, y: Float, z: Float, fDC0: Float, fDC1: Float, fDC2: Float,
                opacityLogit: Float, scale0: Float, scale1: Float, scale2: Float,
                rotW: Float, rotX: Float, rotY: Float, rotZ: Float) {
        self.x=x; self.y=y; self.z=z; self.fDC0=fDC0; self.fDC1=fDC1; self.fDC2=fDC2
        self.opacityLogit=opacityLogit; self.scale0=scale0; self.scale1=scale1; self.scale2=scale2
        self.rotW=rotW; self.rotX=rotX; self.rotY=rotY; self.rotZ=rotZ
    }

    public var fields: [Float] { [x,y,z,fDC0,fDC1,fDC2,opacityLogit,scale0,scale1,scale2,rotW,rotX,rotY,rotZ] }
    public var mean: SIMD3<Double> { SIMD3(Double(x), Double(y), Double(z)) }
    public var alpha: Double { Self.sigmoid(Double(opacityLogit)) }
    public var localQuaternion: simd_quatd { simd_quatd(real: Double(rotW), imag: SIMD3(Double(rotX),Double(rotY),Double(rotZ))) }
    public static func sigmoid(_ x: Double) -> Double { x >= 0 ? 1 / (1 + exp(-x)) : exp(x) / (1 + exp(x)) }
    public static func logit(_ alpha: Double) -> Double { log(alpha) - log1p(-alpha) }
}

nonisolated public enum ERP180OwnershipMode: Sendable, Equatable { case feathered, hard }

nonisolated public struct ERP180ScaleEdge: Sendable, Equatable {
    public let i, j, sharedBins: Int
    public let delta, iqr, weight: Double
    public init(i:Int,j:Int,sharedBins:Int,delta:Double,iqr:Double,weight:Double) {
        self.i=i; self.j=j; self.sharedBins=sharedBins; self.delta=delta; self.iqr=iqr; self.weight=weight
    }
}

nonisolated public struct ERP180ScaleComponent: Sendable, Equatable {
    public let id, anchor: Int
    public let members: [Int]
    public let unanchored, solveFailed, inconsistent: Bool
    public let weightedRMS: Double?
}

nonisolated public struct ERP180ScaleDiagnostics: Sendable {
    public internal(set) var logDepthCoefficients: [[Double]] = []
    public internal(set) var scaffoldScales: [Double] = []
    public let logScales: [Double]
    public let scales: [Double]
    public let unclampedLogScales: [Double]
    public let clamped: [Bool]
    public let componentIDs: [Int]
    public let components: [ERP180ScaleComponent]
    public let edges: [ERP180ScaleEdge]
}

nonisolated public struct ERP180Ownership: Sendable, Equatable {
    public let candidates: [Int]
    public let weights: [Double]
    public let owner: Int
    public let feathered: Bool
    public let depthConflictFallback: Bool
}

nonisolated public struct ERP180MergedGaussian: Sendable, Equatable {
    public let gaussian: ERP180LocalGaussian
    public let cropID: Int
    public let vertexID: Int
    public let alpha: Double
    // Logits preserve the pre-feather alpha rank, including close scores near 1.
    var preFeatherLogit: Float = 0
}

nonisolated public struct ERP180MergeDiagnostics: Sendable {
    public let scales: ERP180ScaleDiagnostics
    public let inputCounts, validatedCounts, retainedCounts: [Int]
    public let rejectedInvalid, rejectedGeometry, rejectedOwnership, rejectedAlpha: Int
    public let rejectedBackHemisphere, rejectedSourceCrop, seamConflictFallbacks: Int
    public let budgetPruned, preBudgetCount, postBudgetCount: Int
    public let ownershipMode: ERP180OwnershipMode
}

nonisolated public enum ERP180MergeError: Error, LocalizedError {
    case wrongCropCount, invalidRecord(Int,Int), noValidOutput, invalidPLY
    public var errorDescription: String? {
        switch self {
        case .wrongCropCount: return "ERP180 requires one prediction per rig view."
        case let .invalidRecord(k,i): return "Crop \(k), vertex \(i) contains invalid Gaussian data."
        case .noValidOutput: return "ERP180 produced no valid Gaussian output."
        case .invalidPLY: return "A Gaussian cannot be represented by a valid binary PLY vertex."
        }
    }
}

nonisolated public enum ERP180GaussianMerger {
    public static let binCount = 180 * 180

    /// Keep the worst retained rank at heap root. This bounds device-cap memory
    /// and makes each candidate O(log M), even for multi-million-splat inputs.
    fileprivate static func retainTop(_ value:ERP180MergedGaussian, in heap:inout [ERP180MergedGaussian], limit:Int) {
        func worse(_ a:ERP180MergedGaussian,_ b:ERP180MergedGaussian)->Bool {
            if a.preFeatherLogit != b.preFeatherLogit { return a.preFeatherLogit < b.preFeatherLogit }
            if a.cropID != b.cropID { return a.cropID > b.cropID }
            return a.vertexID > b.vertexID
        }
        if heap.count < limit {
            heap.append(value);var i=heap.count-1
            while i>0 {let p=(i-1)/2;guard worse(heap[i],heap[p]) else{break};heap.swapAt(i,p);i=p}
            return
        }
        guard let worst=heap.first,worse(worst,value) else{return}
        heap[0]=value;var i=0
        while true {
            let left=2*i+1;guard left<heap.count else{break}
            let right=left+1;var child=left
            if right<heap.count && worse(heap[right],heap[left]) {child=right}
            guard worse(heap[child],heap[i]) else{break};heap.swapAt(child,i);i=child
        }
    }

    /// Stable exact quantile: first observed value whose inclusive cumulative
    /// weight reaches p*sum(weight). Equal-valued observations act as one group.
    public static func weightedQuantile(_ samples: [(value: Double, weight: Double)], p: Double) -> Double? {
        guard !samples.isEmpty, p >= 0, p <= 1 else { return nil }
        let total = samples.reduce(0.0) { $0 + $1.weight }
        guard total > 0, total.isFinite else { return nil }
        let target = p * total
        // Small bins are faster to sort; larger bins use deterministic
        // median-of-medians weighted selection with equal values grouped.
        if samples.count <= 64 {
            let sorted=samples.sorted{$0.value<$1.value}
            var cumulative=0.0,i=0
            while i<sorted.count {
                let value=sorted[i].value
                while i<sorted.count,sorted[i].value==value {i += 1}
                let weight=samples.reduce(0.0){$1.value == value ? $0+$1.weight : $0}
                cumulative += weight;if cumulative >= target{return value}
            }
            return sorted.last?.value
        }
        return weightedSelect(samples,target:target)
    }

    private static func weightedSelect(_ values:[(value:Double,weight:Double)],target:Double)->Double? {
        guard !values.isEmpty else{return nil}
        if values.count<=5 {let sorted=values.sorted{$0.value<$1.value};var sum=0.0,i=0;while i<sorted.count{let key=sorted[i].value;while i<sorted.count,sorted[i].value==key{i += 1};sum += values.reduce(0.0){$1.value == key ? $0+$1.weight : $0};if sum>=target{return key}};return sorted.last?.value}
        var medians=[Double]();medians.reserveCapacity((values.count+4)/5)
        for start in stride(from:0,to:values.count,by:5) {let end=min(start+5,values.count);let group=values[start..<end].map(\.value).sorted();medians.append(group[(group.count-1)/2])}
        let pivot=ordinarySelect(medians,rank:(medians.count-1)/2)
        var lower=[(value:Double,weight:Double)](), equalWeight=0.0, upper=[(value:Double,weight:Double)]()
        for v in values {if v.value<pivot{lower.append(v)}else if v.value>pivot{upper.append(v)}else{equalWeight += v.weight}}
        let lowerWeight=lower.reduce(0.0){$0+$1.weight}
        if target<=lowerWeight{return weightedSelect(lower,target:target)}
        if target<=lowerWeight+equalWeight{return pivot}
        return weightedSelect(upper,target:target-lowerWeight-equalWeight)
    }

    private static func ordinarySelect(_ values:[Double],rank:Int)->Double {
        if values.count<=5{return values.sorted()[rank]}
        let medians=stride(from:0,to:values.count,by:5).map{start -> Double in let g=values[start..<min(start+5,values.count)].sorted();return g[(g.count-1)/2]}
        let pivot=ordinarySelect(medians,rank:(medians.count-1)/2)
        let low=values.filter{$0<pivot}, high=values.filter{$0>pivot}, equal=values.count-low.count-high.count
        if rank<low.count{return ordinarySelect(low,rank:rank)}
        if rank<low.count+equal{return pivot}
        return ordinarySelect(high,rank:rank-low.count-equal)
    }

    public static func unweightedQuantile(_ values: [Double], p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        // General p uses the empirical inclusive-CDF definition; no interpolation.
        let rank = max(0, min(s.count - 1, Int(ceil(p * Double(s.count))) - 1))
        return s[rank]
    }

    public static func validate(_ g: ERP180LocalGaussian, crop: Int, preset: ERP180RigPreset = .standard) -> Bool {
        let f = g.fields
        guard f.allSatisfy(\.isFinite) else { return false }
        let p = g.mean
        let radius = simd_length(p)
        guard radius >= 1e-6, p.z > 0 else { return false }
        let q = g.localQuaternion
        let qn = hypot(hypot(q.real,q.imag.x),hypot(q.imag.y,q.imag.z))
        guard qn >= 1e-8 else { return false }
        for s in [g.scale0,g.scale1,g.scale2] {
            let sigma = exp(Double(s))
            guard sigma > 0, sigma.isFinite, Float(sigma).isFinite, Float(sigma) > 0 else { return false }
        }
        let view = preset.views[crop]
        let d = simd_normalize(view.rotation * p)
        let c = view.rotation.transpose * d
        guard d.z > 0, c.z > 0 else { return false }
        return max(abs(c.x/c.z),abs(c.y/c.z)) <= preset.t
    }

    public static func directionBin(_ d: SIMD3<Double>) -> Int {
        return directionBin(d, dimension: 180)
    }

    private static func directionBin(_ d: SIMD3<Double>, dimension: Int) -> Int {
        let phi = atan2(d.x,d.z)
        let theta = atan2(-d.y,hypot(d.x,d.z))
        let bp = max(0,min(dimension - 1,Int(floor(Double(dimension) * (phi / .pi + 0.5)))))
        let bt = max(0,min(dimension - 1,Int(floor(Double(dimension) * (0.5 - theta / .pi)))) )
        return bt * dimension + bp
    }

    /// Returns optional radial log-depths, where nil is explicitly missing.
    public static func evidenceMap(for records: [ERP180LocalGaussian], crop: Int, preset: ERP180RigPreset = .standard) -> [Double?] {
        evidenceMap(for: records, crop: crop, preset: preset, checkCancellation: {})
    }

    fileprivate static func evidenceMap(
        for records: [ERP180LocalGaussian], crop: Int, preset: ERP180RigPreset,
        fine: Bool = false, checkCancellation: () throws -> Void
    ) rethrows -> [Double?] {
        let dimension = fine || preset == .highPPD ? ERP180DepthFit.dimension : 180
        var bins = Array(repeating: [(Double,Double)](), count: dimension * dimension)
        for (index, g) in records.enumerated() {
            if index.isMultiple(of: 4096) { try checkCancellation() }
            guard validate(g, crop: crop, preset: preset), g.alpha >= ERP180Spec.evidenceMinAlpha else { continue }
            let r = simd_length(g.mean)
            guard ERP180Spec.evidenceRadiusRange.contains(r) else { continue }
            let d = simd_normalize(preset.views[crop].rotation * g.mean)
            bins[directionBin(d, dimension: dimension)].append((log(r),g.alpha))
        }
        return try bins.enumerated().map { index, samples in
            if index.isMultiple(of: 128) { try checkCancellation() }
            guard samples.count >= ERP180Spec.minSamplesPerBin else { return nil }
            let sum = samples.reduce(0.0) { $0 + $1.1 }
            guard sum >= ERP180Spec.minOpacitySumPerBin else { return nil }
            var cumulative = 0.0, lower: Double?, median: Double?
            for (depth, weight) in samples.sorted(by: { $0.0 < $1.0 }) {
                cumulative += weight
                if cumulative >= 0.25 * sum && lower == nil { lower = depth }
                if cumulative >= 0.50 * sum && median == nil { median = depth }
                if cumulative >= 0.75 * sum, let lower {
                    return depth - lower <= ERP180Spec.maxBinLogDepthIQR ? median : nil
                }
            }
            return nil
        }
    }

    public static func solveScales(_ maps: [[Double?]], preset: ERP180RigPreset = .standard) -> ERP180ScaleDiagnostics {
        precondition(maps.count == preset.viewCount && maps.allSatisfy { $0.count == maps[0].count })
        var edges:[ERP180ScaleEdge]=[]
        for i in 0..<preset.viewCount { for j in (i+1)..<preset.viewCount {
            var v:[Double]=[]
            for b in maps[i].indices { if let a=maps[i][b],let c=maps[j][b] { v.append(a-c) } }
            guard v.count >= ERP180Spec.minPairOverlapBins,
                  let q25=unweightedQuantile(v,p:0.25), let q50=unweightedQuantile(v,p:0.5),
                  let q75=unweightedQuantile(v,p:0.75) else { continue }
            let spread=q75-q25
            // Broad overlaps carry less weight but can be the only connection
            // between a featureless crop and the metric front view.
            edges.append(.init(i:i,j:j,sharedBins:v.count,delta:q50,iqr:spread,weight:Double(v.count)/pow(max(spread,0.02),2)))
        }}
        var adj=Array(repeating:[Int](),count: preset.viewCount)
        for (eidx,e) in edges.enumerated() { adj[e.i].append(eidx); adj[e.j].append(eidx) }
        var seen=Array(repeating:false,count: preset.viewCount), componentIDs=Array(repeating:-1,count: preset.viewCount)
        var x=Array(repeating:0.0,count: preset.viewCount), unclamped=x, clamped=Array(repeating:false,count: preset.viewCount)
        var components:[ERP180ScaleComponent]=[]
        for seed in 0..<preset.viewCount where !seen[seed] {
            var stack=[seed], members:[Int]=[]; seen[seed]=true
            while let n=stack.popLast() { members.append(n); for ei in adj[n] { let e=edges[ei], m=e.i == n ? e.j : e.i; if !seen[m] {seen[m]=true;stack.append(m)} } }
            members.sort(); let id=components.count, anchor = members.contains(0) ? 0 : members[0]
            members.forEach { componentIDs[$0]=id }
            let compEdges=edges.filter { members.contains($0.i) && members.contains($0.j) }
            var failed=false
            if members.count > 1, !compEdges.isEmpty {
                let variable=members.filter{$0 != anchor}, index=Dictionary(uniqueKeysWithValues:variable.enumerated().map{($0.element,$0.offset)})
                let maxW=compEdges.map(\.weight).max() ?? 1
                var h=Array(repeating:Array(repeating:0.0,count:variable.count),count:variable.count), rhs=Array(repeating:0.0,count:variable.count)
                for e in compEdges {
                    let w=e.weight/maxW
                    let ii=index[e.i], jj=index[e.j]
                    if let a=ii { h[a][a] += w; rhs[a] -= w*e.delta }
                    if let b=jj { h[b][b] += w; rhs[b] += w*e.delta }
                    if let a=ii, let b=jj { h[a][b] -= w; h[b][a] -= w }
                }
                if let sol=choleskySolve(h,rhs) { for (n,value) in zip(variable,sol) { x[n]=value } } else { failed=true }
            }
            if failed { for n in members { x[n]=0 } }
            for n in members { unclamped[n]=x[n]; let c=max(ERP180Spec.scaleBounds.lowerBound,min(ERP180Spec.scaleBounds.upperBound,x[n])); clamped[n] = c != x[n]; x[n]=c }
            let residuals=compEdges.map { e in (e.weight, (x[e.j]-x[e.i]-e.delta)) }
            let rms:Double? = residuals.isEmpty ? nil : sqrt(residuals.reduce(0.0){$0+$1.0*$1.1*$1.1}/residuals.reduce(0.0){$0+$1.0})
            components.append(.init(id:id,anchor:anchor,members:members,unanchored:!members.contains(0),solveFailed:failed,inconsistent:(rms ?? 0)>log(1.10),weightedRMS:rms))
        }
        return .init(logScales:x,scales:x.map(exp),unclampedLogScales:unclamped,clamped:clamped,componentIDs:componentIDs,components:components,edges:edges)
    }

    public static func alignedDepthMaps(_ maps:[[Double?]], scales:[Double])->[[Double?]] {
        maps.enumerated().map { crop,row in row.map{$0.map{$0 + log(scales[crop])}} }
    }

    static func choleskySolve(_ a:[[Double]],_ b:[Double])->[Double]? {
        let n=b.count; guard n>0 else{return []}; var l=Array(repeating:Array(repeating:0.0,count:n),count:n)
        let maxDiag=(0..<n).map{a[$0][$0]}.max() ?? 0
        for i in 0..<n { for j in 0...i {
            var s=a[i][j]; if j>0 { for k in 0..<j { s -= l[i][k]*l[j][k] } }
            if i==j { guard s.isFinite,s>1e-12*maxDiag else{return nil}; l[i][j]=sqrt(s) }
            else { l[i][j]=s/l[j][j] }
        }}
        var y=Array(repeating:0.0,count:n)
        for i in 0..<n { var s=b[i]; if i>0 {for k in 0..<i{s-=l[i][k]*y[k]}};y[i]=s/l[i][i] }
        var x=Array(repeating:0.0,count:n)
        for i in stride(from:n-1,through:0,by:-1) {var s=y[i];if i+1<n {for k in (i+1)..<n{s-=l[k][i]*x[k]}};x[i]=s/l[i][i]}
        return x.allSatisfy(\.isFinite) ? x : nil
    }

    public static func ownership(direction raw: SIMD3<Double>, maps:[[Double?]], mode:ERP180OwnershipMode = .feathered, preset: ERP180RigPreset = .standard) -> ERP180Ownership? {
        let d=simd_normalize(raw)
        guard d.z>0 else{return nil}
        let rig=preset.views
        var candidates:[(id:Int,gamma:Double)]=[]
        for v in rig {
            let c=v.rotation.transpose*d
            guard c.z>0, max(abs(c.x/c.z),abs(c.y/c.z)) <= preset.t else{continue}
            candidates.append((v.index,acos(max(-1,min(1,simd_dot(d,v.forward))))) )
        }
        guard !candidates.isEmpty else{return nil}
        candidates.sort { $0.gamma == $1.gamma ? $0.id<$1.id : $0.gamma<$1.gamma }
        let owner=candidates[0].id, minGamma=candidates[0].gamma
        let delta = preset.featherDeltaRadians
        let near=candidates.filter{$0.gamma-minGamma < delta}
        let ids = candidates.map(\.id)
        let hard = candidates.map { $0.id == owner ? 1.0 : 0.0 }
        func singleOwner(conflict: Bool) -> ERP180Ownership {
            .init(candidates: ids, weights: hard, owner: owner, feathered: false, depthConflictFallback: conflict)
        }
        guard mode == .feathered, near.count > 1 else { return singleOwner(conflict: false) }
        let dimension = maps.first?.count == binCount ? 180 : ERP180DepthFit.dimension
        let bin = directionBin(d, dimension: dimension)
        var depths = [Double]()
        for view in near {
            guard maps.indices.contains(view.id), maps[view.id].indices.contains(bin),
                  let depth = maps[view.id][bin] else { return singleOwner(conflict: true) }
            depths.append(depth)
        }
        // Narrow the transition continuously as depth agreement deteriorates.
        // At a genuine occlusion choose a single surface, never a double image.
        let spread = depths.max()! - depths.min()!
        let t = min(1, max(0, (spread - log(1.05)) / log(1.5 / 1.05)))
        let width = delta * 0.5 * (1 + cos(.pi * t))
        guard width > 1e-9 else { return singleOwner(conflict: true) }
        var weights = Array(repeating: 0.0, count: ids.count)
        for (i, view) in near.enumerated() {
            let x = min(1, (view.gamma - minGamma) / width)
            weights[i] = 0.5 * (1 + cos(.pi * x))
        }
        let total = weights.reduce(0, +)
        return .init(candidates: ids, weights: weights.map { $0 / total }, owner: owner,
                     feathered: true, depthConflictFallback: false)
    }

    public static func transform(_ g: ERP180LocalGaussian, crop: Int, scale a: Double, preset: ERP180RigPreset = .standard) -> ERP180LocalGaussian? {
        guard validate(g,crop:crop, preset: preset),a>0 else{return nil}
        let view=preset.views[crop]
        let p=view.rotation*g.mean*a
        // A valid local mean can overflow Float32 after rotation and alignment.
        guard Float(p.x).isFinite, Float(p.y).isFinite, Float(p.z).isFinite else { return nil }
        let q=(view.quaternion * g.localQuaternion).normalized
        let qwxyz=canonicalWXYZ(q)
        let s=log(a)
        for logSigma in [Double(g.scale0)+s,Double(g.scale1)+s,Double(g.scale2)+s] {
            let sigma=exp(logSigma)
            guard sigma>0,sigma.isFinite,Float(sigma).isFinite,Float(sigma)>0 else{return nil}
        }
        let opacity=g.opacityLogit
        return ERP180LocalGaussian(x:Float(p.x),y:Float(p.y),z:Float(p.z),fDC0:g.fDC0,fDC1:g.fDC1,fDC2:g.fDC2,
          opacityLogit:opacity,scale0:Float(Double(g.scale0)+s),scale1:Float(Double(g.scale1)+s),scale2:Float(Double(g.scale2)+s),
          rotW:Float(qwxyz.0),rotX:Float(qwxyz.1),rotY:Float(qwxyz.2),rotZ:Float(qwxyz.3))
    }

    private static func canonicalWXYZ(_ q:simd_quatd)->(Double,Double,Double,Double) {
        var v=(q.real,q.imag.x,q.imag.y,q.imag.z)
        let first=[v.0,v.1,v.2,v.3].first{$0 != 0} ?? 1
        if first<0 {v=(-v.0,-v.1,-v.2,-v.3)}
        return v
    }

    /// Two logical passes over crop predictions; only one crop is transformed at
    /// a time. The returned values are ordered by source crop and vertex.
    public static func merge(_ crops:[[ERP180LocalGaussian]], mode:ERP180OwnershipMode = .feathered, maxSplats:Int? = nil, preset: ERP180RigPreset = .standard) throws -> (records:[ERP180MergedGaussian], diagnostics:ERP180MergeDiagnostics) {
        guard crops.count == preset.viewCount else{throw ERP180MergeError.wrongCropCount}
        var maps=[[Double?]](), validated=[Int](), rejectedInvalid=0, rejectedGeometry=0, rejectedBack=0, rejectedCrop=0, seamFallbacks=0
        for (k,crop) in crops.enumerated() {
            var good=0
            for g in crop {
                if g.fields.contains(where:{ !$0.isFinite }) {rejectedInvalid += 1;continue}
                if !validate(g,crop:k, preset: preset) {
                    rejectedGeometry += 1
                    if simd_length(g.mean)>0 && (preset.views[k].rotation*g.mean).z<=0 {rejectedBack += 1}else{rejectedCrop += 1}
                    continue
                };good += 1
            }
            validated.append(good); maps.append(evidenceMap(for:crop,crop:k, preset: preset))
        }
        let alignment = ERP180Alignment(maps: maps, preset: preset)
        let scaleDiag = alignment.diagnostics
        var result=[ERP180MergedGaussian](), rejectedOwn=0, rejectedAlpha=0, preBudgetCount=0
        var candidates=[ERP180MergedGaussian]()
        for k in 0..<preset.viewCount { for (i,g) in crops[k].enumerated() {
            guard validate(g,crop:k, preset: preset) else {continue}
            let p=preset.views[k].rotation*g.mean, radius=simd_length(p)
            guard radius>0 else{continue};let d=p/radius
            guard let ownership=ownership(direction:d,maps:alignment.aligned,mode:mode, preset: preset), let own=ownership.candidates.firstIndex(of:k) else{rejectedOwn += 1;continue}
            if ownership.depthConflictFallback {seamFallbacks += 1}
            let w=ownership.weights[own]
            guard w>0 else{rejectedOwn += 1;continue}
            let alpha = -expm1(w * log1p(-min(g.alpha, 0.9999)))
            guard alpha >= ERP180Spec.alphaMin else{rejectedAlpha += 1;continue}
            guard let transformed=alignment.transform(g, crop: k, preset: preset) else {continue}
            let bounded=max(ERP180Spec.epsilonAlpha,min(1-ERP180Spec.epsilonAlpha,alpha))
            let out=ERP180LocalGaussian(x:transformed.x,y:transformed.y,z:transformed.z,fDC0:transformed.fDC0,fDC1:transformed.fDC1,fDC2:transformed.fDC2,
              opacityLogit:Float(ERP180LocalGaussian.logit(bounded)),scale0:transformed.scale0,scale1:transformed.scale1,scale2:transformed.scale2,
              rotW:transformed.rotW,rotX:transformed.rotX,rotY:transformed.rotY,rotZ:transformed.rotZ)
            let candidate=ERP180MergedGaussian(gaussian:out,cropID:k,vertexID:i,alpha:alpha,preFeatherLogit:g.opacityLogit)
            preBudgetCount += 1
            if let limit=maxSplats,limit>0 {retainTop(candidate,in:&candidates,limit:limit)} else {candidates.append(candidate)}
        }}
        result=candidates.sorted { $0.cropID == $1.cropID ? $0.vertexID<$1.vertexID : $0.cropID<$1.cropID }
        guard !result.isEmpty else{throw ERP180MergeError.noValidOutput}
        var retained=Array(repeating:0,count: preset.viewCount);for r in result {retained[r.cropID]+=1}
        let diag=ERP180MergeDiagnostics(scales:scaleDiag,inputCounts:crops.map(\.count),validatedCounts:validated,retainedCounts:retained,
            rejectedInvalid:rejectedInvalid,rejectedGeometry:rejectedGeometry,rejectedOwnership:rejectedOwn,rejectedAlpha:rejectedAlpha,
            rejectedBackHemisphere:rejectedBack,rejectedSourceCrop:rejectedCrop,seamConflictFallbacks:seamFallbacks,
            budgetPruned:max(0,preBudgetCount-result.count),preBudgetCount:preBudgetCount,postBudgetCount:result.count,ownershipMode:mode)
        return(result,diag)
    }

    public static func plyData(_ records:[ERP180MergedGaussian]) throws -> Data {
        guard !records.isEmpty else{throw ERP180MergeError.noValidOutput}
        let props="x y z f_dc_0 f_dc_1 f_dc_2 opacity scale_0 scale_1 scale_2 rot_0 rot_1 rot_2 rot_3".split(separator:" ")
        var header="ply\nformat binary_little_endian 1.0\nelement vertex \(records.count)\n"
        for p in props {header += "property float \(p)\n"};header += "end_header\n"
        var data=Data(header.utf8);data.reserveCapacity(data.count+records.count*56)
        for record in records {
            let f=record.gaussian.fields
            guard f.count==14,f.allSatisfy(\.isFinite) else{throw ERP180MergeError.invalidPLY}
            let norm=hypot(hypot(Double(f[10]),Double(f[11])),hypot(Double(f[12]),Double(f[13])))
            guard abs(norm-1)<=1e-5 else{throw ERP180MergeError.invalidPLY}
            for value in f { var bits=value.bitPattern.littleEndian; withUnsafeBytes(of:&bits){data.append(contentsOf:$0)} }
        }
        return data
    }

    public static func cameraJSON(sourceImage:String, preset: ERP180RigPreset = .standard) throws -> Data {
        let value:[String:Any] = ["imageWidth": ERP180Spec.cropSize, "imageHeight": ERP180Spec.cropSize,
          "fx": preset.focalLengthPx, "fy": preset.focalLengthPx,
          "cx": ERP180Spec.principalPoint, "cy": ERP180Spec.principalPoint,
          "sourceImage":sourceImage,"projection":"immersive180","horizontalFovDegrees":180,"verticalFovDegrees":180,"metricScale":true]
        let data=try JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys])
        return data
    }

    public static func write(records:[ERP180MergedGaussian], plyURL:URL, sourceImage:String, preset: ERP180RigPreset = .standard) throws {
        try plyData(records).write(to:plyURL,options:.atomic)
        let sidecar=plyURL.deletingPathExtension().appendingPathExtension("camera.json")
        try cameraJSON(sourceImage:sourceImage, preset: preset).write(to:sidecar,options:.atomic)
    }
}

/// Disk-backed two-pass input store. One raw crop file and one small evidence map
/// are retained at a time; the output path can stream without holding all splats.
nonisolated public final class ERP180GaussianSpool {
    private let directory: URL
    private var files: [URL]
    private let preset: ERP180RigPreset
    private var counts: [Int]
    private var validCounts: [Int]
    private var spooledCounts: [Int]
    private var appended: [Bool]
    private var passOneRejections = (invalid:0,geometry:0,back:0,crop:0)
    private var maps = [[Double?]]()
    private var coarse = [[Double?]]()
    private var finished = false

    func appendScaffold(cropID: Int, records: [ERP180LocalGaussian]) throws {
        guard preset == .highPPD, cropID == coarse.count, cropID < ERP180Rig.defaultSevenView.count else {
            throw ERP180MergeError.wrongCropCount
        }
        coarse.append(try ERP180GaussianMerger.evidenceMap(for: records, crop: cropID, preset: .standard, fine: true) {
            try Task.checkCancellation()
        })
    }

    public init(in parent: URL = FileManager.default.temporaryDirectory, preset: ERP180RigPreset = .standard) throws {
        self.preset = preset
        counts = Array(repeating: 0, count: preset.viewCount)
        validCounts = counts
        spooledCounts = counts
        appended = Array(repeating: false, count: preset.viewCount)
        let dir=parent.appendingPathComponent("erp180-spool-\(UUID().uuidString)", isDirectory: true)
        directory=dir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent(".delete"))
        files = (0..<preset.viewCount).map { dir.appendingPathComponent("crop-\($0).bin") }
        maps = Array(repeating: Array(repeating: nil, count: ERP180GaussianMerger.binCount), count: preset.viewCount)
        for url in files { _ = FileManager.default.createFile(atPath: url.path, contents: Data()) }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// Append exactly once for each crop. Invalid records are rejected before
    /// spooling; source vertex IDs remain explicit in the internal file.
    public func append(cropID: Int, records: [ERP180LocalGaussian]) throws {
        try autoreleasepool {
            guard !finished, (0..<preset.viewCount).contains(cropID), !appended[cropID] else { throw ERP180MergeError.wrongCropCount }
            appended[cropID]=true
            counts[cropID] = records.count
            maps[cropID] = try ERP180GaussianMerger.evidenceMap(for: records, crop: cropID, preset: preset) {
                try Task.checkCancellation()
            }
            let handle = try FileHandle(forWritingTo: files[cropID])
            defer { try? handle.close() }
            for start in stride(from:0,to:records.count,by:4096) {
                try Task.checkCancellation()
                var buffer = Data(); buffer.reserveCapacity(min(4096,records.count-start)*64)
                for (localIndex,record) in records[start..<min(start+4096,records.count)].enumerated() {
                    let vertexID=start+localIndex
                    guard record.fields.allSatisfy(\.isFinite) else {passOneRejections.invalid += 1;continue}
                    guard ERP180GaussianMerger.validate(record,crop:cropID, preset: preset) else {
                        passOneRejections.geometry += 1
                        if simd_length(record.mean)>0 && (preset.views[cropID].rotation*record.mean).z<=0 {passOneRejections.back += 1}else{passOneRejections.crop += 1}
                        continue
                    }
                    var vertexBits=UInt64(vertexID).littleEndian;withUnsafeBytes(of:&vertexBits){buffer.append(contentsOf:$0)}
                    for f in record.fields { var bits = f.bitPattern.littleEndian; withUnsafeBytes(of: &bits) { buffer.append(contentsOf: $0) } }
                    validCounts[cropID] += 1;spooledCounts[cropID] += 1
                }
                try handle.write(contentsOf: buffer)
            }
        }
    }

    private func ensureComplete() throws {
        guard !finished, appended.allSatisfy({$0}), files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { throw ERP180MergeError.wrongCropCount }
        finished = true
    }

    private func readRecord(_ bytes: Data, offset: Int) -> ERP180LocalGaussian {
        func f(_ i: Int) -> Float {
            let start = offset + 8 + i * 4
            let bits = UInt32(bytes[start]) | UInt32(bytes[start+1]) << 8 | UInt32(bytes[start+2]) << 16 | UInt32(bytes[start+3]) << 24
            return Float(bitPattern: bits)
        }
        return ERP180LocalGaussian(x:f(0),y:f(1),z:f(2),fDC0:f(3),fDC1:f(4),fDC2:f(5),opacityLogit:f(6),scale0:f(7),scale1:f(8),scale2:f(9),rotW:f(10),rotX:f(11),rotY:f(12),rotZ:f(13))
    }

    private func readVertexID(_ bytes:Data,offset:Int)->Int {
        var value:UInt64=0
        for i in 0..<8 {value |= UInt64(bytes[offset+i]) << UInt64(i*8)}
        return Int(value)
    }

    private func merged(_ g: ERP180LocalGaussian, crop: Int, vertex: Int, alignment: ERP180Alignment,
                        mode: ERP180OwnershipMode, rejected: inout (invalid:Int,geometry:Int,ownership:Int,alpha:Int,back:Int,crop:Int,seam:Int)) -> ERP180MergedGaussian? {
        guard g.fields.allSatisfy(\.isFinite) else { rejected.invalid += 1; return nil }
        guard ERP180GaussianMerger.validate(g,crop:crop, preset: preset) else {
            rejected.geometry += 1
            if simd_length(g.mean)>0 && (preset.views[crop].rotation*g.mean).z<=0 {rejected.back += 1}else{rejected.crop += 1}
            return nil
        }
        let p = preset.views[crop].rotation*g.mean, radius = simd_length(p)
        guard radius > 0 else {rejected.ownership += 1;return nil}
        guard let own = ERP180GaussianMerger.ownership(direction:p/radius,maps:alignment.aligned,mode:mode, preset: preset) else {rejected.ownership += 1;return nil}
        if own.depthConflictFallback {rejected.seam += 1}
        guard let idx=own.candidates.firstIndex(of:crop), own.weights[idx] > 0 else { rejected.ownership += 1; return nil }
        let alpha = -expm1(own.weights[idx] * log1p(-min(g.alpha, 0.9999)))
        guard alpha >= ERP180Spec.alphaMin else { rejected.alpha += 1; return nil }
        guard let transformed = alignment.transform(g, crop: crop, preset: preset) else { rejected.geometry += 1; return nil }
        let a=max(ERP180Spec.epsilonAlpha,min(1-ERP180Spec.epsilonAlpha,alpha))
        let out=ERP180LocalGaussian(x:transformed.x,y:transformed.y,z:transformed.z,fDC0:transformed.fDC0,fDC1:transformed.fDC1,fDC2:transformed.fDC2,
          opacityLogit:Float(ERP180LocalGaussian.logit(a)),scale0:transformed.scale0,scale1:transformed.scale1,scale2:transformed.scale2,
          rotW:transformed.rotW,rotX:transformed.rotX,rotY:transformed.rotY,rotZ:transformed.rotZ)
        return .init(gaussian:out,cropID:crop,vertexID:vertex,alpha:alpha,preFeatherLogit:g.opacityLogit)
    }

    /// Convenience for small tests and consumers that need an in-memory result.
    public func finish(mode: ERP180OwnershipMode = .feathered, maxSplats: Int? = nil) throws -> (records:[ERP180MergedGaussian], diagnostics:ERP180MergeDiagnostics) {
        try ensureComplete()
        let alignment = ERP180Alignment(maps: maps, preset: preset, coarse: coarse)
        let scales = alignment.diagnostics
        var rejected=(invalid:passOneRejections.invalid,geometry:passOneRejections.geometry,ownership:0,alpha:0,back:passOneRejections.back,crop:passOneRejections.crop,seam:0), values=[ERP180MergedGaussian]()
        for crop in 0..<preset.viewCount {
            let data=try Data(contentsOf:files[crop])
            for i in 0..<spooledCounts[crop] {
                let offset=i*64,vertex=readVertexID(data,offset:offset)
                if let value=merged(readRecord(data,offset:offset),crop:crop,vertex:vertex,alignment:alignment,mode:mode,rejected:&rejected) { values.append(value) }
            }
        }
        let preBudget=values.count
        if let m=maxSplats,m>0,values.count>m { var heap=[ERP180MergedGaussian]();for value in values{ERP180GaussianMerger.retainTop(value,in:&heap,limit:m)};values=heap }
        values.sort{$0.cropID == $1.cropID ? $0.vertexID<$1.vertexID : $0.cropID<$1.cropID}
        guard !values.isEmpty else{throw ERP180MergeError.noValidOutput}
        var retained=Array(repeating:0,count: preset.viewCount);values.forEach{retained[$0.cropID]+=1}
        return(values,ERP180MergeDiagnostics(scales:scales,inputCounts:counts,validatedCounts:validCounts,retainedCounts:retained,rejectedInvalid:rejected.invalid,rejectedGeometry:rejected.geometry,rejectedOwnership:rejected.ownership,rejectedAlpha:rejected.alpha,rejectedBackHemisphere:rejected.back,rejectedSourceCrop:rejected.crop,seamConflictFallbacks:rejected.seam,budgetPruned:preBudget-values.count,preBudgetCount:preBudget,postBudgetCount:values.count,ownershipMode:mode))
    }

    /// Bounded output path. Uncapped vertices are written to a temporary body as
    /// each crop is read, then copied behind the final count-bearing PLY header.
    public func finish(toPLYURL plyURL: URL, sourceImage: String, mode: ERP180OwnershipMode = .feathered,
                       maxSplats: Int? = nil) throws -> ERP180MergeDiagnostics {
        try ensureComplete()
        defer { try? FileManager.default.removeItem(at: directory) }
        let alignment = ERP180Alignment(maps: maps, preset: preset, coarse: coarse)
        let scales = alignment.diagnostics
        var rejected=(invalid:passOneRejections.invalid,geometry:passOneRejections.geometry,ownership:0,alpha:0,back:passOneRejections.back,crop:passOneRejections.crop,seam:0), retained=Array(repeating:0,count: preset.viewCount)
        let bodyURL=directory.appendingPathComponent("vertices.bin")
        _ = FileManager.default.createFile(atPath:bodyURL.path,contents:Data())
        let body=try FileHandle(forWritingTo:bodyURL); defer{try? body.close()}
        var capped=[ERP180MergedGaussian](), preBudget=0
        var outputBatch=Data();outputBatch.reserveCapacity(4096*56);var batchRecords=0
        for crop in 0..<preset.viewCount {
            let input=try FileHandle(forReadingFrom:files[crop]); defer{try? input.close()}
            var scanned=0
            while scanned < spooledCounts[crop] {
                try Task.checkCancellation()
                let bytes=try input.read(upToCount:min(64*4096,(spooledCounts[crop]-scanned)*64)) ?? Data()
                guard !bytes.isEmpty,bytes.count % 64 == 0 else{throw ERP180MergeError.invalidPLY}
                for offset in stride(from:0,to:bytes.count,by:64) {
                    let vertex=readVertexID(bytes,offset:offset)
                    if let value=merged(readRecord(bytes,offset:offset),crop:crop,vertex:vertex,alignment:alignment,mode:mode,rejected:&rejected) {
                        preBudget += 1
                        if let limit=maxSplats,limit>0 {
                            ERP180GaussianMerger.retainTop(value,in:&capped,limit:limit)
                        } else {
                            try appendVertex(value.gaussian,to:&outputBatch)
                            batchRecords += 1
                            retained[crop] += 1
                            if batchRecords==4096 {try body.write(contentsOf:outputBatch);outputBatch.removeAll(keepingCapacity:true);batchRecords=0}
                        }
                    }
                    scanned += 1
                }
            }
        }
        if maxSplats != nil, maxSplats! > 0 {
            capped.sort{$0.cropID == $1.cropID ? $0.vertexID<$1.vertexID : $0.cropID<$1.cropID}
            try body.truncate(atOffset:0); try body.seek(toOffset:0)
            outputBatch.removeAll(keepingCapacity:true);batchRecords=0
            for value in capped {
                if batchRecords == 0 { try Task.checkCancellation() }
                try appendVertex(value.gaussian,to:&outputBatch);batchRecords += 1;retained[value.cropID]+=1
                if batchRecords==4096 {try body.write(contentsOf:outputBatch);outputBatch.removeAll(keepingCapacity:true);batchRecords=0}
            }
        }
        if !outputBatch.isEmpty {try body.write(contentsOf:outputBatch)}
        try body.synchronize()
        let total=retained.reduce(0,+);guard total>0 else{throw ERP180MergeError.noValidOutput}
        var header="ply\nformat binary_little_endian 1.0\nelement vertex \(total)\n"
        for property in ["x","y","z","f_dc_0","f_dc_1","f_dc_2","opacity","scale_0","scale_1","scale_2","rot_0","rot_1","rot_2","rot_3"] {header += "property float \(property)\n"}
        header += "end_header\n"
        _ = FileManager.default.createFile(atPath:plyURL.path,contents:Data())
        let out=try FileHandle(forWritingTo:plyURL)
        defer { try? out.close() }
        try out.truncate(atOffset:0);try out.write(contentsOf:Data(header.utf8))
        let reader=try FileHandle(forReadingFrom:bodyURL)
        defer { try? reader.close() }
        while let chunk=try reader.read(upToCount:1024*1024),!chunk.isEmpty {
            try Task.checkCancellation()
            try out.write(contentsOf:chunk)
        }
        try reader.close();try out.close()
        let sidecar=plyURL.deletingPathExtension().appendingPathExtension("camera.json")
        try ERP180GaussianMerger.cameraJSON(sourceImage:sourceImage, preset: preset).write(to:sidecar,options:.atomic)
        let post=retained.reduce(0,+)
        return ERP180MergeDiagnostics(scales:scales,inputCounts:counts,validatedCounts:validCounts,retainedCounts:retained,rejectedInvalid:rejected.invalid,rejectedGeometry:rejected.geometry,rejectedOwnership:rejected.ownership,rejectedAlpha:rejected.alpha,rejectedBackHemisphere:rejected.back,rejectedSourceCrop:rejected.crop,seamConflictFallbacks:rejected.seam,budgetPruned:max(0,preBudget-post),preBudgetCount:preBudget,postBudgetCount:post,ownershipMode:mode)
    }

    private func appendVertex(_ g:ERP180LocalGaussian,to data:inout Data)throws {
        let fields=g.fields
        guard fields.allSatisfy(\.isFinite) else{throw ERP180MergeError.invalidPLY}
        let norm=hypot(hypot(Double(g.rotW),Double(g.rotX)),hypot(Double(g.rotY),Double(g.rotZ)))
        guard abs(norm-1)<=1e-5 else{throw ERP180MergeError.invalidPLY}
        for f in fields {var bits=f.bitPattern.littleEndian;withUnsafeBytes(of:&bits){data.append(contentsOf:$0)}}
    }
}
