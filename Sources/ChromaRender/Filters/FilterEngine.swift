import ChromaCore
import Foundation
import Metal
import simd

public enum FilterError: Error, CustomStringConvertible {
    case notEditable(String)
    case gpu(String)
    public var description: String {
        switch self {
        case .notEditable(let why): why
        case .gpu(let m): "GPU error: \(m)"
        }
    }
}

/// Image statistics for the Histogram panel and Levels dialog.
public struct Histogram: Sendable, Equatable {
    public var red: [UInt32]
    public var green: [UInt32]
    public var blue: [UInt32]
    /// Rec.601 luma.
    public var luminosity: [UInt32]
    public var pixelCount: Int
    public init(red: [UInt32] = .init(repeating: 0, count: 256), green: [UInt32] = .init(repeating: 0, count: 256),
                blue: [UInt32] = .init(repeating: 0, count: 256), luminosity: [UInt32] = .init(repeating: 0, count: 256),
                pixelCount: Int = 0) {
        self.red = red; self.green = green; self.blue = blue; self.luminosity = luminosity; self.pixelCount = pixelCount
    }
    /// Mean of a channel 0…255.
    public func mean(_ bins: [UInt32]) -> Double {
        let total = bins.reduce(0) { $0 + Double($1) }
        guard total > 0 else { return 0 }
        return bins.enumerated().reduce(0) { $0 + Double($1.offset) * Double($1.element) } / total
    }
}

/// Runs filters and destructive adjustments on the GPU.
public final class FilterEngine: @unchecked Sendable {
    public let context: MetalContext
    let adjustments: AdjustmentGPU
    // Synchronous calls share textures. The lock covers upload through readback.
    private let lock = NSLock()
    private var textures = FilterTextures()
    private let splitLock = NSLock()
    let filterTiles: FilterTiles
    let splitRegionRendered: (@Sendable () -> Void)?

    public init(context: MetalContext = .shared) {
        self.context = context
        adjustments = AdjustmentGPU(context: context)
        filterTiles = FilterTiles(limit: FilterTiles.textureLimit)
        splitRegionRendered = nil
    }

    // Force the large-source path on small fixtures without changing global engine state.
    init(context: MetalContext = .shared, tileLimit: Int, splitRegionRendered: (@Sendable () -> Void)? = nil) {
        self.context = context
        adjustments = AdjustmentGPU(context: context)
        filterTiles = FilterTiles(limit: clamp(tileLimit, 1, FilterTiles.textureLimit))
        self.splitRegionRendered = splitRegionRendered
    }

    /// Filters a whole buffer (no selection masking). Convolutions clamp edge pixels.
    public func apply(_ filter: Filter, to buffer: PixelBuffer) throws -> PixelBuffer {
        guard !buffer.size.isEmpty else { throw FilterError.notEditable("There are no pixels to filter.") }
        let filter = filter.validatedSampling
        if filterTiles.fits(buffer.size) {
            return try render(filter, source: buffer, origin: .zero, canvas: buffer.size,
                              domain: buffer.size, outputRect: buffer.bounds)
        }
        if let sampling = splitSampling(filter, source: buffer.bounds, canvas: buffer.size),
           let split = try withSplitOperation({ try splitBuffer(sampling, buffer) }) { return split }
        var result = PixelBuffer(size: buffer.size)
        if filter.needsGather(in: buffer.bounds) {
            guard let gather = FilterGather(filter, canvas: buffer.size, domain: buffer.bounds) else { return buffer }
            try filterTiles.gathered.forEach(in: buffer.bounds, source: buffer.bounds) { _, output in
                let pixels = try gather.halfPixels(in: output, source: buffer)
                result.paste(pixels, at: output.origin)
            }
        } else {
            try filterTiles.forEach(in: buffer.bounds, source: buffer.bounds,
                                    halo: filter.tileHalo, grid: filter.textureGrid) { input, output in
                let pixels = try render(filter, source: buffer.cropped(to: input), origin: input.origin,
                                        canvas: buffer.size, domain: buffer.size,
                                        outputRect: output.offset(by: .zero - input.origin))
                result.paste(pixels, at: output.origin)
            }
        }
        return result
    }

