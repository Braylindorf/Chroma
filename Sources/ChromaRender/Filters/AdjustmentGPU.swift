import ChromaCore
import Foundation
import Metal

/// Encodes adjustments as GPU work. The compositor mixes the result by layer opacity and mask.
public final class AdjustmentGPU: @unchecked Sendable {
    public let context: MetalContext
    private let tables: BrightnessContrastTables
    public convenience init(context: MetalContext = .shared) { self.init(context: context, tables: .shared) }
    init(context: MetalContext, tables: BrightnessContrastTables) {
        self.context = context
        self.tables = tables
    }

    private let cacheLock = NSLock()
    private var cache: [CachedAdjustment] = []
    private var exactChannelTable: CachedAdjustment?

    private struct CachedAdjustment {
        let adjustment: Adjustment
        let range: AdjustmentMath.Range
        let operation: UInt32
        let parameters: any MTLBuffer
    }

    /// Writes a bounded adjustment into a same-size premultiplied texture.
    public func encode(_ adjustment: Adjustment, input: any MTLTexture, output: any MTLTexture,
                       commandBuffer: any MTLCommandBuffer) throws {
        try encode(adjustment, input: input, output: output, origin: .zero, frameCommand: .legacy(commandBuffer))
    }

    func encode(_ adjustment: Adjustment, input: any MTLTexture, output: any MTLTexture,
                origin: IntPoint, commandBuffer: any MTLCommandBuffer) throws {
        // The destructive raster path uploads directly from its native format. Exact-word rasters
        // use a separate encoder, and mask and working-buffer uploads use half-float textures.
        let format: PixelFormat = input.pixelFormat == .rgba32Float ? .rgba32f : .rgba16f
        try encode(adjustment, input: input, output: output, origin: origin, frameCommand: .legacy(commandBuffer),
                   range: .init(pixelFormat: format))
    }

    func encode(_ adjustment: Adjustment, input: any MTLTexture, output: any MTLTexture,
                origin: IntPoint, frameCommand: FrameCommand, range: AdjustmentMath.Range = .bounded) throws {
        let prepared = try preparedAdjustment(adjustment, range: range)
        let pipeline = try context.computePipeline(range == .unbounded ? "chroma_adjust_unbounded" : "chroma_adjust")
        guard let encoder = frameCommand.makeComputeCommandEncoder() else {
            throw FilterError.gpu("Couldn’t create the adjustment compute encoder.")
        }
        defer { encoder.endEncoding() }
        var arguments = SIMD4(prepared.operation, UInt32(truncatingIfNeeded: origin.x), UInt32(truncatingIfNeeded: origin.y), 0)
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setBuffer(prepared.parameters, offset: 0, index: 0)
        try encoder.setBytes(&arguments, length: MemoryLayout.size(ofValue: arguments), index: 1)
        dispatch(encoder, pipeline: pipeline, size: IntSize(width: output.width, height: output.height))
    }

    func encodeExact16(_ adjustment: Adjustment, baseline: any MTLBuffer, in band: IntRect,
                       selection: Selection?, gray: Bool, frame: FilterFrame) throws -> any MTLBuffer {
        let prepared = try preparedExactAdjustment(adjustment)
        let output = try frame.textures.exactWords(for: band, context: context, result: true)
        let mask = try frame.exactSelectionBuffer(selection, in: band)
        var arguments = SIMD4(prepared.operation, UInt32(truncatingIfNeeded: band.x), UInt32(truncatingIfNeeded: band.y),
                              UInt32(band.width))
        var flags: UInt32 = (mask == nil ? 0 : 1) | (gray ? 2 : 0)
        try context.encodeFilterGrid("chroma_adjust_exact16", on: frame.command, width: band.width, height: band.height) {
            $0.setBuffer(baseline, offset: 0, index: 0)
            $0.setBuffer(output, offset: 0, index: 1)
            $0.setBuffer(prepared.parameters, offset: 0, index: 2)
            $0.setBuffer(mask ?? baseline, offset: 0, index: 3)
            $0.setBytes(&arguments, length: MemoryLayout.size(ofValue: arguments), index: 4)
            $0.setBytes(&flags, length: MemoryLayout.size(ofValue: flags), index: 5)
        }
        return output
    }

