#if os(visionOS)
import ARKit
import ImageIO
import Metal
import QuartzCore
import RealityKit
import SplatCore
import SwiftUI
import simd

struct SharpHemisphereImmersiveView: View {
    private let coordinator = ExperimentalSharpCoordinator.shared

    var body: some View {
        if let presentation = coordinator.hemispherePresentation {
            RealityView { content in
                content.add(presentation.origin)
            }
            .task { await presentation.load() }
            .onDisappear {
                presentation.clear()
                coordinator.hemisphereDisappeared(presentation)
            }
            .id(ObjectIdentifier(presentation))
        }
    }
}

@MainActor @Observable
final class SharpHemispherePresentation {
    // This is a regular world-space entity. Only opening and Recenter sample the device.
    let origin = Entity()
    private var asset: HemisphereLayerAsset?
    private var dome: Entity?
    private var session: ARKitSession?
    private var tracking: WorldTrackingProvider?
    private var upload: Task<Void, Never>?

    private var scale: Float = 1
    private var distance: Float = 0

    var scaleMultiplier: Float {
        get { scale }
        set {
            guard newValue.isFinite else { return }
            scale = min(4, max(0.25, newValue))
            dome?.scale = SIMD3(repeating: scale)
        }
    }

    var distanceOffsetMeters: Float {
        get { distance }
        set {
            guard newValue.isFinite else { return }
            distance = min(3, max(-0.25, newValue))
            dome?.position.z = -distance
        }
    }

    init(asset: HemisphereLayerAsset) {
        self.asset = asset
        origin.position = [0, 1.4, 0]
    }

    func load() async {
        guard asset != nil, upload == nil, dome == nil else { return }
        let task = Task {
            if WorldTrackingProvider.isSupported {
                let session = ARKitSession()
                let provider = WorldTrackingProvider()
                self.session = session
                do {
                    try await session.run([provider])
                    guard !Task.isCancelled else {
                        session.stop()
                        return
                    }
                    tracking = provider
                } catch {
                    // The default eye height still works without tracking.
                    session.stop()
                    self.session = nil
                }
            }
            guard !Task.isCancelled, let asset else { return }
            let positioned = capturePose()
            do {
                let root = try await SharpHemisphereRenderer.makeRoot(asset)
                guard !Task.isCancelled, self.asset != nil else { return }
                if let png = asset.sourceERPBackdropPNG,
                   let shell = try? await Self.makeBackdrop(png) {
                    root.addChild(shell)
                }
                guard !Task.isCancelled, self.asset != nil else { return }
                if !positioned { _ = capturePose() }
                root.scale = SIMD3(repeating: scaleMultiplier)
                root.position.z = -distanceOffsetMeters
                dome = root
                origin.addChild(root)
            } catch {
                if !Task.isCancelled { ExperimentalSharpCoordinator.shared.hemisphereFailed(self) }
            }
        }
        upload = task
        await task.value
        upload = nil
    }

    // Match SplatCore's archive shader on the forward half only. Opaque
    // geometry draws before the transparent, depth-independent face layers.
    private static func makeBackdrop(_ png: Data) async throws -> ModelEntity? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let texture = try await TextureResource(image: image,
            options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll))
        try Task.checkCancellation()
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .linear
        sampler.magFilter = .linear
        sampler.mipFilter = .linear
        sampler.sAddressMode = .clampToEdge
        sampler.tAddressMode = .clampToEdge
        var material = UnlitMaterial()
        material.color = .init(texture: .init(texture, sampler: .init(sampler)))
        material.blending = .opaque
        material.writesDepth = false
        material.readsDepth = false

        let segments = 128
        var positions: [SIMD3<Float>] = []
        var uv: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        for row in 0...segments {
            let v = Float(row) / Float(segments)
            let latitude = Float.pi * (0.5 - v)
            let ring: Float = row == 0 || row == segments ? 0 : cos(latitude)
            for column in 0...segments {
                let u = Float(column) / Float(segments)
                let longitude = Float.pi * (u - 0.5)
                let z: Float = column == 0 || column == segments ? 0 : -ring * cos(longitude)
                positions.append(90 * SIMD3(ring * sin(longitude), sin(latitude), z))
                uv.append([u, 1 - v])
                guard row < segments, column < segments else { continue }
                let a = UInt32(row * (segments + 1) + column)
                let b = a + UInt32(segments + 1)
                if row > 0 { indices += [a, b, a + 1] }
                if row < segments - 1 { indices += [a + 1, b, b + 1] }
            }
        }
        var mesh = MeshDescriptor(name: "Source ERP hemisphere")
        mesh.positions = MeshBuffers.Positions(positions)
        mesh.textureCoordinates = MeshBuffers.TextureCoordinates(uv)
        mesh.primitives = .triangles(indices)
        return try ModelEntity(mesh: MeshResource.generate(from: [mesh]), materials: [material])
    }

    private func capturePose() -> Bool {
        guard let tracking, tracking.state == .running,
              let anchor = tracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()),
              anchor.isTracked else { return false }
        let pose = anchor.originFromAnchorTransform
        let back = pose.columns.2
        guard hypot(back.x, back.z) > 0.001 else { return false }
        origin.position = [pose.columns.3.x, pose.columns.3.y, pose.columns.3.z]
        origin.orientation = simd_quatf(angle: atan2(back.x, back.z), axis: [0, 1, 0])
        return true
    }

    func recenter(resetDistance: Bool) {
        if resetDistance { distanceOffsetMeters = 0 }
        _ = capturePose()
    }

    func reset() {
        scaleMultiplier = 1
        recenter(resetDistance: true)
    }

    func waitForUpload() async {
        await upload?.value
    }

    func clear() {
        upload?.cancel()
        session?.stop()
        session = nil
        tracking = nil
        dome?.removeFromParent()
        dome = nil
        asset = nil
    }
}
#endif