    /// Filters a layer in document space, reading neighboring pixels outside the selection for sampling.
    public func apply(_ filter: Filter, to raster: inout RasterContent, canvas: IntSize, selection: Selection?,
                      mode: ColorMode = .rgb) throws {
        let range = AdjustmentMath.Range(filterFormat: raster.surface.format, mode: mode)
        try applyRasterFilter(filter, to: &raster, canvas: canvas, selection: selection, mode: mode, range: range)
    }

    package func applyDocumentFilter(_ filter: Filter, to raster: inout RasterContent, canvas: IntSize,
                                     selection: Selection?, mode: ColorMode, pixelFormat: PixelFormat) throws {
        let range = AdjustmentMath.Range(filterFormat: pixelFormat, mode: mode)
        if range == .unbounded, raster.surface.format != .rgba32f {
            var native = raster
            native.surface = native.surface.converted(to: pixelFormat)
            let baseline = native.surface.storageRevision
            try applyRasterFilter(filter, to: &native, canvas: canvas, selection: selection, mode: mode, range: range)
            if native.surface.storageRevision != baseline { raster = native }
        } else {
            try applyRasterFilter(filter, to: &raster, canvas: canvas, selection: selection, mode: mode, range: range)
        }
    }

    private func applyRasterFilter(_ filter: Filter, to raster: inout RasterContent, canvas: IntSize,
                                   selection: Selection?, mode: ColorMode, range: AdjustmentMath.Range) throws {
        let exact = raster.surface.format == .rgba16u
        guard !exact || filter.kind.supportsExact16Raster else {
            throw FilterError.notEditable(PixelFormat.exact16BitEditingUnavailableReason)
        }
        let filter = filter.validatedSampling
        let bounds = IntRect(size: canvas)
        guard !bounds.isEmpty, selection?.isEmpty != true else {
            throw FilterError.notEditable("There are no selected pixels to filter.")
        }
        let content = raster.contentBounds()
        guard content != nil || filter.kind == .clouds else {
            throw FilterError.notEditable("The layer is empty.")
        }
        let domain = bounds.union(content ?? .zero)
        let padding = exact ? filter.exactSampleRadius(domain: domain.size) : max(0, filter.sampleRadius)
        let affected = (selection?.bounds ?? (filter.isCanvasGeometric
            ? domain : (content ?? .zero).insetBy(dx: -padding, dy: -padding))).intersection(domain)

        guard !affected.isEmpty else { throw FilterError.notEditable("The selection misses the layer.") }
        let sourceRect = filter.sourceRect(affected: affected, domain: domain, padding: padding)

        if exact, case .offset(let dx, let dy, let wrap) = filter {
            try applyExact16Offset(to: &raster, dx: dx, dy: dy, wrap: wrap, canvas: bounds,
                                   affected: affected, selection: selection, gray: mode == .grayscale)
            return
        }
        if let sampling = splitSampling(filter, source: sourceRect, canvas: canvas, exact: exact, extended: range == .unbounded),
           try withSplitOperation({
               try splitRaster(sampling, raster: &raster, source: sourceRect, affected: affected,
                               selection: selection, gray: mode == .grayscale, range: range)
           }) {
            return
        }
        if exact {
            let alwaysGather = [.radialBlur, .twirl, .pinch, .spherize, .colorHalftone].contains(filter.kind)
            if alwaysGather || (!filterTiles.fits(sourceRect.size) && filter.needsGather(in: sourceRect)) {
                guard let operation = GatheredFilter(filter, canvas: canvas) else { return }
                try applyExact16TileFilter(to: &raster, domain: domain, affected: affected, selection: selection,
                                           gray: mode == .grayscale) { source, p, original in
                    operation.pixel(SIMD2(Double(p.x) + 0.5, Double(p.y) + 0.5), original, in: &source)
                }
                return
            }
            switch filter {
            case .median, .oilPaint:
                guard let operation = Exact16RankFilter(filter) else { return }
                try applyExact16TileFilter(to: &raster, domain: domain, affected: affected, selection: selection,
                                           gray: mode == .grayscale) { source, p, _ in
                    operation.pixel(p, in: &source)
                }
                return
            default:
                break
            }
        }
        let scale = filter.gaussianScale
        if exact {
            try applyExact16(to: &raster, source: sourceRect, affected: affected, selection: selection,
                             padding: padding, scale: scale, gridOrigin: domain.origin, filter: filter,
                             generatesPixels: filter.kind == .clouds, gray: mode == .grayscale) { frame, texture, input in
                try frame.run(filter, input: texture, origin: input.origin, canvas: canvas,
                              domain: domain.size, precise: true)
            }
            return
        }
        if filterTiles.fits(sourceRect.size) {
            let local = affected.offset(by: .zero - sourceRect.origin)
            if raster.surface.format == .rgba32f {
                let pixels = try renderFloatFilter(filter, raster: raster, input: sourceRect, output: affected,
                                                   canvas: canvas, domain: domain.size, range: range)
                guard let pixels else { throw FilterError.notEditable("There are no layer pixels in the filter area.") }
                Self.writeFloatFilter(pixels, in: affected, selection: selection, range: range, to: &raster)
            } else {
                let source = raster.read(documentRect: sourceRect)
                guard filter.kind == .clouds || !source.isFullyTransparent else {
                    throw FilterError.notEditable("There are no layer pixels in the filter area.")
                }
                let filtered = try render(filter, source: source, origin: sourceRect.origin, canvas: canvas,
                                          domain: domain.size, outputRect: local)
                let original = local == source.bounds ? source : source.cropped(to: local)
                let result = Self.mix(original: original, filtered: filtered, selection: selection, origin: affected.origin)
                Self.writeChanges(original: original, result: result, at: affected.origin, to: &raster)
            }
            return
        }
        try applyTiledFilter(filter, to: &raster, source: sourceRect, affected: affected,
                             canvas: canvas, domain: domain.size, selection: selection, range: range)
    }

