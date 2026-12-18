#if os(visionOS)
import Metal
import RealityKit
import SplatCore
import SwiftUI

/// Displays the baked 2D SHARP scene through a rounded portal in the photo window.
struct SharpPortalRealityView: View {
    let portal: BakedSharpPortal
    private var asset: PortalLayerAsset { portal.asset }
    var initialYawDegrees: Float = 0
    var initialPitchDegrees: Float = 0
    var onFailure: ((String) -> Void)?

    @State private var root: Entity?
    @State private var buildGeneration = UUID()

    var body: some View {
        GeometryReader3D { geometry in
            RealityView { content in
                let generation = UUID()
                buildGeneration = generation
                do {
                    let sceneRoot = try await makeScene()
                    guard !Task.isCancelled, buildGeneration == generation else {
                        sceneRoot.removeFromParent()
                        return
                    }
                    root = sceneRoot
                    content.add(sceneRoot)
                    fit(sceneRoot, content: content, geometry: geometry)
                } catch {
                    guard !Task.isCancelled, buildGeneration == generation else { return }
                    onFailure?(error.localizedDescription)
                }
            } update: { content in
                if let root {
                    fit(root, content: content, geometry: geometry)
                    applyOrientation(to: root)
                }
            }
            .onChange(of: initialYawDegrees) { _, _ in
                if let root { applyOrientation(to: root) }
            }
            .onChange(of: initialPitchDegrees) { _, _ in
                if let root { applyOrientation(to: root) }
            }
        }
        // Keep real 3D depth in the native photo window; a surrounding 2D
        // GeometryReader otherwise proposes a zero-depth RealityView.
        .frame(depth: 540)
        .onDisappear {
            buildGeneration = UUID()
            root?.removeFromParent()
            root = nil
        }
    }

    @MainActor
    private func makeScene() async throws -> Entity {
        try Task.checkCancellation()
        let device = asset.colorAtlas.device
        guard asset.colorAtlas.pixelFormat == .rgba16Float,
              let commandQueue = device.makeCommandQueue() else {
            throw PortalViewError.unsupportedAtlas
        }
        let root = Entity()
        let world = Entity()
        world.components.set(WorldComponent())
        root.addChild(world)

        let aperture = ModelEntity(
            mesh: .generatePlane(
                width: asset.portalWidthMeters,
                height: asset.portalHeightMeters,
                cornerRadius: min(asset.portalWidthMeters, asset.portalHeightMeters) * 0.09
            ),
            materials: [PortalMaterial()]
        )
        aperture.components.set(PortalComponent(
            target: world,
            clippingMode: .plane(.positiveZ),
            crossingMode: .disabled
        ))
        root.addChild(aperture)

        let portalCenter = apertureCenter(in: asset)
        let sortGroup = ModelSortGroup()
        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.mipFilter = .notMipmapped
        samplerDesc.maxAnisotropy = 1
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        let depths = Array(Set(asset.tiles.map(\.centerDepthMeters))).sorted(by: >)
        if let farthest = depths.first, let image = portal.backdropImage,
           let backdrop = try? await makeBackdrop(image, depth: farthest + 0.05, sampler: samplerDesc) {
            backdrop.components.set(ModelSortGroupComponent(group: sortGroup, order: 0))
            world.addChild(backdrop)
        }
        try Task.checkCancellation()
        let colorTexture = try await makeStraightAlphaTexture(
            from: asset.colorAtlas, pageStride: asset.atlasPageStride,
            device: device, commandQueue: commandQueue, feather: !world.children.isEmpty
        )
        try Task.checkCancellation()
        var material = UnlitMaterial()
        material.color = .init(texture: .init(colorTexture, sampler: .init(samplerDesc)))
        material.blending = .transparent(opacity: .init(scale: 1))
        // Each depth layer is explicitly submitted back-to-front. Disable depth
        // writes/tests so one translucent layer cannot hide a later layer.
        material.readsDepth = false
        material.writesDepth = false

        for (order, depth) in depths.enumerated() {
            try Task.checkCancellation()
            let tiles = asset.tiles.filter { $0.centerDepthMeters == depth }
            guard !tiles.isEmpty else { continue }
            let mesh = try makeTileMesh(tiles, apertureCenter: portalCenter)
            let layer = ModelEntity(mesh: mesh, materials: [material])
            layer.components.set(ModelSortGroupComponent(group: sortGroup, order: Int32(order + 1)))
            world.addChild(layer)
        }

        applyOrientation(to: root)
        return root
    }

