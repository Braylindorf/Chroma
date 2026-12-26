import ChromaCore
import CoreGraphics
import Foundation
import Metal

extension Compositor {
    /// Renders just the requested region for image analysis. The returned rectangle includes any
    /// ink-grid alignment padding and maps the image texels back to document coordinates.
    public func foregroundAnalysisImage(_ document: Document, in requested: IntRect, maxDimension: Int)
        throws -> (image: CGImage, region: IntRect) {
        let region = requested.intersection(document.bounds)
        guard !region.isEmpty, maxDimension > 0 else { throw RenderError.textureAllocation(region.size) }
        try Task.checkCancellation()
        let (texture, represented) = try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.analysisTexture(document, region: region, maxDimension: maxDimension)
        }
        try Task.checkCancellation()
        let display = document.convertsCompositeForDisplay
            ? try context.profileDisplays.resolve(document.colorProfile, context: context).converted(texture, context: context)
            : texture
        let image = try Self.analysisImage(display, colorSpace: document.presentationColorSpace, maxDimension: maxDimension)
        return (image, represented)
    }

    private func analysisTexture(_ document: Document, region: IntRect, maxDimension: Int) throws -> (any MTLTexture, IntRect) {
        let texture: any MTLTexture
        let represented: IntRect
        if document.colorMode == .cmyk {
            let target = CanvasTarget.overview(region, maxSide: maxDimension)
            texture = try renderInks(document, target: target, forCanvas: false)
            represented = target.samplingRect
        } else {
            let size = Self.previewSize(region.size, maxDimension: maxDimension)
            let format: MTLPixelFormat = document.pixelFormat == .rgba32f ? .rgba32Float : .rgba16Float
            texture = try context.makeCompositeTexture(size, storage: .shared, format: format)
            represented = region
            let plan = RenderLayer.plan(document)
            _ = layerStyles.prepare(plan, canvas: document.bounds, light: document.globalLight, scopeChanged: false)
            defer { layerStyles.trim() }
            if size == region.size {
                let command = try makeCompositeCommand()
                try encode(plan, styles: layerStyles, into: CompositePlane(texture: texture, origin: region.origin),
                           region: region, command: command, outputMode: document.colorMode)
                try complete(command)
            } else {
                _ = try fillPreview(plan, styles: layerStyles, region: region, output: texture,
                                    dirty: region, outputMode: document.colorMode)
            }
        }
        return (texture, represented)
    }

    private static func analysisImage(_ texture: any MTLTexture, colorSpace: CGColorSpace,
                                      maxDimension: Int) throws -> CGImage {
        let width = texture.width, height = texture.height
        let float32 = texture.pixelFormat == .rgba32Float
        let bits = float32 ? 32 : 16
        let rowBytes = width * (bits / 8) * 4
        var data = Data(count: rowBytes * height)
        data.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            texture.getBytes(address, bytesPerRow: rowBytes, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        let byteOrder = float32 ? CGBitmapInfo.byteOrder32Little : .byteOrder16Little
        let bitmap = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                                  | CGBitmapInfo.floatComponents.rawValue | byteOrder.rawValue)
        let size = previewSize(IntSize(width: width, height: height), maxDimension: maxDimension)
        guard let provider = CGDataProvider(data: data as CFData),
              let source = CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * 4,
                                   bytesPerRow: rowBytes, space: colorSpace, bitmapInfo: bitmap, provider: provider,
                                   decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let target = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: ColorProfile.sRGB.cgColorSpace,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw RenderError.commandFailure("Could not prepare the foreground analysis image.") }
        target.draw(source, in: CGRect(origin: .zero, size: size.cgSize))
        guard let image = target.makeImage() else {
            throw RenderError.commandFailure("Could not finish the foreground analysis image.")
        }
        return image
    }

    /// Composites a proportionally sized preview with exact box filtering of premultiplied
    /// pixels. The maximum side is clamped to Metal's texture limit. Only the preview is read back.
    /// Use a separate Compositor to make thumbnails while another thread renders. One Compositor's caches aren't synchronized.
    public func thumbnail(_ document: Document, maxDimension: Int) throws -> PixelBuffer {
        guard !document.bounds.isEmpty, maxDimension > 0 else { return PixelBuffer(size: .zero) }
        if document.colorMode == .cmyk { return try displayPreview(document, maxDimension: maxDimension).pixels }
        let size = Self.previewSize(document.size, maxDimension: maxDimension)
        if size == document.size {
            let pixels = try sample(document, in: document.bounds)
            guard document.convertsCompositeForDisplay else { return pixels }
            return try readThumbnail(context.makeTexture(pixels), document: document)
        }
        return try readThumbnail(renderThumbnail(document, size: size), document: document)
    }

    /// A bounded thumbnail in document working codes for the native file's embedded preview.
    package func workingThumbnail(_ document: Document, maxDimension: Int) throws -> PixelBuffer {
        guard !document.bounds.isEmpty, maxDimension > 0 else { return PixelBuffer(size: .zero) }
        let size = Self.previewSize(document.size, maxDimension: maxDimension)
        if size == document.size { return try sample(document, in: document.bounds) }
        return context.readback(try renderThumbnail(document, size: size))
    }

    private func renderThumbnail(_ document: Document, size: IntSize) throws -> any MTLTexture {
        try LayerTreeStack.run(ifNeeded: LayerTreeStack.needsWorker(document)) {
            try self.renderThumbnailStack(document, size: size)
        }
    }

    private func renderThumbnailStack(_ document: Document, size: IntSize) throws -> any MTLTexture {
        let output = try context.makeCompositeTexture(size, storage: .shared)
        let plan = RenderLayer.plan(document)
        _ = layerStyles.prepare(plan, canvas: document.bounds, light: document.globalLight, scopeChanged: false)
        defer { layerStyles.trim() }
        _ = try fillPreview(plan, styles: layerStyles, region: document.bounds, output: output, dirty: document.bounds, outputMode: document.colorMode)
        return output
    }

    private func readThumbnail(_ texture: any MTLTexture, document: Document) throws -> PixelBuffer {
        guard document.convertsCompositeForDisplay else { return context.readback(texture) }
        let display = try context.profileDisplays.resolve(document.colorProfile, context: context)
        return try context.readback(display.converted(texture, context: context))
    }

    static func previewSize(_ size: IntSize, maxDimension: Int) -> IntSize {
        let scale = min(1, Double(min(maxDimension, textureLimit)) / Double(max(size.width, size.height, 1)))
        return IntSize(width: max(1, Int((Double(size.width) * scale).rounded())),
                       height: max(1, Int((Double(size.height) * scale).rounded())))
    }

    func fillPreview(_ plan: [RenderLayer], styles: LayerStyleCache, region: IntRect, output: any MTLTexture,
                     dirty: IntRect, displayMipLevels: [any MTLTexture]? = nil, outputMode: ColorMode = .rgb) throws -> FrameCommand? {
        try filterPreview(region: region, output: output, dirty: dirty, displayMipLevels: displayMipLevels) { rect, command, scratch in
            guard case .legacy(let command) = command else { throw RenderError.commandFailure(nil) }
            try encode(plan, styles: styles, into: scratch, region: rect, command: command, outputMode: outputMode)
            return scratch
        }
    }

    /// Each destination pixel integrates the corresponding integer box in the source region.
    /// Blocks are aligned to those boxes so filter footprints do not change at tile boundaries.
    func filterPreview(region: IntRect, output: any MTLTexture, dirty: IntRect,
                       displayMipLevels: [any MTLTexture]? = nil, forCanvas: Bool = false,
                       encodeSource: (IntRect, FrameCommand, CompositePlane) throws -> CompositePlane) throws -> FrameCommand? {
        let grid = PreviewGrid(source: region, size: IntSize(width: output.width, height: output.height))
        let update = grid.pixels(touching: dirty)
        guard !update.isEmpty else { return nil }
        let step = Self.compositeChunk
        let block = grid.destinationBlock(for: step)
        let sourceUpdate = grid.sourceBox(for: update)
        let scratchSize = IntSize(width: min(step, sourceUpdate.width), height: min(step, sourceUpdate.height))
        let scratch: any MTLTexture
        if forCanvas {
            // Edge channels are binary before box filtering. A shared scratch
            // texture needs one halo texel on each side and preserves those bits.
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
                width: scratchSize.width + 2, height: scratchSize.height + 2, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let edgeScratch = context.makeDisplayTexture(descriptor, usage: .scratch) else {
                throw RenderError.textureAllocation(scratchSize)
            }
            scratch = edgeScratch
        } else {
            scratch = try context.makeCompositeTexture(scratchSize, storage: .private, format: output.pixelFormat)
        }
        let pipeline = try context.computePipeline("chroma_preview_box")
        // `partial` is a writable device argument; the non-split branch never touches it, but Metal API
        // validation rejects read-only `setBytes` there, so bind a tiny device buffer instead.
        guard let unusedPartial = context.device.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride,
                                                            options: .storageModePrivate) else {
            throw RenderError.commandFailure("Could not allocate the preview scratch binding.")
        }
        var pending: FrameCommand?
        try update.forEachChunk(width: block.width, height: block.height) { pixels in
            try Task.checkCancellation()
            let source = grid.sourceBox(for: pixels)
            let split = source.width > step || source.height > step
            let partial = split ? context.device.makeBuffer(length: pixels.area * MemoryLayout<SIMD4<Float>>.stride,
                                                           options: .storageModePrivate) : nil
            if split && partial == nil { throw RenderError.textureAllocation(pixels.size) }
            try source.forEachChunk(width: step, height: step) { rect in
                try autoreleasepool {
                    let command = try forCanvas ? context.makeFrameCommand(label: "Chroma selection edge reduction")
                                                : .legacy(makeCompositeCommand())
                    let input = try encodeSource(rect, command, CompositePlane(texture: scratch, origin: rect.origin))
                    guard let compute = command.makeComputeCommandEncoder() else { throw RenderError.commandFailure(nil) }
                    let lastSlice = rect.maxX == source.maxX && rect.maxY == source.maxY
                    do {
                        defer { compute.endEncoding() }
                        var uniforms = PreviewBoxUniforms(grid: grid, pixels: pixels, input: input, slice: rect,
                            first: rect.origin == source.origin, last: lastSlice)
                        compute.setComputePipelineState(pipeline)
                        compute.setTexture(input.texture, index: 0)
                        compute.setTexture(output, index: 1)
                        try compute.setBytes(&uniforms, length: MemoryLayout<PreviewBoxUniforms>.stride, index: 0)
                        if let partial {
                            compute.setBuffer(partial, offset: 0, index: 1)
                        } else {
                            compute.setBuffer(unusedPartial, offset: 0, index: 1)
                        }
                        dispatch(compute, pipeline: pipeline, size: pixels.size)
                    }
                    if forCanvas { benchmarkCapture?.track(command) }
                    // Keep earlier chunks bounded, then submit the last chunk and mips
                    // together. An ordinary one-tile paint update needs just one command.
                    if let displayMipLevels, lastSlice, pixels.maxX == update.maxX, pixels.maxY == update.maxY {
                        try encodeMipmaps(displayMipLevels, dirty: update, command: command)
                        command.commit()
                        pending = command
                    } else {
                        try command.complete()
                    }
                }
            }
        }
        return pending
    }
}