    private func preparedExactAdjustment(_ adjustment: Adjustment) throws -> CachedAdjustment {
        switch adjustment {
        case .brightnessContrast(let p) where !p.useLegacy: break
        case .curves, .levels, .exposure: break
        default: return try preparedAdjustment(adjustment)
        }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let hit = exactChannelTable, hit.adjustment == adjustment { return hit }
        let rows = Exact16AdjustmentTable.make(adjustment)
        let buffer = rows.withUnsafeBytes { bytes in
            bytes.baseAddress.flatMap { context.makeDisplayBuffer(bytes: $0, length: bytes.count) }
        }
        guard let buffer else { throw FilterError.gpu("Couldn’t allocate exact adjustment channels.") }
        let setup = CachedAdjustment(adjustment: adjustment, range: .bounded, operation: 17, parameters: buffer)
        exactChannelTable = setup
        return setup
    }

    private func preparedAdjustment(_ adjustment: Adjustment, range: AdjustmentMath.Range = .bounded) throws -> CachedAdjustment {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let index = cache.lastIndex(where: { $0.adjustment == adjustment && $0.range == range }) {
            let hit = cache.remove(at: index)
            cache.append(hit)
            return hit
        }
        let (operation, rows) = pack(adjustment, range: range)
        let buffer = rows.withUnsafeBytes { bytes -> (any MTLBuffer)? in
            guard let address = bytes.baseAddress else { return nil }
            return context.makeDisplayBuffer(bytes: address, length: bytes.count)
        }
        guard let buffer else { throw FilterError.gpu("Couldn’t allocate adjustment parameters.") }
        let entry = CachedAdjustment(adjustment: adjustment, range: range, operation: operation, parameters: buffer)
        if cache.count == 32 { cache.removeFirst() }
        cache.append(entry)
        return entry
    }