    /// The middle third spans the capture frustum. Beyond it the shared
    /// clamp-to-edge sampler extends the nearest blurred edge color.
    private func makeBackdrop(_ image: CGImage, depth: Float,
                              sampler: MTLSamplerDescriptor) async throws -> ModelEntity {
        let camera = asset.camera
        let x = 1.5 * depth * Float(camera.imageWidth) / camera.fx
        let y = 1.5 * depth * Float(camera.imageHeight) / camera.fy
        let z = asset.apertureDepthMeters - depth
        var mesh = MeshDescriptor(name: "SHARP portal backdrop")
        mesh.positions = MeshBuffers.Positions([
            SIMD3(-x, -y, z), SIMD3(x, -y, z), SIMD3(x, y, z), SIMD3(-x, y, z)
        ])
        mesh.textureCoordinates = MeshBuffers.TextureCoordinates([
            SIMD2(-1, -1), SIMD2(2, -1), SIMD2(2, 2), SIMD2(-1, 2)
        ])
        mesh.primitives = .triangles([0, 1, 2, 0, 2, 3])
        let texture = try await TextureResource(image: image, options: .init(semantic: .color, mipmapsMode: .none))
        var material = UnlitMaterial()
        material.color = .init(texture: .init(texture, sampler: .init(sampler)))
        material.readsDepth = false
        material.writesDepth = false
        return try ModelEntity(mesh: MeshResource.generate(from: [mesh]), materials: [material])
    }

    /// Metal atlas coordinates have v=0 at the top; RealityKit mesh UVs have
    /// v=0 at the bottom. This mesh explicitly applies the one required V flip.
    @MainActor
    private func makeTileMesh(_ tiles: [PortalLayerTile], apertureCenter: SIMD2<Float>) throws -> MeshResource {
        var positions: [SIMD3<Float>] = []
        var textureCoordinates: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        positions.reserveCapacity(tiles.count * 4)
        textureCoordinates.reserveCapacity(tiles.count * 4)
        indices.reserveCapacity(tiles.count * 6)

        for tile in tiles {
            let left = tile.minBoundsMeters.x - apertureCenter.x
            let right = tile.maxBoundsMeters.x - apertureCenter.x
            let bottom = tile.minBoundsMeters.y - apertureCenter.y
            let top = tile.maxBoundsMeters.y - apertureCenter.y
            // Capture geometry is X-right/Y-up and lies at z=-depth. Translate
            // it by apertureDepth so the rounded opening sits on z=0.
            let z = asset.apertureDepthMeters - tile.centerDepthMeters
            let u0 = tile.uvOrigin.x
            let v0 = tile.uvOrigin.y
            let u1 = u0 + tile.uvSize.x
            let v1 = v0 + tile.uvSize.y
            let first = UInt32(positions.count)

            // Counter-clockwise from the viewer (+Z): bottom-left, bottom-right,
            // top-right, top-left. X is never reflected.
            positions.append(contentsOf: [
                SIMD3(left, bottom, z), SIMD3(right, bottom, z),
                SIMD3(right, top, z), SIMD3(left, top, z)
            ])
            // The export's Metal UVs map top-left to (u0,v0) and bottom-right
            // to (u1,v1). RealityKit's bottom-left UV origin requires 1-v.
            textureCoordinates.append(contentsOf: [
                SIMD2(u0, 1 - v1), SIMD2(u1, 1 - v1),
                SIMD2(u1, 1 - v0), SIMD2(u0, 1 - v0)
            ])
            indices.append(contentsOf: [first, first + 1, first + 2,
                                        first, first + 2, first + 3])
        }

        var descriptor = MeshDescriptor(name: "SHARP portal depth layer")
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(textureCoordinates)
        descriptor.primitives = .triangles(indices)
        return try MeshResource.generate(from: [descriptor])
    }

