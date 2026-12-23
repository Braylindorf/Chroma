import ChromaCore
import CoreGraphics
import Metal
import simd

/// Canvas-queue state. Assemble the immutable source once per gesture, then sample it in
/// the same document-aligned display grid as the other layers.
final class TransformPreviewRenderer {
    private struct Source {
        let plane: CompositePlane
        let rect: IntRect
        let bounds: IntRect
    }

    private final class Sources {
        var raster: Source?
        var remainder: Source?
        var mask: Source?
        var maskRevision: UInt64?
        var selection: Source?
        var vector: (drawing: VectorDrawing, colorSpace: CGColorSpace)?
        var preparedStrokeScale: CGFloat?
        var rasterNet: WarpNet?
        var maskNet: WarpNet?
        var selectionNet: WarpNet?
    }

    /// What lies under a bent surface where it covers itself: a layer's own alpha, a mask's one value or a selection's.
    private enum Covering: Float { case alpha = 0, mask = 1, selection = 2 }

    private var sourceID: UInt64?
    private var sources: [UInt64: Sources] = [:]
    private var sourceAreaLimit = 16_777_216

    func retainSource(for preview: TransformPreview?) {
        guard sourceID != preview?.source.id else { return }
        sourceID = preview?.source.id
        sources.removeAll(keepingCapacity: true)
        let count = (preview?.additionalLayers.count ?? 0) + 1
        // Bound residency for all the immutable raster sources retained during the gesture.
        sourceAreaLimit = min(16_777_216, 33_554_432 / count)
    }

    private func sources(for preview: TransformPreview) -> Sources {
        let id = preview.source.id
        if let cached = sources[id] { return cached }
        let cached = Sources()
        sources[id] = cached
        return cached
    }

    /// Use the captured vector geometry for both drawing and damage. A stored cache
    /// may be smaller than the live glyphs, for example after a font is removed.
    func includingVectorBounds(_ preview: TransformPreview, colorSpace: CGColorSpace) -> TransformPreview {
        guard let affine = preview.drawingAffine, let content = preview.source.vectorContent else { return preview }
        let cached = sources(for: preview)
        // The commit enforces the one-pixel minimum after scaling. Only hard strokes depend on that scale.
        var scale: CGFloat = 1
        if case .shape(let shape, _) = content, !shape.antialiased, shape.strokeWidth > 0 {
            scale = abs(affine.a * affine.d - affine.b * affine.c).squareRoot()
        }
        if cached.preparedStrokeScale != scale {
            cached.vector = VectorDrawing.prepare(content, colorSpace: colorSpace, previewScale: scale).map { ($0, colorSpace) }
            cached.preparedStrokeScale = scale
        }
        guard let vector = cached.vector else { return preview }
        let ink = vector.drawing.bounds.applying(affine)
        let limit = CGFloat(Int.max / 4)
        guard [ink.minX, ink.minY, ink.maxX, ink.maxY].allSatisfy({ abs($0) < limit }) else { return preview }
        return preview.includingDrawingBounds(IntRect(enclosing: ink).insetBy(dx: -2, dy: -2))
    }