private struct PreviewGrid {
    let source: IntRect
    let size: IntSize

    func destinationBlock(for sourceSide: Int) -> IntSize {
        let spanX = (source.width + size.width - 1) / size.width
        let spanY = (source.height + size.height - 1) / size.height
        return IntSize(width: max(1, sourceSide / spanX), height: max(1, sourceSide / spanY))
    }

    func sourceBox(for pixels: IntRect) -> IntRect {
        let x = pixels.x * source.width / size.width
        let y = pixels.y * source.height / size.height
        return IntRect(x: source.x + x, y: source.y + y,
                       width: pixels.maxX * source.width / size.width - x,
                       height: pixels.maxY * source.height / size.height - y)
    }

    func pixels(touching dirty: IntRect) -> IntRect {
        let clipped = dirty.intersection(source)
        guard !clipped.isEmpty else { return .zero }
        // The inverse mapping must round conservatively when boxes have unequal widths.
        let x = (clipped.minX - source.x) * size.width / source.width
        let y = (clipped.minY - source.y) * size.height / source.height
        let right = ((clipped.maxX - source.x) * size.width + source.width - 1) / source.width
        let bottom = ((clipped.maxY - source.y) * size.height + source.height - 1) / source.height
        return IntRect(x: x, y: y, width: right - x, height: bottom - y)
    }
}

