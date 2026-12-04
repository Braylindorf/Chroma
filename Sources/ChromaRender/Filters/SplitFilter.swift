import ChromaCore
import Metal

extension FilterEngine {
    /// Oversized previews may span multiple submissions. Keep their waits off the input actor.
    package func prefersBackgroundPreview(_ filter: Filter, canvas: IntSize, stored: IntRect) -> Bool {
        splitSampling(filter, source: IntRect(size: canvas).union(stored), canvas: canvas) != nil
    }

    func splitSampling(_ filter: Filter, source: IntRect, canvas: IntSize, exact: Bool = false,
                       extended: Bool = false, outside: SIMD4<Float> = .zero) -> SplitFilterSampling? {
        guard !filterTiles.fits(source.size) else { return nil }
        // Broader displacement windows can still use the ordinary tiler if the atlas can't be allocated.
        let gathered = filter.needsGather(in: source, windowLimit: min(4096, filterTiles.limit))
        guard gathered else { return nil }
        return SplitFilterSampling(filter, source: source, canvas: canvas, exact: exact,
                                   extended: extended, outside: outside)
    }

    func splitBuffer(_ sampling: SplitFilterSampling, _ baseline: PixelBuffer) throws -> PixelBuffer? {
        let rect = baseline.bounds
        guard let source = try SplitFilterSource(context: context, rect: rect, storage: [rect],
                                                 pageLimit: filterTiles.limit, format: .rgba16Float,
                                                 upload: { rect, texture, region, slice in
                  SplitFilterSource.upload(baseline.cropped(to: rect).data, to: texture, region: region, slice: slice,
                                           pixelStride: 8)
              }) else { return nil }
        var result = PixelBuffer(size: rect.size)
        try filterTiles.gathered.forEach(in: rect, source: rect) { _, output in
            try withFilterFrame(format: .rgba16Float) { frame in
                let filtered = try sampling.render(source, output: output, frame: frame)
                try frame.complete()
                result.paste(context.readback(filtered), at: output.origin)
            }
            splitRegionRendered?()
        }
        try Task.checkCancellation()
        return result
    }

    func splitRaster(_ sampling: SplitFilterSampling, raster: inout RasterContent, source: IntRect,
                     affected: IntRect, selection: Selection?, gray: Bool, range: AdjustmentMath.Range) throws -> Bool {
        let baseline = raster
        let exact = baseline.surface.format == .rgba16u
        let float = baseline.surface.format == .rgba32f
        let format: MTLPixelFormat = exact || float ? .rgba32Float : .rgba16Float
        let storage = baseline.surface.tiles.keys.map { TiledSurface.tileRect($0).offset(by: baseline.offset) }
        guard let atlas = try SplitFilterSource(context: context, rect: source, storage: storage,
                                                pageLimit: filterTiles.limit, format: format, upload: { input, texture, region, slice in
            if exact || float {
                var pixels = baseline.readFloatPixels(in: input)
                if range == .unbounded { Self.sanitizeFilterPixels(&pixels, size: input.size) }
                SplitFilterSource.upload(pixels, to: texture, region: region, slice: slice, pixelStride: 16)
            } else {
                let pixels = baseline.read(documentRect: input)
                SplitFilterSource.upload(pixels.data, to: texture, region: region, slice: slice, pixelStride: 8)
            }
        }) else { return false }

        var edited = raster
        try filterTiles.gathered.forEach(in: affected, source: affected) { _, output in
            try withFilterFrame(format: format) { frame in
                let filtered = try sampling.render(atlas, output: output, frame: frame)
                if exact {
                    let original = try frame.textures.exactWords(for: output, context: context)
                    _ = baseline.copyExact16Words(in: output, to: original.contents(), detectVisibility: false)
                    let result = try frame.encodeExact16(filtered, baseline: original, in: output,
                                                         relativeTo: output.origin, selection: selection, gray: gray)
                    try frame.complete()
                    edited.writeExact16Words(in: output, from: result.contents())
                } else if float {
                    try frame.complete()
                    var pixels = [SIMD4<Float>](unsafeUninitializedCapacity: output.area) { result, initialized in
                        filtered.getBytes(result.baseAddress!, bytesPerRow: output.width * MemoryLayout<SIMD4<Float>>.stride,
                                          from: MTLRegionMake2D(0, 0, output.width, output.height), mipmapLevel: 0)
                        initialized = result.count
                    }
                    if range == .unbounded { Self.sanitizeFilterPixels(&pixels, size: output.size) }
                    Self.writeFloatFilter(pixels, in: output, selection: selection, range: range, to: &edited)
                } else {
                    try frame.complete()
                    let original = baseline.read(documentRect: output)
                    let result = Self.mix(original: original, filtered: context.readback(filtered),
                                          selection: selection, origin: output.origin)
                    Self.writeChanges(original: original, result: result, at: output.origin, to: &edited)
                }
            }
            splitRegionRendered?()
        }
        try Task.checkCancellation()
        raster = edited
        return true
    }
}