    // Operation numbers and float4 rows are the buffer ABI in chroma_adjust.
    private func pack(_ adjustment: Adjustment, range: AdjustmentMath.Range) -> (UInt32, [SIMD4<Float>]) {
        let unbounded = range == .unbounded
        if unbounded && AdjustmentMath.isUnboundedIdentity(adjustment) { return (20, [.zero]) }
        switch adjustment {
        case .brightnessContrast(let p):
            if p.useLegacy { return (0, [SIMD4(p.brightness / 255, p.contrast / 100, 0, 0)]) }
            if unbounded, p.usesEarlierFormula {
                return (15, [SIMD4(exp2(-2.5 * p.brightness / 150), p.contrast / 100, 1, 0), .zero])
            }
            if unbounded {
                let curve = BrightnessContrastCurve(p)
                return (15, [SIMD4(Float(curve.slope), Float(curve.contrast), 0, curve.darkens ? 1 : 0),
                             SIMD4(Float(curve.knee), Float(curve.steepness), Float(curve.bend), Float(BrightnessContrastCurve.kneeHeight))])
            }
            return (15, tables.rows(for: p))
        case .levels(let p):
            let rows = [p.rgb, p.red, p.green, p.blue].flatMap { c in
                [SIMD4(c.inputBlack, c.inputWhite, 1 / max(0.01, c.gamma), c.outputBlack),
                 SIMD4(c.outputWhite, c.isIdentity ? 1 : 0, 0, 0)]
            }
            return (1, rows)
        case .curves(let p):
            var rows = [SIMD4<Float>](repeating: .zero, count: 4)
            for (i, points) in [p.rgb, p.red, p.green, p.blue].enumerated() {
                let curve = AdjustmentCurve(points)
                rows[i] = SIMD4(Float(rows.count), unbounded && curve.isIdentity ? -1 : Float(curve.segments.count / 2), curve.first, curve.last)
                rows.append(contentsOf: curve.segments)
            }
            return (2, rows)
        case .exposure(let p):
            let row = SIMD4(exp2(p.exposure), p.offset, 1 / (max(0.01, p.gamma) * p.toneGamma), p.toneGamma)
            if unbounded {
                let encodedGain = p.offset == 0 && p.gamma == 1 ? exp2(p.exposure / p.toneGamma) : 0
                let limits = AdjustmentMath.exposureLimits(stops: p.exposure, tone: row.w, power: row.z)
                return (3, [row, SIMD4(encodedGain, limits.x, limits.y, p.exposure)])
            }
            return (3, [row])
        case .vibrance(let p):
            return (4, [SIMD4(p.vibrance / 100, p.saturation / 100, p.usesEarlierFormula ? 1 : 0, 0)])
        case .hueSaturation(let p):
            let ranges = p.activeRanges
            if !ranges.isEmpty {
                let master = SIMD4(p.hue / 360, p.saturation / 100, p.lightness / 100, Float(ranges.count))
                return (p.usesEarlierFormula ? 18 : 21, [master] + ranges.flatMap { [$0.bounds, SIMD4($0.shift, 0)] })
            }
            let colorize: Float = p.colorize ? (p.usesEarlierFormula ? -1 : 1) : 0
            return (p.colorize || p.usesEarlierFormula ? 5 : 19, [SIMD4(p.hue / 360, p.saturation / 100, p.lightness / 100, colorize)])
        case .colorBalance(let p):
            return (6, [SIMD4(p.shadows / 100, p.preserveLuminosity ? 1 : 0), SIMD4(p.midtones / 100, 0), SIMD4(p.highlights / 100, 0)])
        case .blackAndWhite(let p):
            return (7, [SIMD4(p.reds, p.yellows, p.greens, p.cyans) / 100,
                        SIMD4(p.blues / 100, p.magentas / 100, 0, 0), p.tint?.simd ?? .zero])
        case .photoFilter(let p):
            let color = p.color.simd
            return (8, [SIMD4(color.x, color.y, color.z, p.density / 100), SIMD4(p.preserveLuminosity ? 1 : 0, 0, 0, 0)])
        case .channelMixer(let p):
            return (9, [p.red / 100, p.green / 100, p.blue / 100, SIMD4(p.monochrome ? 1 : 0, 0, 0, 0)])
        case .selectiveColor(let p):
            let rows = SelectiveColorRange.allCases.map { (p.ranges[$0] ?? .zero) / 100 }
            return (10, [SIMD4(p.absolute ? 1 : 0, p.usesEarlierFormula ? 1 : 0, 0, 0)] + rows)
        case .invert:
            return (11, [.zero])
        case .posterize(let levels):
            return (12, [SIMD4(Float(clamp(levels, 2, 255)), 0, 0, 0)])
        case .threshold(let level):
            // The exact kernel compares integer Rec.601 numerators against the threshold rounded up.
            let cutoff = level.isNaN ? 65_535_001 : UInt32(clamp(ceil(Double(level) * 65_535_000), 0, 65_535_001))
            return (13, [SIMD4(level, Float(cutoff >> 16), Float(cutoff & 65535), 0)])
        case .gradientMap(let p):
            let stops = AdjustmentGradient(p.gradient).stops
            let rows = stops.flatMap { [SIMD4($0.location, clamp($0.midpoint, 0.01, 0.99), 0, 0), $0.color.simd] }
            return (14, [SIMD4(Float(stops.count), p.reverse ? 1 : 0, p.dither ? 1 : 0, 0)] + rows)
        case .desaturate:
            return (16, [.zero])
        }
    }
}

/// Brightness/Contrast tables by their settings. All passes share them, because each one has an `AdjustmentGPU` of its own.
final class BrightnessContrastTables: @unchecked Sendable {
    static let shared = BrightnessContrastTables()
    /// The longest table has 64 KB.
    static let limit = 64

    private let lock = NSLock()
    private var entries: [(params: BrightnessContrastParams, rows: [SIMD4<Float>])] = []
    private var builds = 0

    /// How many tables were built, and how many of them are kept.
    var counts: (built: Int, kept: Int) { lock.withLock { (builds, entries.count) } }

    func rows(for params: BrightnessContrastParams) -> [SIMD4<Float>] {
        if let rows = lock.withLock({ kept(params) }) { return rows }
        // Outside the lock, so that a long table doesn't hold up another encoder. Two may build the same one.
        let rows = Self.build(params)
        return lock.withLock {
            builds += 1
            if let rows = kept(params) { return rows }
            if entries.count == Self.limit { entries.removeFirst() }
            entries.append((params, rows))
            return rows
        }
    }

