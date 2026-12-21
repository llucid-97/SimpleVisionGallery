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
    let beforeUpload: () throws -> Void
    let onFinish: (ExperimentalSharpDiagnostics.Result, Double) -> Void
    var onFailure: ((String) -> Void)?

    @State private var root: Entity?
    @State private var buildGeneration = UUID()

    var body: some View {
        GeometryReader3D { geometry in
            RealityView { content in
                let generation = UUID()
                buildGeneration = generation
                var result = ExperimentalSharpDiagnostics.Result.cancelled
                var uploadMs = 0.0
                var failure: String?
                defer {
                    if buildGeneration == generation {
                        onFinish(result, uploadMs)
                        if let failure { onFailure?(failure) }
                    }
                }
                do {
                    try beforeUpload()
                    guard buildGeneration == generation else { return }
                    let sceneRoot = try await makeScene { uploadMs = $0 }
                    guard !Task.isCancelled, buildGeneration == generation else {
                        sceneRoot.removeFromParent()
                        return
                    }
                    root = sceneRoot
                    content.add(sceneRoot)
                    fit(sceneRoot, content: content, geometry: geometry)
                    result = .success
                } catch {
                    guard !Task.isCancelled, buildGeneration == generation else { return }
                    guard !(error is CancellationError) else { return }
                    result = .failed
                    failure = error.localizedDescription
                }
            } update: { content in
                if let root {
                    fit(root, content: content, geometry: geometry)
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
            onFinish(.cancelled, 0)
        }
    }

    @MainActor
    private func makeScene(onUpload: (Double) -> Void) async throws -> Entity {
        try Task.checkCancellation()
        guard !asset.tiles.isEmpty else { throw PortalViewError.emptyScene }
        let device = asset.colorAtlas.device
        guard let commandQueue = device.makeCommandQueue() else {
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
        let mipLevels = asset.atlasPageStride.isMultiple(of: 2)
            ? min(2, asset.maxSafeMipLevels, asset.colorAtlas.mipmapLevelCount) : 1
        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.mipFilter = .notMipmapped
        samplerDesc.maxAnisotropy = 1
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        let tilesByDepth = Dictionary(grouping: asset.tiles, by: \.centerDepthMeters)
        let minCornerZ = asset.tiles.lazy.map { tile in
            min(tile.bottomLeftMeters.z, tile.bottomRightMeters.z, tile.topRightMeters.z, tile.topLeftMeters.z)
        }.min()
        if let minCornerZ, let image = portal.backdropImage,
           let backdrop = try? await makeBackdrop(image, depth: -minCornerZ + 0.05, sampler: samplerDesc) {
            backdrop.components.set(ModelSortGroupComponent(group: sortGroup, order: 0))
            world.addChild(backdrop)
        }
        try Task.checkCancellation()
        let (colorTexture, usedMipLevels): (TextureResource, Int)
        do {
            let start = ContinuousClock.now
            defer { onUpload(ExperimentalSharpDiagnostics.elapsed(since: start)) }
            (colorTexture, usedMipLevels) = try await Self.makeStraightAlphaTexture(
                from: asset.colorAtlas, pageStride: asset.atlasPageStride, requestedMipLevels: mipLevels,
                camera: asset.camera, tiles: asset.tiles,
                device: device, commandQueue: commandQueue, feather: !world.children.isEmpty
            )
        }
        try Task.checkCancellation()
        var material = UnlitMaterial()
        samplerDesc.mipFilter = usedMipLevels > 1 ? .linear : .notMipmapped
        material.color = .init(texture: .init(colorTexture, sampler: .init(samplerDesc)))
        material.blending = .transparent(opacity: .init(scale: 1))
        // Each depth layer is explicitly submitted back-to-front. Disable depth
        // writes/tests so one translucent layer cannot hide a later layer.
        material.readsDepth = false
        material.writesDepth = false

        for (order, layerTiles) in tilesByDepth.sorted(by: { $0.key > $1.key }).enumerated() {
            try Task.checkCancellation()
            let tiles = layerTiles.value
            let mesh = try Self.makeTileMesh(tiles, translation: SIMD3(-portalCenter.x, -portalCenter.y,
                                                                      asset.apertureDepthMeters))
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
    fileprivate static func makeTileMesh(_ tiles: [PortalLayerTile],
                                         translation: SIMD3<Float>, preserveCorners: Bool = false) throws -> MeshResource {
        var positions: [SIMD3<Float>] = []
        var textureCoordinates: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        positions.reserveCapacity(tiles.count * 4)
        textureCoordinates.reserveCapacity(tiles.count * 4)
        indices.reserveCapacity(tiles.count * 6)

        // Independent plane fits can disagree along a shared edge. Off-axis
        // that exposes the backdrop. Average positions within this depth layer
        // only, keeping separate vertices for the unrelated atlas UVs.
        var corners: [SIMD2<Int>: SIMD4<Float>] = [:]
        if !preserveCorners { corners.reserveCapacity(tiles.count) }
        for tile in tiles where !preserveCorners {
            let x = tile.tileX, y = tile.tileY
            corners[[x, y], default: .zero] += SIMD4(tile.topLeftMeters, 1)
            corners[[x + 1, y], default: .zero] += SIMD4(tile.topRightMeters, 1)
            corners[[x, y + 1], default: .zero] += SIMD4(tile.bottomLeftMeters, 1)
            corners[[x + 1, y + 1], default: .zero] += SIMD4(tile.bottomRightMeters, 1)
        }
        func position(_ x: Int, _ y: Int) -> SIMD3<Float> {
            // Every lookup corresponds to a corner accumulated above.
            let sum = corners[[x, y]]!
            return SIMD3(sum.x, sum.y, sum.z) / sum.w + translation
        }
        for tile in tiles {
            let x = tile.tileX, y = tile.tileY
            let u0 = tile.uvOrigin.x
            let v0 = tile.uvOrigin.y
            let u1 = u0 + tile.uvSize.x
            let v1 = v0 + tile.uvSize.y
            let first = UInt32(positions.count)

            // Counter-clockwise from the viewer (+Z): bottom-left, bottom-right,
            // top-right, top-left. Keep separate indices for the UV seam.
            // Hemisphere exports already weld across faces. A second per-face
            // average could move one side of a shared cube edge.
            positions.append(contentsOf: preserveCorners ? [
                tile.bottomLeftMeters, tile.bottomRightMeters, tile.topRightMeters, tile.topLeftMeters
            ] : [
                position(x, y + 1), position(x + 1, y + 1),
                position(x + 1, y), position(x, y)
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

    // MainActor serializes access. Leave the compilation running when an
    // individual RealityView disappears so the replacement can reuse it.
    // This cache is scoped to the single alphaConversionShader library below.
    @MainActor private static var alphaPipelines: [UInt64: Task<any MTLComputePipelineState, Error>] = [:]

    @MainActor
    private static func alphaPipeline(for device: any MTLDevice) async throws -> any MTLComputePipelineState {
        let key = device.registryID
        if let pending = alphaPipelines[key] { return try await pending.value }
        let compile = Task {
            let library = try await device.makeLibrary(source: alphaConversionShader, options: nil)
            guard let function = library.makeFunction(name: "unpremultiplyAtlas") else {
                throw PortalViewError.shaderUnavailable
            }
            return try await device.makeComputePipelineState(function: function)
        }
        alphaPipelines[key] = compile
        do {
            return try await compile.value
        } catch {
            alphaPipelines[key] = nil
            throw error
        }
    }

    /// RealityKit's UnlitMaterial transparent blend uses straight-alpha source
    /// color. Convert directly into RealityKit’s replacement texture when writable.
    @MainActor
    fileprivate static func makeStraightAlphaTexture(from source: any MTLTexture,
                                          pageStride: Int, requestedMipLevels: Int,
                                          camera: SharpCamera, tiles: [PortalLayerTile],
                                          device: any MTLDevice,
                                          commandQueue: any MTLCommandQueue,
                                          feather: Bool) async throws -> (texture: TextureResource, usedMipLevels: Int) {
        let width = source.width
        let height = source.height
        guard requestedMipLevels > 0 else { throw PortalViewError.unsupportedAtlas }
        let outputFormat: MTLPixelFormat
        switch source.pixelFormat {
        case .rgba16Float, .rgba8Unorm, .rgba8Unorm_srgb:
            // Preserve the transfer function. Metal decodes on read and encodes
            // on write for sRGB, so RealityKit filters in linear light. Untagged
            // UNORM is linear and loses most of the codes near black.
            outputFormat = source.pixelFormat
        default:
            throw PortalViewError.unsupportedAtlas
        }
        let pipeline = try await Self.alphaPipeline(for: device)
        try Task.checkCancellation()
        var descriptor = LowLevelTexture.Descriptor(
            textureType: .type2D,
            pixelFormat: outputFormat,
            width: width,
            height: height,
            depth: 1,
            mipmapLevelCount: requestedMipLevels,
            arrayLength: 1,
            textureUsage: [.shaderRead, .shaderWrite]
        )
        let lowLevelTexture: LowLevelTexture
        do {
            lowLevelTexture = try LowLevelTexture(descriptor: descriptor)
        } catch {
            descriptor.textureUsage = [.shaderRead]
            lowLevelTexture = try LowLevelTexture(descriptor: descriptor)
        }
        // Export slots are sparse and sorted by depth, not by photo position.
        // UV origins point at the first interior texel center (after the guard).
        let columns = (width + pageStride - 1) / pageStride
        let rows = (height + pageStride - 1) / pageStride
        let atlasSize = SIMD2(Float(width), Float(height))
        var photoSize = SIMD2(Float(camera.imageWidth), Float(camera.imageHeight))
        var photoOrigins = [SIMD2<Float>](repeating: .zero, count: feather ? columns * rows : 1)
        if feather {
            for tile in tiles {
                let origin = tile.uvOrigin * atlasSize
                let slot = Int(origin.y) / pageStride * columns + Int(origin.x) / pageStride
                photoOrigins[slot] = SIMD2(Float(tile.tileX * 16), Float(tile.tileY * 16))
            }
        } else {
            photoSize = .zero
        }
        guard let slotBuffer = device.makeBuffer(bytes: photoOrigins,
            length: photoOrigins.count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared) else {
            throw PortalViewError.textureAllocation
        }
        guard let commandBuffer = commandQueue.makeCommandBuffer() else { throw PortalViewError.commandBuffer }
        let destination = lowLevelTexture.replace(using: commandBuffer)
        let actualMipLevels = min(requestedMipLevels, destination.mipmapLevelCount)
        guard actualMipLevels > 0, destination.pixelFormat == outputFormat,
              destination.width == width, destination.height == height else {
            throw PortalViewError.unsupportedAtlas
        }

        func views(of texture: any MTLTexture) -> [any MTLTexture] {
            (0..<actualMipLevels).compactMap { level in
                texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: .type2D,
                                        levels: level..<(level + 1), slices: 0..<1)
            }
        }
        var outputs = destination.usage.contains(.shaderWrite) ? views(of: destination) : []
        let directWrite = outputs.count == actualMipLevels
        var intermediate: (any MTLTexture)?
        if !directWrite {
            let fallback = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: outputFormat, width: width, height: height, mipmapped: false
            )
            fallback.mipmapLevelCount = actualMipLevels
            fallback.usage = [.shaderRead, .shaderWrite]
            fallback.storageMode = .private
            guard let texture = device.makeTexture(descriptor: fallback) else { throw PortalViewError.textureAllocation }
            intermediate = texture
            outputs = views(of: texture)
            guard outputs.count == actualMipLevels else { throw PortalViewError.textureAllocation }
        }
        guard let compute = commandBuffer.makeComputeCommandEncoder() else { throw PortalViewError.commandBuffer }
        compute.setComputePipelineState(pipeline)
        compute.setBuffer(slotBuffer, offset: 0, index: 1)
        compute.setBytes(&photoSize, length: MemoryLayout<SIMD2<Float>>.stride, index: 2)
        compute.setTexture(source, index: 0)
        var compact: UInt32 = source.pixelFormat == .rgba8Unorm_srgb ? 1 : 0
        compute.setBytes(&compact, length: MemoryLayout<UInt32>.size, index: 3)
        let threads = MTLSize(width: 8, height: 8, depth: 1)
        for level in 0..<actualMipLevels {
            let output = outputs[level]
            compute.setTexture(output, index: 1)
            var layout = SIMD2(UInt32(pageStride >> level), UInt32(level))
            compute.setBytes(&layout, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
            let groups = MTLSize(width: (output.width + threads.width - 1) / threads.width,
                                 height: (output.height + threads.height - 1) / threads.height, depth: 1)
            compute.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
        }
        compute.endEncoding()

        if let intermediate {
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { throw PortalViewError.commandBuffer }
            for level in 0..<actualMipLevels {
                let size = MTLSize(width: outputs[level].width, height: outputs[level].height, depth: 1)
                blit.copy(from: intermediate, sourceSlice: 0, sourceLevel: level,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: size,
                          to: destination, destinationSlice: 0, destinationLevel: level,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            }
            blit.endEncoding()
        }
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
        return (try await TextureResource(from: lowLevelTexture), actualMipLevels)
    }

    private static let alphaConversionShader = #"""
    #include <metal_stdlib>
    using namespace metal;

    // A compact texel may have nonzero RGB even when coverage rounded
    // to zero. Do not let that energy leak into a partially covered mip.
    inline float4 tap(texture2d<float, access::read> source, uint2 p, bool compact) {
        float4 c = source.read(p);
        if (compact) c.rgb = min(c.rgb, c.a);
        return c;
    }

    inline float4 straightTap(texture2d<float, access::read> source, uint2 gid,
                              uint pageStride, bool compact) {
        float4 pixel = tap(source, gid, compact);
        float alpha = pixel.a;
        float4 color = pixel;
        // At 1..16 alpha codes a single RGB code can dominate straight
        // color. Pool coverage locally for these taps and for transparent
        // edge dilation. Keep the original coverage, even at zero.
        if (alpha <= (compact ? 16.5f / 255.0f : 1e-6f)) {
            uint2 start = (gid / pageStride) * pageStride;
            uint2 end = min(start + pageStride - 1, uint2(source.get_width(), source.get_height()) - 1);
            // Base samples 2...18 include the shared endpoint. Guards
            // 0,1 and 19...21 must use the same neighborhood as their copy.
            if (pageStride == 22 && all(end - start == 21u)) {
                start += 2;
                end -= 3;
            }
            uint2 center = clamp(gid, start, end);
            uint2 lo = max(center, start + 1) - 1;
            uint2 hi = min(center + 1, end);
            color = 0;
            for (uint y = lo.y; y <= hi.y; ++y) {
                for (uint x = lo.x; x <= hi.x; ++x) {
                    color += tap(source, uint2(x, y), compact);
                }
            }
        }
        pixel.rgb = color.a > 1e-6f ? color.rgb / color.a : float3(0);
        return pixel;
    }

    kernel void unpremultiplyAtlas(
        texture2d<float, access::read> source [[texture(0)]],
        texture2d<float, access::write> destination [[texture(1)]],
        constant uint2 &layout [[buffer(0)]],
        device const float2 *photoOrigins [[buffer(1)]],
        constant float2 &photoSize [[buffer(2)]],
        constant uint &compact [[buffer(3)]],
        uint2 gid [[thread_position_in_grid]]) {
        uint2 size(destination.get_width(), destination.get_height());
        if (any(gid >= size)) return;
        uint pageStride = layout.x;
        uint level = layout.y;
        uint2 cell = gid / pageStride;
        float4 pixel;
        if (level == 0) {
            pixel = straightTap(source, gid, pageStride, compact);
        } else {
            // 22 -> 11: each aligned box belongs to just one page. Reuse
            // the base reconstruction before filtering so duplicate guard
            // taps cannot outweigh the interior. No intermediate quantization.
            float4 sum = 0;
            float3 fill = 0;
            for (uint i = 0; i < 4; ++i) {
                uint2 p = gid * 2 + uint2(i & 1, i >> 1);
                float4 c = straightTap(source, p, pageStride * 2, compact);
                sum += float4(c.rgb * c.a, c.a);
                fill += c.rgb;
            }
            pixel = float4(sum.a > 0 ? sum.rgb / sum.a : fill * 0.25f, sum.a * 0.25f);
        }
        // Unpremultiply using the original alpha. Only fade coverage, never RGB.
        if (photoSize.x > 0.0f && pixel.a > 0.0f) {
            uint columns = (size.x + pageStride - 1) / pageStride;
            float2 photoOrigin = photoOrigins[cell.y * columns + cell.x];
            uint guardBefore = 2u >> level;
            uint innerSpan = 16u >> level;
            // Map texel centers back to photo pixels before clamping the shared
            // endpoints. Mip 1 centers are 1, 3, ... instead of 0.5, 1.5, ...
            float2 local = float2(gid - cell * pageStride) + 0.5f - float(guardBefore);
            float2 offset = clamp(local * float(1u << level), 0.5f, float(innerSpan << level) + 0.5f);
            float2 uv = saturate((photoOrigin + offset) / photoSize);
            float2 edge = min(uv, 1.0f - uv);
            pixel.a *= smoothstep(0.0f, 0.04f, min(edge.x, edge.y));
        }
        destination.write(pixel, gid);
    }
    """#
}

/// Uploads the five face atlases with the same alpha-safe mip conversion used by
/// the windowed portal. Face meshes stay face-local so worldFromFace is applied
/// exactly once by RealityKit.
@MainActor
enum SharpHemisphereRenderer {
    static func makeRoot(_ asset: HemisphereLayerAsset) async throws -> Entity {
        try Task.checkCancellation()
        guard asset.faces.count == HemisphereFaceKind.allCases.count, asset.totalTileCount > 0 else {
            throw PortalViewError.emptyScene
        }
        let root = Entity()
        let sortGroup = ModelSortGroup()
        var ordered: [(model: ModelEntity, depth: Float, face: String)] = []

        for face in asset.faces {
            try Task.checkCancellation()
            let faceRoot = Entity()
            faceRoot.transform = Transform(matrix: face.worldFromFace)
            root.addChild(faceRoot)
            guard !face.asset.tiles.isEmpty else { continue }

            let source = face.asset.colorAtlas
            guard source.pixelFormat == .rgba8Unorm_srgb,
                  let queue = source.device.makeCommandQueue() else {
                throw PortalViewError.unsupportedAtlas
            }
            let mipLevels = face.asset.atlasPageStride.isMultiple(of: 2)
                ? min(2, face.asset.maxSafeMipLevels, source.mipmapLevelCount) : 1
            let (texture, actualMipLevels) = try await SharpPortalRealityView.makeStraightAlphaTexture(
                from: source, pageStride: face.asset.atlasPageStride,
                requestedMipLevels: mipLevels, camera: face.asset.camera,
                tiles: face.asset.tiles, device: source.device, commandQueue: queue,
                feather: false
            )
            try Task.checkCancellation()

            let sampler = MTLSamplerDescriptor()
            sampler.minFilter = .linear
            sampler.magFilter = .linear
            sampler.mipFilter = actualMipLevels > 1 ? .linear : .notMipmapped
            sampler.maxAnisotropy = 1
            sampler.sAddressMode = .clampToEdge
            sampler.tAddressMode = .clampToEdge
            var material = UnlitMaterial()
            material.color = .init(texture: .init(texture, sampler: .init(sampler)))
            material.blending = .transparent(opacity: .init(scale: 1))
            material.readsDepth = false
            material.writesDepth = false

            for (depth, tiles) in Dictionary(grouping: face.asset.tiles, by: \.centerDepthMeters) {
                try Task.checkCancellation()
                let mesh = try SharpPortalRealityView.makeTileMesh(tiles, translation: .zero, preserveCorners: true)
                let model = ModelEntity(mesh: mesh, materials: [material])
                faceRoot.addChild(model)
                ordered.append((model, depth, face.kind.rawValue))
            }
        }

        // The shared sort group controls transparent compositing across face
        // seams as well as within each face.
        ordered.sort {
            if $0.depth != $1.depth { return $0.depth > $1.depth }
            return $0.face < $1.face
        }
        for (index, entry) in ordered.enumerated() {
            try Task.checkCancellation()
            entry.model.components.set(ModelSortGroupComponent(group: sortGroup, order: Int32(index)))
        }
        return root
    }
}

private enum PortalViewError: LocalizedError {
    case emptyScene
    case unsupportedAtlas
    case textureAllocation
    case shaderUnavailable
    case commandBuffer

    var errorDescription: String? {
        switch self {
        case .emptyScene: "Couldn’t build any 3D layers for this photo."
        case .unsupportedAtlas: "The SHARP portal atlas is unavailable or has an unsupported format."
        case .textureAllocation: "Couldn’t allocate the SHARP portal texture."
        case .shaderUnavailable: "Couldn’t prepare the SHARP portal texture converter."
        case .commandBuffer: "Couldn’t copy the SHARP portal texture on the GPU."
        }
    }
}
#endif