    private func applyTiledFilter(_ filter: Filter, to raster: inout RasterContent, source: IntRect,
                                  affected: IntRect, canvas: IntSize, domain: IntSize, selection: Selection?,
                                  range: AdjustmentMath.Range) throws {
        let gathers = filter.needsGather(in: source)
        let gather = gathers ? FilterGather(filter, canvas: canvas, domain: source) : nil
        if gathers, gather == nil { return }

        let baseline = raster
        var edited = raster
        var visible = gathers || filter.kind == .clouds
        // Gathers address the baseline directly, so their output can use a smaller footprint.
        let tileSource = gathers ? affected : source
        let tiles = gathers ? filterTiles.gathered : filterTiles
        try tiles.forEach(in: affected, source: tileSource, halo: gathers ? .zero : filter.tileHalo,
                                grid: filter.textureGrid) { input, output in
            if baseline.surface.format == .rgba32f {
                let pixels: [SIMD4<Float>]?
                if let gather {
                    pixels = try gather.floatPixels(in: output, source: RasterGatherSource(baseline, extended: range == .unbounded))
                } else {
                    pixels = try renderFloatFilter(filter, raster: baseline, input: input, output: output,
                                                   canvas: canvas, domain: domain, range: range)
                }
                guard let pixels else { return }
                visible = true
                Self.writeFloatFilter(pixels, in: output, selection: selection, range: range, to: &edited)
            } else {
                let original: PixelBuffer
                let filtered: PixelBuffer
                if let gather {
                    original = baseline.read(documentRect: output)
                    filtered = try gather.halfPixels(in: output, source: RasterGatherSource(baseline))
                } else {
                    let pixels = baseline.read(documentRect: input)
                    guard filter.kind == .clouds || !pixels.isFullyTransparent else { return }
                    let local = output.offset(by: .zero - input.origin)
                    filtered = try render(filter, source: pixels, origin: input.origin, canvas: canvas,
                                          domain: domain, outputRect: local)
                    original = local == pixels.bounds ? pixels : pixels.cropped(to: local)
                }
                visible = true
                let result = Self.mix(original: original, filtered: filtered, selection: selection, origin: output.origin)
                Self.writeChanges(original: original, result: result, at: output.origin, to: &edited)
            }
        }
        guard visible else { throw FilterError.notEditable("There are no layer pixels in the filter area.") }
        try Task.checkCancellation()
        raster = edited
    }

    private func renderFloatFilter(_ filter: Filter, raster: RasterContent, input: IntRect, output: IntRect,
                                   canvas: IntSize, domain: IntSize, range: AdjustmentMath.Range) throws -> [SIMD4<Float>]? {
        var source = raster.readFloatPixels(in: input)
        if range == .unbounded {
            Self.sanitizeFilterPixels(&source, size: input.size)
        }
        guard filter.kind == .clouds || source.contains(where: { $0.w > 0 }) else { return nil }
        var pixels = try renderFloat(source, size: input.size, outputRect: output.offset(by: .zero - input.origin)) { frame, texture in
            try frame.run(filter, input: texture, origin: input.origin, canvas: canvas, domain: domain, range: range)
        }
        if range == .unbounded {
            Self.sanitizeFilterPixels(&pixels, size: output.size)
        }
        return pixels
    }