private struct PreviewBoxUniforms {
    var sourceOrigin: SIMD2<Int32>
    var sourceSize: SIMD2<Int32>
    var destinationSize: SIMD2<Int32>
    var destinationOrigin: SIMD2<Int32>
    var inputOrigin: SIMD2<Int32>
    var lower: SIMD2<Int32>
    var upper: SIMD2<Int32>
    var blockWidth: UInt32
    var first: UInt32
    var last: UInt32

    init(grid: PreviewGrid, pixels: IntRect, input: CompositePlane, slice: IntRect, first: Bool, last: Bool) {
        sourceOrigin = SIMD2(Int32(grid.source.x), Int32(grid.source.y))
        sourceSize = SIMD2(Int32(grid.source.width), Int32(grid.source.height))
        destinationSize = SIMD2(Int32(grid.size.width), Int32(grid.size.height))
        destinationOrigin = SIMD2(Int32(pixels.x), Int32(pixels.y))
        inputOrigin = SIMD2(Int32(input.origin.x), Int32(input.origin.y))
        lower = SIMD2(Int32(slice.x), Int32(slice.y))
        upper = SIMD2(Int32(slice.maxX), Int32(slice.maxY))
        blockWidth = UInt32(pixels.width)
        self.first = first ? 1 : 0
        self.last = last ? 1 : 0
    }
}