    func prepare(_ preview: TransformPreview, layer: Layer, content: IntRect, region: IntRect,
                 cache: LayerTextureCache, context: MetalContext, command: FrameCommand,
                 pyramid: LayerPyramid, wordCoverage: Bool? = nil, maskShapesEffects: Bool = false) throws {
        let cached = sources(for: preview)
        let grid = cache.grid
        let source = preview.source
        let remainingBounds = source.remainder.flatMap { $0.surface.allocatedBounds?.offset(by: $0.offset) }
        let occupied = grid.covering(preview.bounds.union(remainingBounds ?? .zero)).intersection(content)
        if !occupied.isEmpty {
            let plane: CompositePlane
            if let drawn = try drawVector(preview, vector: cached.vector, region: occupied, grid: grid, context: context) {
                plane = drawn
            } else if grid == .full, preview.preservesVectorPixels, let affine = preview.vectorAffine,
                      Self.sourceGrid(for: IntRect(size: source.bounds.size), areaLimit: sourceAreaLimit) != .full {
                // An exact flip or turn needs only the pixels behind this chunk. Reducing the whole
                // layer to fit the source budget would average adjacent rows before the permutation.
                let crop = IntRect(enclosing: occupied.cgRect.applying(affine.inverted())).intersection(source.bounds)
                let piece = try assemble(source.raster, rect: crop, context: context, command: command,
                                         pyramid: pyramid, mipmapped: false)
                plane = try warp(piece, using: preview, region: occupied, grid: grid, context: context,
                                 command: command, net: &cached.rasterNet)
            } else {
                if cached.raster == nil {
                    cached.raster = try assemble(source.raster, rect: source.bounds, context: context,
                                          command: command, pyramid: pyramid)
                }
                if cached.remainder == nil, let remainingBounds, let remaining = source.remainder {
                    cached.remainder = try assemble(remaining, rect: remainingBounds, context: context,
                                              command: command, pyramid: pyramid)
                }
                plane = try warp(cached.raster, remainder: cached.remainder, using: preview, region: occupied,
                                 grid: grid, context: context, command: command, net: &cached.rasterNet)
            }
            cache.setTransformedRaster(plane, bounds: occupied, for: layer.id)
        }
        if let linked = layer.mask, linked.isEnabled, let destination = preview.linkedMaskBounds {
            let settings = preview.linkedMaskAdjustments
            let adjusted = settings != .standard
            let expanded = preview.linkedMaskDrawingBounds ?? destination
            let rect = grid.covering(expanded).intersection(maskShapesEffects ? content : region)
            let rawOutside = Float(linked.defaultValue) / 255
            let outside = adjusted ? Float(settings.coverage(Double(linked.defaultValue) / 255)) : rawOutside
            let vector = cache.mask(for: layer.id, shapesEffects: maskShapesEffects)
            let words = adjusted ? wordCoverage ?? linked.is16Bit : linked.is16Bit
            var plane: CompositePlane?
            if !rect.isEmpty {
                if cached.maskRevision != linked.revision {
                    cached.mask = try maskSource(linked, context: context,
                                                 mipmaps: linked.adjustments == .standard ? nil : command)
                    cached.maskRevision = linked.revision
                }
                if adjusted {
                    let feather = TransformMaskFeather(settings, destination: rect, maskBounds: expanded, display: grid)
                    let raw = try warp(cached.mask, using: preview, region: feather.input, grid: feather.grid,
                                       context: context, command: command, net: &cached.maskNet, covering: .mask,
                                       outside: rawOutside, wordMask: linked.is16Bit)
                    let format: MTLPixelFormat = vector != nil ? .r16Float : words ? .r16Unorm : .r8Unorm
                    plane = try feather.encode(raw, format: format, context: context, command: command)
                } else {
                    plane = try warp(cached.mask, using: preview, region: rect, grid: grid, context: context,
                                     command: command, net: &cached.maskNet, covering: .mask, outside: rawOutside, wordMask: words)
                }
            }
            if let vector {
                if let combined = try multiplyMask(vector, by: plane, outside: outside, context: context, command: command) {
                    cache.setMask(combined, for: layer.id, shapesEffects: maskShapesEffects)
                }
            } else {
                cache.setMask(.init(revision: linked.revision, rect: rect, texture: plane?.texture,
                                    defaultValue: outside, is16Bit: words, residency: plane?.residency),
                              for: layer.id, shapesEffects: maskShapesEffects)
            }
        }
    }