    static func sanitizeFilterPixels(_ pixels: inout [SIMD4<Float>], size: IntSize) {
        pixels.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let address = buffer.baseAddress!
            forFilterRows(in: IntRect(size: size)) { rows in
                for i in (rows.lowerBound * size.width)..<(rows.upperBound * size.width) {
                    let pixel = address[i]
                    if pixel.w > 0, pixel.w <= 1, all(simd_abs(pixel) .<= SIMD4(repeating: Float.greatestFiniteMagnitude)) {
                        continue
                    }
                    if pixel != .zero { address[i] = finiteFilterPixel(pixel) }
                }
            }
        }
    }

    static func writeFloatFilter(_ pixels: [SIMD4<Float>], in output: IntRect, selection: Selection?,
                                         range: AdjustmentMath.Range, to raster: inout RasterContent) {
        if selection == nil, range == .unbounded {
            pixels.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: output.width, in: output) }
        } else {
            raster.writeFloatPixels(pixels, in: output, selection: selection, finiteBaseline: range == .unbounded)
        }
    }

    /// Applies an adjustment on the GPU, blending with the original by selection coverage.
    public func applyAdjustment(_ adjustment: Adjustment, to raster: inout RasterContent, canvas: IntSize,
                                selection: Selection?, mode: ColorMode = .rgb) throws {
        let exact = raster.surface.format == .rgba16u
        guard !exact || InkOperation.adjustment(adjustment.kind).supportsExact16Raster else {
            throw FilterError.notEditable(PixelFormat.exact16BitEditingUnavailableReason)
        }
        if exact, case .invert = adjustment {
            guard let content = raster.surface.allocatedBounds?.offset(by: raster.offset), selection?.isEmpty != true else {
                throw FilterError.notEditable("There are no layer pixels to adjust.")
            }
            let affected = content.intersection(selection?.bounds ?? content)
            raster.editExact16(in: affected, allocatedOnly: true) { point, original in
                let k = selection?.coverage(point.x, point.y) ?? 1
                guard original.w > 0, k > 0 else { return original }
                func invert(_ word: UInt16) -> UInt16 {
                    let c = Float(word) / 65535
                    return Exact16.quantize(c + (1 - 2 * c) * k)
                }
                return SIMD4(invert(original.x), invert(original.y), invert(original.z), original.w)
            }
            return
        }
        guard let content = raster.contentBounds(), selection?.isEmpty != true else {
            throw FilterError.notEditable("There are no layer pixels to adjust.")
        }
        let affected = content.intersection(selection?.bounds ?? content)
        guard !affected.isEmpty else { throw FilterError.notEditable("The selection misses the layer.") }
        if exact {
            try editExact16Bands(&raster, source: affected, affected: affected) { frame, words, _, band in
                try adjustments.encodeExact16(adjustment, baseline: words, in: band, selection: selection,
                                              gray: mode == .grayscale, frame: frame)
            }
            return
        }
        try editPointwise(&raster, in: affected) { raster, tile in
            if raster.surface.format == .rgba32f {
                let source = raster.readFloatPixels(in: tile)
                guard source.contains(where: { $0.w > 0 }) else { return false }
                let pixels = try renderFloat(source, size: tile.size, outputRect: IntRect(size: tile.size)) { frame, input in
                    let output = try frame.texture(tile.size, slot: .output)
                    try adjustments.encode(adjustment, input: input, output: output, origin: tile.origin, commandBuffer: frame.command)
                    return output
                }
                raster.writeFloatPixels(pixels, in: tile, selection: selection)
                return true
            }
            let source = raster.read(documentRect: tile)
            guard !source.isFullyTransparent else { return false }
            let filtered = try withFrame(source) { frame, input in
                let output = try frame.texture(source.size, slot: .output)
                try adjustments.encode(adjustment, input: input, output: output, origin: tile.origin, commandBuffer: frame.command)
                try frame.complete()
                return context.readback(output)
            }
            let result = Self.mix(original: source, filtered: filtered, selection: selection, origin: tile.origin)
            Self.writeChanges(original: source, result: result, at: tile.origin, to: &raster)
            return true
        }
    }

    /// Edits `affected` one tile at a time and keeps the result when every tile succeeds. `edit` returns false for a tile
    /// without pixels. When that is all of them, there is nothing to adjust.
    func editPointwise(_ raster: inout RasterContent, in affected: IntRect,
                       _ edit: (inout RasterContent, IntRect) throws -> Bool) throws {
        var edited = raster, visible = false
        try filterTiles.pointwise.forEach(in: affected, source: affected) { _, tile in
            if try edit(&edited, tile) { visible = true }
        }
        guard visible else { throw FilterError.notEditable("The selection misses the layer pixels.") }
        try Task.checkCancellation()
        raster = edited
    }

    /// Histogram of straight RGB and Rec.601 luma. Fully transparent pixels are skipped.
    public func histogram(of buffer: PixelBuffer) -> Histogram {
        guard !buffer.size.isEmpty else { return Histogram() }
        return (try? withFrame(buffer) { frame, input in
            try frame.histogram(input)
        }) ?? Self.cpuHistogram(buffer)
    }

    private func render(_ filter: Filter, source: PixelBuffer, origin: IntPoint, canvas: IntSize,
                        domain: IntSize, outputRect: IntRect) throws -> PixelBuffer {
        try withFrame(source) { frame, input in
            let output = try frame.run(filter, input: input, origin: origin, canvas: canvas, domain: domain)
            try frame.complete()
            return context.readback(output, rect: outputRect)
        }
    }

    private func renderFloat(_ pixels: [SIMD4<Float>], size: IntSize, outputRect: IntRect,
                             _ render: (FilterFrame, any MTLTexture) throws -> any MTLTexture) throws -> [SIMD4<Float>] {
        try withFrame(size: size, format: .rgba32Float) { frame, input in
            pixels.withUnsafeBytes { source in
                guard let address = source.baseAddress else { return }
                input.replace(region: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0,
                              withBytes: address, bytesPerRow: size.width * MemoryLayout<SIMD4<Float>>.stride)
            }
            let output = try render(frame, input)
            try frame.complete()
            return [SIMD4<Float>](unsafeUninitializedCapacity: outputRect.area) { result, initialized in
                if let address = result.baseAddress {
                    output.getBytes(address, bytesPerRow: outputRect.width * MemoryLayout<SIMD4<Float>>.stride,
                                    from: MTLRegionMake2D(outputRect.x, outputRect.y, outputRect.width, outputRect.height),
                                    mipmapLevel: 0)
                }
                initialized = result.count
            }
        }
    }

    private func withFrame<T>(_ source: PixelBuffer, _ body: (FilterFrame, any MTLTexture) throws -> T) throws -> T {
        try withFrame(size: source.size, format: .rgba16Float) { frame, input in
            context.upload(source, to: input, at: .zero)
            return try body(frame, input)
        }
    }

    private func withFrame<T>(size: IntSize, format: MTLPixelFormat,
                              _ body: (FilterFrame, any MTLTexture) throws -> T) throws -> T {
        try withFilterFrame(format: format) { frame in
            try body(frame, frame.texture(size, slot: .input))
        }
    }

    func withSplitOperation<T>(_ render: () throws -> T) throws -> T {
        try splitLock.withLock {
            try Task.checkCancellation()
            // Drop whole-texture scratch before reserving atlas memory. One split operation
            // owns the atlas at a time, including a preview that is still cancelling.
            lock.withLock { textures = FilterTextures() }
            return try render()
        }
    }

    func withFilterFrame<T>(format: MTLPixelFormat, _ body: (FilterFrame) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let command = context.queue.makeCommandBuffer() else { throw FilterError.gpu("Couldn’t create a command buffer.") }
        let frame = FilterFrame(context: context, command: command, textures: textures, format: format)
        return try body(frame)
    }

    /// Interpolates premultiplied RGB and alpha in document coordinates, including feathered edges.
    static func mix(original: PixelBuffer, filtered: PixelBuffer, selection: Selection?, origin: IntPoint) -> PixelBuffer {
        guard let selection else { return filtered }
        var out = filtered
        original.data.withUnsafeBufferPointer { src in
            out.data.withUnsafeMutableBufferPointer { dst in
                for y in 0..<original.height {
                    for x in 0..<original.width {
                        let coverage = selection.mask[x + origin.x, y + origin.y]
                        if coverage == 255 { continue }
                        let start = original.index(x, y)
                        let t = Float(coverage) / 255
                        for i in start..<(start + 4) {
                            let a = Float(src[i]), b = Float(dst[i])
                            dst[i] = coverage == 0 ? src[i] : Float16(a + (b - a) * t)
                        }
                    }
                }
            }
        }
        return out
    }

    static func writeChanges(original: PixelBuffer, result: PixelBuffer, at origin: IntPoint, to raster: inout RasterContent) {
        raster.surface.writeChanges(result, comparedTo: original, at: origin - raster.offset)
    }

    static func cpuHistogram(_ buffer: PixelBuffer) -> Histogram {
        var result = Histogram()
        buffer.data.withUnsafeBufferPointer { data in
            for i in stride(from: 0, to: data.count, by: 4) {
                let alpha = Float(data[i + 3])
                if alpha <= 0 { continue }
                let r = clamp(Float(data[i]) / alpha, 0, 1)
                let g = clamp(Float(data[i + 1]) / alpha, 0, 1)
                let b = clamp(Float(data[i + 2]) / alpha, 0, 1)
                let luma = clamp(r * 0.299 + g * 0.587 + b * 0.114, 0, 1)
                result.red[Int((r * 255).rounded())] += 1
                result.green[Int((g * 255).rounded())] += 1
                result.blue[Int((b * 255).rounded())] += 1
                result.luminosity[Int((luma * 255).rounded())] += 1
                result.pixelCount += 1
            }
        }
        return result
    }
}