    /// Derive the opening's off-axis center from the asset's fitted frustum.
    /// Its width/height encode SplatWindow's inset fraction, avoiding a second
    /// hard-coded inset value here.
    private func apertureCenter(in asset: PortalLayerAsset) -> SIMD2<Float> {
        let camera = asset.camera
        let insetScale = asset.portalWidthMeters /
            (asset.apertureDepthMeters * Float(camera.imageWidth) / camera.fx)
        return SIMD2(
            (Float(camera.imageWidth) * 0.5 - camera.cx) / camera.fx * asset.apertureDepthMeters * insetScale,
            (camera.cy - Float(camera.imageHeight) * 0.5) / camera.fy * asset.apertureDepthMeters * insetScale
        )
    }

    private func applyOrientation(to entity: Entity) {
        entity.orientation = GalleryViewerPreferences.pairedOrientation(
            yawDegrees: initialYawDegrees,
            pitchDegrees: initialPitchDegrees
        )
    }

    private func fit(_ entity: Entity, content: RealityViewContent, geometry: GeometryProxy3D) {
        let bounds = content.convert(geometry.frame(in: .local), from: .local, to: content)
        guard bounds.extents.x > 0, bounds.extents.y > 0,
              asset.portalWidthMeters > 0, asset.portalHeightMeters > 0 else { return }
        let scale = min(bounds.extents.x / asset.portalWidthMeters,
                        bounds.extents.y / asset.portalHeightMeters)
        entity.scale = SIMD3(repeating: scale)
        entity.position = SIMD3(bounds.center.x, bounds.center.y, 0)
    }