    /// Moves the table to the end, where it is dropped last.
    private func kept(_ params: BrightnessContrastParams) -> [SIMD4<Float>]? {
        guard let index = entries.lastIndex(where: { $0.params == params }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.rows
    }

    /// The curve is smooth and bounded, so the table can be sampled linearly. Only negative Brightness, which is steep next
    /// to white, needs the longer one. The first row also holds the last index.
    private static func build(_ params: BrightnessContrastParams) -> [SIMD4<Float>] {
        var rows: [SIMD4<Float>]
        if params.brightness < 0, !params.usesEarlierFormula {
            let curve = BrightnessContrastCurve(params)
            rows = (0...4096).map { SIMD4(Float(curve(Double($0) / 4096)), 0, 0, 0) }
        } else {
            rows = (AdjustmentMath.channelLUTs(.brightnessContrast(params), count: 1025)?.r ?? []).map { SIMD4($0, 0, 0, 0) }
        }
        rows[0].y = Float(rows.count - 1)
        return rows
    }
}

extension FilterEngine {
    /// Uses the document's domain when a raster was retained in a different storage format.
    package func applyDocumentAdjustment(_ adjustment: Adjustment, to raster: inout RasterContent,
                                         canvas: IntSize, selection: Selection?, mode: ColorMode,
                                         pixelFormat: PixelFormat) throws {
        let documentRange = AdjustmentMath.Range(pixelFormat: pixelFormat)
        guard documentRange != AdjustmentMath.Range(pixelFormat: raster.surface.format) else {
            try applyAdjustment(adjustment, to: &raster, canvas: canvas, selection: selection, mode: mode)
            return
        }
        if documentRange == .bounded {
            try applyBoundedFloatAdjustment(adjustment, to: &raster, selection: selection)
            return
        }
        var native = raster
        native.surface = native.surface.converted(to: pixelFormat)
        let baseline = native.surface.storageRevision
        try applyAdjustment(adjustment, to: &native, canvas: canvas, selection: selection, mode: mode)
        if native.surface.storageRevision != baseline { raster = native }
    }

    /// A retained Float32 raster in an integer document uses bounded math on its native samples.
    private func applyBoundedFloatAdjustment(_ adjustment: Adjustment, to raster: inout RasterContent,
                                             selection: Selection?) throws {
        guard let content = raster.contentBounds(), selection?.isEmpty != true else {
            throw FilterError.notEditable("There are no layer pixels to adjust.")
        }
        let bounds = content.intersection(selection?.bounds ?? content)
        guard !bounds.isEmpty else { throw FilterError.notEditable("The selection misses the layer.") }
        try editPointwise(&raster, in: bounds) { raster, tile in
            var pixels = raster.readFloatPixels(in: tile)
            guard pixels.contains(where: { $0.w > 0 }) else { return false }
            let region = MTLRegionMake2D(0, 0, tile.width, tile.height)
            let rowBytes = tile.width * MemoryLayout<SIMD4<Float>>.stride
            try withFilterFrame(format: .rgba32Float) { frame in
                let input = try frame.texture(tile.size, slot: .input)
                let output = try frame.texture(tile.size, slot: .output)
                pixels.withUnsafeBytes { bytes in
                    guard let address = bytes.baseAddress else { return }
                    input.replace(region: region, mipmapLevel: 0, withBytes: address, bytesPerRow: rowBytes)
                }
                try adjustments.encode(adjustment, input: input, output: output, origin: tile.origin,
                                       frameCommand: .legacy(frame.command), range: .bounded)
                try frame.complete()
                pixels.withUnsafeMutableBytes { bytes in
                    guard let address = bytes.baseAddress else { return }
                    output.getBytes(address, bytesPerRow: rowBytes, from: region, mipmapLevel: 0)
                }
            }
            raster.writeFloatPixels(pixels, in: tile, selection: selection)
            return true
        }
    }
}

extension MetalContext {
    func encodeFilterGrid(_ name: String, on command: any MTLCommandBuffer, width: Int, height: Int,
                          bind: (any MTLComputeCommandEncoder) -> Void) throws {
        let pipeline = try computePipeline(name)
        guard let encoder = command.makeComputeCommandEncoder() else {
            throw FilterError.gpu("Couldn’t create the \(name) compute encoder.")
        }
        encoder.setComputePipelineState(pipeline)
        bind(encoder)
        let columns = pipeline.threadExecutionWidth
        let rows = max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / columns))
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: columns, height: rows, depth: 1))
        encoder.endEncoding()
    }
}