extension ShaderSources {
    static let preview = """
    struct PreviewBox {
        int2 sourceOrigin;
        int2 sourceSize;
        int2 destinationSize;
        int2 destinationOrigin;
        int2 inputOrigin;
        int2 lower;
        int2 upper;
        uint blockWidth;
        uint first;
        uint last;
    };

    kernel void chroma_preview_box(texture2d<float, access::read> input [[texture(0)]],
                                   texture2d<half, access::write> output [[texture(1)]],
                                   constant PreviewBox& u [[buffer(0)]],
                                   device float4* partial [[buffer(1)]],
                                   uint2 tid [[thread_position_in_grid]]) {
        int2 pixel = int2(tid) + u.destinationOrigin;
        int2 lo = u.sourceOrigin + pixel * u.sourceSize / u.destinationSize;
        int2 hi = u.sourceOrigin + (pixel + 1) * u.sourceSize / u.destinationSize;
        int2 begin = max(lo, u.lower) - u.inputOrigin;
        int2 end = min(hi, u.upper) - u.inputOrigin;
        uint index = tid.y * u.blockWidth + tid.x;
        float4 sum = u.first ? float4(0.0) : partial[index];
        for (int y = begin.y; y < end.y; ++y) {
            for (int x = begin.x; x < end.x; ++x) {
                sum += input.read(uint2(x, y));
            }
        }
        if (u.last) {
            output.write(half4(sum / float((hi.x - lo.x) * (hi.y - lo.y))), uint2(pixel));
        } else {
            partial[index] = sum;
        }
    }
    """
}