    /// RealityKit's UnlitMaterial transparent blend uses straight-alpha source
    /// color. Convert the export's premultiplied atlas on the GPU, then blit the
    /// result into a shader-read-only LowLevelTexture for TextureResource.
    @MainActor
    private func makeStraightAlphaTexture(from source: any MTLTexture,
                                          pageStride: Int,
                                          device: any MTLDevice,
                                          commandQueue: any MTLCommandQueue,
                                          feather: Bool) async throws -> TextureResource {
        let width = source.width
        let height = source.height
        let intermediateDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: source.pixelFormat, width: width, height: height, mipmapped: false
        )
        intermediateDescriptor.usage = [.shaderRead, .shaderWrite]
        intermediateDescriptor.storageMode = .private
        guard let intermediate = device.makeTexture(descriptor: intermediateDescriptor) else {
            throw PortalViewError.textureAllocation
        }
        let library = try await device.makeLibrary(source: Self.alphaConversionShader, options: nil)
        guard let function = library.makeFunction(name: "unpremultiplyAtlas") else {
            throw PortalViewError.shaderUnavailable
        }
        let pipeline = try await device.makeComputePipelineState(function: function)
        let descriptor = LowLevelTexture.Descriptor(
            textureType: .type2D,
            pixelFormat: source.pixelFormat,
            width: width,
            height: height,
            depth: 1,
            mipmapLevelCount: 1,
            arrayLength: 1,
            textureUsage: [.shaderRead]
        )
        let lowLevelTexture = try LowLevelTexture(descriptor: descriptor)
        // Export slots are sparse and sorted by depth, not by photo position.
        // UV origins point at the first interior texel center (after the guard).
        let columns = (width + pageStride - 1) / pageStride
        let rows = (height + pageStride - 1) / pageStride
        let atlasSize = SIMD2(Float(width), Float(height))
        let camera = asset.camera
        var photoSize = SIMD2(Float(camera.imageWidth), Float(camera.imageHeight))
        var slots = [SIMD4<Float>](repeating: .zero, count: feather ? columns * rows : 1)
        if feather {
            for tile in asset.tiles {
                let origin = tile.uvOrigin * atlasSize
                let slot = Int(origin.y) / pageStride * columns + Int(origin.x) / pageStride
                let start = SIMD2(Float(tile.tileX * 16), Float(tile.tileY * 16)) + 0.5
                slots[slot] = SIMD4(start.x, start.y, floor(origin.x), floor(origin.y))
            }
        } else {
            photoSize = .zero
        }
        guard let slotBuffer = device.makeBuffer(bytes: slots,
            length: slots.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared) else {
            throw PortalViewError.textureAllocation
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let compute = commandBuffer.makeComputeCommandEncoder() else {
            throw PortalViewError.commandBuffer
        }
        compute.setComputePipelineState(pipeline)
        compute.setTexture(source, index: 0)
        compute.setTexture(intermediate, index: 1)
        var strideParam = UInt32(max(pageStride, 1))
        compute.setBytes(&strideParam, length: MemoryLayout<UInt32>.stride, index: 0)
        compute.setBuffer(slotBuffer, offset: 0, index: 1)
        compute.setBytes(&photoSize, length: MemoryLayout<SIMD2<Float>>.stride, index: 2)
        let threads = MTLSize(width: 8, height: 8, depth: 1)
        let groups = MTLSize(width: (width + threads.width - 1) / threads.width,
                             height: (height + threads.height - 1) / threads.height,
                             depth: 1)
        compute.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
        compute.endEncoding()

        let destination = lowLevelTexture.replace(using: commandBuffer)
        guard let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw PortalViewError.commandBuffer
        }
        blit.copy(from: intermediate, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: destination, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            commandBuffer.addCompletedHandler { buffer in
                if buffer.status == .completed {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: buffer.error ?? PortalViewError.commandBuffer)
                }
            }
            commandBuffer.commit()
        }
        try Task.checkCancellation()
        return try await TextureResource(from: lowLevelTexture)
    }

    private static let alphaConversionShader = #"""
    #include <metal_stdlib>
    using namespace metal;

    kernel void unpremultiplyAtlas(
        texture2d<half, access::read> source [[texture(0)]],
        texture2d<half, access::write> destination [[texture(1)]],
        constant uint &pageStride [[buffer(0)]],
        device const float4 *slots [[buffer(1)]],
        constant float2 &photoSize [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= source.get_width() || gid.y >= source.get_height()) return;
        half4 pixel = source.read(gid);
        half alpha = pixel.a;
        if (alpha > half(0.000001)) {
            pixel.rgb = pixel.rgb / alpha;
        } else {
            // Dilate only one texel, bounded to the current tile slot, so
            // straight-alpha bilinear edge samples don't acquire a black fringe.
            uint2 cellMin = (gid / pageStride) * pageStride;
            uint2 cellMax = min(cellMin + uint2(pageStride - 1),
                                uint2(source.get_width() - 1, source.get_height() - 1));
            half3 edgeColor = half3(0.0);
            half bestAlpha = half(0.000001);
            for (int dy = -1; dy <= 1; ++dy) {
                for (int dx = -1; dx <= 1; ++dx) {
                    if (dx == 0 && dy == 0) continue;
                    int2 neighbor = int2(gid) + int2(dx, dy);
                    if (neighbor.x < int(cellMin.x) || neighbor.y < int(cellMin.y) ||
                        neighbor.x > int(cellMax.x) || neighbor.y > int(cellMax.y)) continue;
                    half4 sample = source.read(uint2(neighbor));
                    if (sample.a > bestAlpha) {
                        bestAlpha = sample.a;
                        edgeColor = sample.rgb / sample.a;
                    }
                }
            }
            pixel.rgb = edgeColor;
        }
        // Unpremultiply using the original alpha. Only fade coverage, never RGB.
        if (photoSize.x > 0.0f && alpha > 0.0h) {
            uint columns = (source.get_width() + pageStride - 1) / pageStride;
            uint2 cell = gid / pageStride;
            float4 slot = slots[cell.y * columns + cell.x];
            // A 16-pixel step includes a shared endpoint. Repeat that endpoint
            // in the guards and clip partial final tiles to the photo extent.
            float2 local = clamp(float2(gid) - slot.zw, 0.0f, 16.0f);
            float2 uv = saturate((slot.xy + local) / photoSize);
            float2 edge = min(uv, 1.0f - uv);
            pixel.a *= half(smoothstep(0.0f, 0.04f, min(edge.x, edge.y)));
        }
        destination.write(pixel, gid);
    }
    """#
}

private enum PortalViewError: LocalizedError {
    case unsupportedAtlas
    case textureAllocation
    case shaderUnavailable
    case commandBuffer

    var errorDescription: String? {
        switch self {
        case .unsupportedAtlas: "The SHARP portal atlas is unavailable or has an unsupported format."
        case .textureAllocation: "Couldn’t allocate the SHARP portal texture."
        case .shaderUnavailable: "Couldn’t prepare the SHARP portal texture converter."
        case .commandBuffer: "Couldn’t copy the SHARP portal texture on the GPU."
        }
    }
}
#endif
