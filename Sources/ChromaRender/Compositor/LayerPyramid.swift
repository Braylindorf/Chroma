import ChromaCore
import Metal

/// GPU box-filtered tiles. The key contains every source tile touched by a box, including the
/// right/bottom neighbor when the raster origin isn't aligned to the document grid.
final class LayerPyramid {
    private struct TileKey: Hashable {
        let versions: SIMD4<UInt64>
        let sourceFormat: PixelFormat
        let geometry: SIMD3<Int32>
        let edge: SIMD2<Int32>
    }

    private struct MaskKey: Hashable {
        let revision: UInt64
        let crop: IntRect
        let factor: Int
        let origin: IntPoint
        let defaultValue: UInt8
        let edge: SIMD2<Int32>
    }

    private var tiles: RenderTextureLRU<TileKey, LayerTextureStore.Binding>
    private var masks: RenderTextureLRU<MaskKey, LayerTextureStore.Binding>

    init(tileBudget: Int = 64 * 1024 * 1024, maskBudget: Int = 8 * 1024 * 1024) {
        tiles = RenderTextureLRU(budget: tileBudget)
        masks = RenderTextureLRU(budget: maskBudget)
    }

    func begin(context: MetalContext, command: FrameCommand) throws -> Pass {
        try Pass(cache: self, context: context, command: command)
    }

    func trim() {
        tiles.trim()
        masks.trim()
    }

    func removeAll() {
        tiles.removeAll()
        masks.removeAll()
    }

    final class Pass {
        private let cache: LayerPyramid
        private let context: MetalContext
        private let encoder: FrameComputeEncoder
        private let usesMetal4: Bool
        private let tilePipeline: any MTLComputePipelineState
        private let coarsePipeline: any MTLComputePipelineState
        private let maskPipeline: any MTLComputePipelineState
        private let dummy: any MTLTexture

        fileprivate init(cache: LayerPyramid, context: MetalContext, command: FrameCommand) throws {
            self.cache = cache
            self.context = context
            usesMetal4 = command.usesMetal4
            tilePipeline = try context.computePipeline("chroma_tile_box")
            coarsePipeline = try context.computePipeline("chroma_tile_box_coarse")
            maskPipeline = try context.computePipeline("chroma_mask_box")
            dummy = try context.compositeDummy()
            guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
            encoder.label = "Chroma display pyramid"
            self.encoder = encoder
        }

        func finish() { encoder.endEncoding() }

        func tile(_ raster: RasterContent, coord: TileCoord, region: IntRect, grid: DisplayGrid,
                  canvas: IntRect) throws -> CompositePlane? {
            let source = raster.surface.tiles
            let documentOrigin = TiledSurface.tileRect(coord).origin + raster.offset
            let footprint = grid.documentRect(region)
            let start = footprint.origin - documentOrigin
            let first = source[coord]
            let right = start.x == 0 ? nil : source[TileCoord(x: coord.x + 1, y: coord.y)]
            let bottom = start.y == 0 ? nil : source[TileCoord(x: coord.x, y: coord.y + 1)]
            let corner = start.x == 0 || start.y == 0 ? nil : source[TileCoord(x: coord.x + 1, y: coord.y + 1)]
            guard first != nil || right != nil || bottom != nil || corner != nil else { return nil }
            if let first, first.uniformPixelBits != nil, start == .zero {
                let binding = try context.layerTextures.binding(for: first, context: context)
                return CompositePlane(texture: binding.texture, origin: region.origin, isConstant: true,
                                      tileFormat: binding.tileFormat,
                                      residency: binding.residency)
            }
            var edge = Self.partialEdge(canvas, in: footprint, relativeTo: documentOrigin, factor: grid.factor)
            let key = TileKey(versions: SIMD4(first?.version ?? 0, right?.version ?? 0, bottom?.version ?? 0, corner?.version ?? 0),
                sourceFormat: raster.surface.format,
                geometry: SIMD3(Int32(start.x), Int32(start.y), Int32(grid.factor)), edge: edge)
            if let cached = cache.tiles.value(for: key) {
                return CompositePlane(texture: cached.texture, origin: region.origin, residency: cached.residency)
            }

            let output = try context.makeCompositeTexture(region.size, storage: .private, forDisplay: usesMetal4)
            var valid: UInt32 = 0
            var straight: UInt32 = 0
            encoder.setComputePipelineState(grid.factor >= 8 ? coarsePipeline : tilePipeline)
            for (index, tile) in [first, right, bottom, corner].enumerated() {
                if let tile {
                    valid |= 1 << index
                    let binding = try context.layerTextures.binding(for: tile, context: context)
                    if binding.tileFormat?.isPremultiplied == false { straight |= 1 << index }
                    encoder.setTexture(binding.texture, index: index, residency: binding.residency)
                } else {
                    encoder.setTexture(dummy, index: index)
                }
            }
            var geometry = key.geometry
            var flags = SIMD2(valid, straight)
            let binding = LayerTextureStore.Binding(output, context: context)
            encoder.setTexture(output, index: 4, residency: binding.residency)
            try encoder.setBytes(&geometry, length: MemoryLayout.size(ofValue: geometry), index: 0)
            try encoder.setBytes(&flags, length: MemoryLayout.size(ofValue: flags), index: 1)
            try encoder.setBytes(&edge, length: MemoryLayout.size(ofValue: edge), index: 2)
            if grid.factor >= 8 {
                let width = coarsePipeline.threadExecutionWidth
                let boxesPerGroup = 4
                encoder.dispatchThreadgroups(MTLSize(width: (region.area + boxesPerGroup - 1) / boxesPerGroup, height: 1, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: width * boxesPerGroup, height: 1, depth: 1))
            } else {
                dispatch(encoder, pipeline: tilePipeline, size: region.size)
            }
            cache.tiles.store(binding, for: key, bytes: output.allocatedSize)
            return CompositePlane(texture: output, origin: region.origin, residency: binding.residency)
        }