extension Filter {
    func sourceRect(affected: IntRect, domain: IntRect, padding: Int) -> IntRect {
        var source = isCanvasGeometric
            ? domain : affected.insetBy(dx: -padding, dy: -padding).intersection(domain)
        // Anchor pyramid samples to the same grid as a whole-layer render.
        let scale = gaussianScale
        if scale > 1 {
            let x = domain.x + floorDiv(source.x - domain.x, scale) * scale
            let y = domain.y + floorDiv(source.y - domain.y, scale) * scale
            source = IntRect(x: x, y: y, width: source.maxX - x, height: source.maxY - y)
        }
        return source
    }

    func exactSampleRadius(domain: IntSize) -> Int {
        let reach: Double
        switch self {
        case .ripple(let amount, _): reach = abs(Double(amount)) * 0.03
        case .wave(_, let amplitude): reach = abs(Double(amplitude))
        default: return max(0, sampleRadius)
        }
        guard reach.isFinite else { return 0 }
        // Material outside the full domain reads the nearest edge.
        return Int(min(ceil(reach) + 1, Double(domain.height)))
    }

    // Normalize radii before sampleRadius converts floating point values to integer distances.
    var validatedSampling: Filter {
        func radius(_ value: Float, limit: Float = 1000) -> Float {
            value.isFinite ? clamp(value, 0, limit) : 0
        }
        switch self {
        case .gaussianBlur(let r): return .gaussianBlur(radius: radius(r))
        case .boxBlur(let r): return .boxBlur(radius: radius(r))
        case .motionBlur(let angle, let distance): return .motionBlur(angle: angle, distance: radius(distance))
        case .surfaceBlur(let r, let threshold): return .surfaceBlur(radius: radius(r), threshold: threshold)
        case .unsharpMask(let amount, let r, let threshold): return .unsharpMask(amount: amount, radius: radius(r), threshold: threshold)
        case .median(let r): return .median(radius: radius(r))
        case .mosaic(let cell): return .mosaic(cellSize: clamp(cell, 1, 1000))
        case .colorHalftone(let r): return .colorHalftone(maxRadius: radius(r, limit: 127))
        case .emboss(let angle, let height, let amount): return .emboss(angle: angle, height: radius(height), amount: amount)
        case .oilPaint(let stylization, let cleanliness): return .oilPaint(stylization: radius(stylization, limit: 10), cleanliness: cleanliness)
        case .highPass(let r): return .highPass(radius: radius(r))
        case .minimum(let r): return .minimum(radius: radius(r))
        case .maximum(let r): return .maximum(radius: radius(r))
        default: return self
        }
    }

    var gaussianScale: Int {
        let radius: Float
        switch self {
        case .gaussianBlur(let r), .unsharpMask(_, let r, _), .highPass(let r): radius = r
        default: return 1
        }
        var scale = 1
        while radius / Float(scale) > 8 { scale *= 2 }
        return scale
    }
}