    private func multiplyMask(_ vector: LayerTextureCache.Mask, by pixel: CompositePlane?, outside: Float,
                              context: MetalContext, command: FrameCommand) throws -> LayerTextureCache.Mask? {
        guard let vectorTexture = vector.texture else { return nil }
        let size = vector.rect.size
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: vector.is16Bit ? .r16Unorm : .r8Unorm,
            width: size.width, height: size.height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let texture = context.makeDisplayTexture(descriptor, usage: .scratch) else {
            throw RenderError.textureAllocation(size)
        }
        let residency = context.registerDisplayResource(texture)
        let pipeline = try context.computePipeline("chroma_multiply_preview_masks")
        let dummy = try context.compositeDummy()
        guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        defer { encoder.endEncoding() }
        let offset = vector.rect.origin - (pixel?.origin ?? .zero)
        var parameters = SIMD4(Float(offset.x), Float(offset.y), outside, pixel == nil ? 0 : 1)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(vectorTexture, index: 0, residency: vector.residency)
        encoder.setTexture(pixel?.texture ?? dummy, index: 1, residency: pixel?.residency)
        encoder.setTexture(texture, index: 2, residency: residency)
        try encoder.setBytes(&parameters, length: MemoryLayout.size(ofValue: parameters), index: 0)
        dispatch(encoder, pipeline: pipeline, size: size)
        return .init(revision: vector.revision, rect: vector.rect, texture: texture,
                     defaultValue: vector.defaultValue * outside, is16Bit: vector.is16Bit, residency: residency)
    }

    private func drawVector(_ preview: TransformPreview, vector: (drawing: VectorDrawing, colorSpace: CGColorSpace)?,
                            region: IntRect,
                            grid: DisplayGrid, context: MetalContext) throws -> CompositePlane? {
        guard let affine = preview.drawingAffine, let vector else { return nil }
        let scale = 1 / CGFloat(grid.factor)
        let transform = affine.concatenating(CGAffineTransform(scaleX: scale, y: scale))
        guard let pixels = vector.drawing.pixels(in: region, colorSpace: vector.colorSpace,
                                                 transform: transform) else { return nil }
        let texture = try context.makeTexture(pixels)
        return CompositePlane(texture: texture, origin: region.origin,
                              residency: context.registerDisplayResource(texture))
    }