        func mask(_ mask: LayerMask, region: IntRect, grid: DisplayGrid, canvas: IntRect) throws -> LayerTextureStore.Binding? {
            guard !region.isEmpty else { return nil }
            let documentRect = grid.documentRect(region)
            let crop = documentRect.offsetBy(dx: -mask.origin.x, dy: -mask.origin.y).intersection(mask.bounds)
            guard !crop.isEmpty else { return nil }
            let origin = crop.origin + mask.origin
            var edge = Self.partialEdge(canvas, in: documentRect, relativeTo: origin, factor: grid.factor)
            let key = MaskKey(revision: mask.coverageRevision(in: documentRect), crop: documentRect, factor: grid.factor,
                              origin: mask.origin, defaultValue: mask.defaultValue, edge: edge)
            if let cached = cache.masks.value(for: key) { return cached }
            guard let input = try context.layerTextures.binding(for: mask, crop: crop, context: context) else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: mask.is16Bit ? .r32Float : .r16Float,
                width: region.width, height: region.height, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            let texture = usesMetal4 ? context.makeDisplayTexture(descriptor) : context.device.makeTexture(descriptor: descriptor)
            guard let output = texture else {
                throw RenderError.textureAllocation(region.size)
            }
            let offset = documentRect.origin - origin
            var geometry = SIMD4(Int32(offset.x), Int32(offset.y), Int32(grid.factor), Int32(mask.defaultValue))
            let pipeline = mask.is16Bit ? try context.computePipeline("chroma_word_mask_box") : maskPipeline
            encoder.setComputePipelineState(pipeline)
            let binding = LayerTextureStore.Binding(output, context: context)
            encoder.setTexture(input.texture, index: 0, residency: input.residency)
            encoder.setTexture(output, index: 1, residency: binding.residency)
            try encoder.setBytes(&geometry, length: MemoryLayout.size(ofValue: geometry), index: 0)
            try encoder.setBytes(&edge, length: MemoryLayout.size(ofValue: edge), index: 1)
            dispatch(encoder, pipeline: pipeline, size: region.size)
            cache.masks.store(binding, for: key, bytes: output.allocatedSize)
            return binding
        }

        private static func partialEdge(_ canvas: IntRect, in rect: IntRect,
                                        relativeTo origin: IntPoint, factor: Int) -> SIMD2<Int32> {
            let x = canvas.maxX > rect.minX && canvas.maxX < rect.maxX && canvas.maxX % factor != 0
                ? Int32(canvas.maxX - origin.x) : Int32.max
            let y = canvas.maxY > rect.minY && canvas.maxY < rect.maxY && canvas.maxY % factor != 0
                ? Int32(canvas.maxY - origin.y) : Int32.max
            return SIMD2(x, y)
        }
    }
}