    func makeSelectionEdges(_ preview: TransformPreview, target: CanvasTarget, canvas: IntRect,
                            context: MetalContext, capture: ViewportFrameCapture?) throws -> CanvasEdges? {
        guard let picked = preview.source.selection,
              let bounds = picked.bounds?.intersection(preview.source.bounds), !bounds.isEmpty else { return nil }
        let grid = target.grid
        let region = grid.covering(preview.bounds.insetBy(dx: -grid.factor, dy: -grid.factor)
            .intersection(target.rect).intersection(canvas))
        guard !region.isEmpty else { return nil }
        retainSource(for: preview)
        let cached = sources(for: preview)
        if cached.selection == nil {
            let sourceGrid = Self.sourceGrid(for: bounds, areaLimit: sourceAreaLimit)
            cached.selection = try graySource(picked.mask, crop: bounds, origin: .zero, context: context, grid: sourceGrid)
        }
        let command = try context.makeFrameCommand(label: "Chroma transform selection")
        let coverage = try warp(cached.selection, using: preview, region: region, grid: grid, context: context,
                                command: command, net: &cached.selectionNet, covering: .selection, outside: 0)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
            width: region.width, height: region.height, mipmapped: true)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let output = context.makeDisplayTexture(descriptor),
              let encoder = command.makeComputeCommandEncoder() else { throw RenderError.textureAllocation(region.size) }
        let residency = context.registerDisplayResource(output)
        let pipeline = try context.computePipeline("chroma_selection_edges")
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(coverage.texture, index: 0, residency: coverage.residency)
        encoder.setTexture(output, index: 1, residency: residency)
        dispatch(encoder, pipeline: pipeline, size: region.size)
        encoder.endEncoding()
        if output.mipmapLevelCount > 1 {
            guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
            blit.generateMipmaps(for: output)
            blit.endEncoding()
        }
        capture?.track(command)
        command.commit()
        return CanvasEdges(rect: grid.documentRect(region), texture: output, residency: residency)
    }

    private func assemble(_ raster: RasterContent, rect: IntRect, context: MetalContext, command: FrameCommand,
                          pyramid: LayerPyramid, mipmapped: Bool = true) throws -> Source {
        let local = IntRect(size: rect.size)
        let grid = Self.sourceGrid(for: local, areaLimit: sourceAreaLimit)
        let region = grid.covering(local)
        guard max(region.width, region.height) <= Compositor.textureLimit else {
            throw RenderError.canvasSize(region.size, limit: Compositor.textureLimit)
        }
        let texture = try context.makeCompositeTexture(region.size, storage: .private, mipmapped: mipmapped,
                                                       forDisplay: command.usesMetal4)
        let plane = CompositePlane(texture: texture, origin: region.origin,
                                  residency: context.registerDisplayResource(texture))
        let placed = RasterContent(surface: raster.surface, offset: raster.offset - rect.origin)
        let layer = Layer(name: "", content: .pixels(placed))
        let plan = RenderLayer.plan([layer], profile: .sRGB, only: nil)
        let cache = LayerTextureCache(grid: grid)
        if grid.factor > 1 {
            let reduction = try pyramid.begin(context: context, command: command)
            defer { reduction.finish() }
            try cache.prepare(plan, region: region, context: context, pyramid: reduction)
        } else {
            try cache.prepare(plan, region: region, context: context)
        }
        let pass = try CompositePass(context: context, command: command, cache: cache, styles: LayerStyleCache())
        try pass.encode(plan, into: plane, region: region)
        pass.finish()
        if texture.mipmapLevelCount > 1 {
            guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
        }
        return Source(plane: plane, rect: grid.documentRect(region).offset(by: rect.origin), bounds: rect)
    }

    private func graySource(_ buffer: GrayBuffer, crop: IntRect, origin: IntPoint,
                            context: MetalContext, grid: DisplayGrid, mipmaps command: FrameCommand? = nil) throws -> Source? {
        guard !crop.isEmpty else { return nil }
        let rect = grid.documentRect(grid.covering(crop))
        let texture: (any MTLTexture)?
        if grid == .full {
            texture = try context.makeGrayTexture(buffer, rect: crop, mipmapped: command != nil)
        } else {
            // Keep exceptionally large masks within the same memory bound as raster sources.
            let region = grid.covering(crop)
            var reduced = GrayBuffer(size: region.size)
            let half = grid.factor / 2
            for y in 0..<region.height {
                for x in 0..<region.width {
                    let sx = min(crop.maxX - 1, max(crop.x, rect.x + x * grid.factor + half))
                    let sy = min(crop.maxY - 1, max(crop.y, rect.y + y * grid.factor + half))
                    reduced.data[y * region.width + x] = buffer.data[sy * buffer.width + sx]
                }
            }
            texture = try context.makeGrayTexture(reduced, rect: reduced.bounds, mipmapped: command != nil)
        }
        return try graySource(texture, crop: crop, rect: rect, origin: origin, context: context, mipmaps: command)
    }

    private func maskSource(_ mask: LayerMask, context: MetalContext, mipmaps command: FrameCommand?) throws -> Source? {
        let crop = mask.bounds
        // A single captured mask can keep a full document-sized plane for the feather cells.
        // Larger sets share the raster budget, including the mip chain.
        let areaLimit = command == nil ? sourceAreaLimit : min(33_554_432, sourceAreaLimit * 2)
        let grid = Self.sourceGrid(for: crop, areaLimit: areaLimit)
        if !mask.is16Bit {
            return try graySource(mask.buffer, crop: crop, origin: mask.origin, context: context, grid: grid, mipmaps: command)
        }
        guard !crop.isEmpty else { return nil }
        let region = grid.covering(crop)
        let rect = grid.documentRect(region)
        var input = mask
        if grid != .full, let words = mask.wordBuffer {
            var reduced = GrayMask16(size: region.size, value: 0)
            let half = grid.factor / 2
            for y in 0..<region.height {
                let sy = min(crop.maxY - 1, rect.y + y * grid.factor + half)
                for x in 0..<region.width {
                    let sx = min(crop.maxX - 1, rect.x + x * grid.factor + half)
                    reduced.data[y * region.width + x] = words.data[sy * words.size.width + sx]
                }
            }
            input.setWordBuffer(reduced)
        }
        let texture = try context.makeMaskTexture(input, rect: input.bounds, mipmapped: command != nil)
        return try graySource(texture, crop: crop, rect: rect, origin: mask.origin, context: context, mipmaps: command)
    }

    private func graySource(_ texture: (any MTLTexture)?, crop: IntRect, rect: IntRect, origin: IntPoint,
                            context: MetalContext, mipmaps command: FrameCommand?) throws -> Source? {
        guard let texture else { return nil }
        let plane = CompositePlane(texture: texture, origin: .zero, residency: context.registerDisplayResource(texture))
        if let command, texture.mipmapLevelCount > 1 {
            guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.commandFailure(nil) }
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
        }
        return Source(plane: plane, rect: rect.offset(by: origin), bounds: crop.offset(by: origin))
    }

    private static func sourceGrid(for rect: IntRect, areaLimit: Int) -> DisplayGrid {
        var grid = DisplayGrid.full
        while grid.factor < Tile.size {
            let size = grid.covering(rect).size
            if max(size.width, size.height) <= 8192 && Double(size.width) * Double(size.height) <= Double(areaLimit) {
                break
            }
            grid = DisplayGrid(factor: grid.factor * 2)
        }
        return grid
    }

    private struct Uniforms {
        var inverse: simd_float3x3
        var moving: SIMD4<Float>
        var stationary: SIMD4<Float>
        var bounds: SIMD4<Float>
        var geometry: SIMD4<Float>
        var options: SIMD4<Float>
    }

    private func warp(_ source: Source?, remainder: Source? = nil, using preview: TransformPreview, region: IntRect,
                      grid: DisplayGrid, context: MetalContext, command: FrameCommand, net: inout WarpNet?,
                      covering: Covering = .alpha, outside: Float? = nil, wordMask: Bool = false) throws -> CompositePlane {
        let format: MTLPixelFormat = wordMask ? .r16Unorm : outside == nil ? .rgba16Float : .r8Unorm
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
            width: region.width, height: region.height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let output = context.makeDisplayTexture(descriptor, usage: .scratch) else {
            throw RenderError.textureAllocation(region.size)
        }
        let plane = CompositePlane(texture: output, origin: region.origin,
                                  residency: context.registerDisplayResource(output))
        let dummy = try context.compositeDummy()
        if let surface = preview.warp {
            try bend(source, remainder: remainder, by: surface, using: preview, into: plane, region: region, grid: grid,
                     context: context, command: command, net: &net, covering: covering, outside: outside ?? 0,
                     kernel: wordMask ? "chroma_warp_word_mask" : "chroma_warp_preview", dummy: dummy)
            return plane
        }
        let pipeline = try context.computePipeline(wordMask ? "chroma_transform_word_mask" : "chroma_transform_preview")
        guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        defer { encoder.endEncoding() }
        encoder.label = "Chroma Free Transform preview"
        encoder.setComputePipelineState(pipeline)
        // Rebase before narrowing to float so off-canvas layer offsets don't eat pixel precision.
        let destination = grid.documentRect(region).origin
        let sourceOrigin = source?.rect.origin ?? .zero
        func translation(_ x: Double, _ y: Double) -> simd_double3x3 {
            simd_double3x3(SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(x, y, 1))
        }
        func rect(_ source: Source?, relativeTo origin: IntPoint) -> SIMD4<Float> {
            guard let rect = source?.rect else { return .zero }
            return SIMD4(Float(rect.x - origin.x), Float(rect.y - origin.y), Float(rect.width), Float(rect.height))
        }
        let inverse = translation(-Double(sourceOrigin.x), -Double(sourceOrigin.y))
            * preview.inverse * translation(Double(destination.x), Double(destination.y))
        let (a, b, c) = inverse.columns
        let bounds = source?.bounds.offsetBy(dx: -sourceOrigin.x, dy: -sourceOrigin.y) ?? .zero
        var uniforms = Uniforms(inverse: simd_float3x3(columns: (SIMD3<Float>(a), SIMD3<Float>(b), SIMD3<Float>(c))),
            moving: rect(source, relativeTo: sourceOrigin), stationary: rect(remainder, relativeTo: destination),
            bounds: SIMD4(Float(bounds.minX), Float(bounds.minY), Float(bounds.maxX), Float(bounds.maxY)),
            geometry: SIMD4(0, 0, Float(grid.factor), outside ?? 0),
            options: SIMD4(preview.nearest ? 1 : 0, outside == nil ? 0 : 1, 0, 0))
        encoder.setTexture(source?.plane.texture ?? dummy, index: 0, residency: source?.plane.residency)
        encoder.setTexture(remainder?.plane.texture ?? dummy, index: 1, residency: remainder?.plane.residency)
        encoder.setTexture(output, index: 2, residency: plane.residency)
        try encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        dispatch(encoder, pipeline: pipeline, size: region.size)
        return plane
    }

    private struct WarpUniforms {
        var x, y, w: simd_float4x4
        var moving: SIMD4<Float>
        var stationary: SIMD4<Float>
        var bounds: SIMD4<Float>
        var geometry: SIMD4<Float>
        var options: SIMD4<Float>
        var net: SIMD4<UInt32>
    }

    private func bend(_ source: Source?, remainder: Source?, by surface: WarpSurface, using preview: TransformPreview,
                      into plane: CompositePlane, region: IntRect, grid: DisplayGrid, context: MetalContext, command: FrameCommand,
                      net: inout WarpNet?, covering: Covering, outside: Float, kernel: String, dummy: any MTLTexture) throws {
        let domain = source.map { surface.part(of: $0.bounds) } ?? .zero
        if !domain.isEmpty, net?.revision != preview.revision || net?.domain != domain || net?.grid != grid {
            net = try WarpNet(surface, revision: preview.revision, domain: domain, grid: grid, context: context)
        }
        let bent = domain.isEmpty ? nil : net
        let bins = try bent?.bins(in: region, context: context)
        let pipeline = try context.computePipeline(kernel)
        let destination = grid.documentRect(region).origin, origin = source?.rect.origin ?? .zero
        func rect(_ source: Source?, relativeTo origin: IntPoint) -> SIMD4<Float> {
            guard let rect = source?.rect else { return .zero }
            return SIMD4(Float(rect.x - origin.x), Float(rect.y - origin.y), Float(rect.width), Float(rect.height))
        }
        let place = destination - (bent?.origin ?? .zero), local = domain.offset(by: .zero - origin)
        var uniforms = WarpUniforms(
            x: bent?.x ?? .init(), y: bent?.y ?? .init(), w: bent?.w ?? .init(),
            moving: rect(source, relativeTo: origin), stationary: rect(remainder, relativeTo: destination),
            bounds: SIMD4(Float(local.minX), Float(local.minY), Float(local.maxX), Float(local.maxY)),
            geometry: SIMD4(Float(place.x), Float(place.y), Float(grid.factor), outside),
            options: SIMD4(preview.nearest ? 1 : 0, covering.rawValue, 0, 0),
            net: bins == nil ? .zero : SIMD4(UInt32(bent?.mesh.columns ?? 0), UInt32(bent?.mesh.rows ?? 0),
                                             UInt32(bins?.columns ?? 0), UInt32(WarpNet.binSize)))
        // Every binding needs a buffer, also when nothing of the surface is in the region.
        guard let cells = bins?.buffer ?? context.device.makeBuffer(length: 16, options: .storageModeShared),
              let encoder = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
        defer { encoder.endEncoding() }
        encoder.label = "Chroma Warp preview"
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source?.plane.texture ?? dummy, index: 0, residency: source?.plane.residency)
        encoder.setTexture(remainder?.plane.texture ?? dummy, index: 1, residency: remainder?.plane.residency)
        encoder.setTexture(plane.texture, index: 2, residency: plane.residency)
        try encoder.setBytes(&uniforms, length: MemoryLayout<WarpUniforms>.stride, index: 0)
        encoder.setBuffer(bent?.points ?? cells, offset: 0, index: 1)
        encoder.setBuffer(cells, offset: 0, index: 2)
        encoder.setBuffer(cells, offset: bins?.cells ?? 0, index: 3)
        dispatch(encoder, pipeline: pipeline, size: region.size)
    }
}
