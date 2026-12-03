import ChromaCore
import Foundation
import Metal

/// Encodes adjustments as GPU work. The compositor mixes the result by layer opacity and mask.
public final class AdjustmentGPU: @unchecked Sendable {
    public let context: MetalContext
    public init(context: MetalContext = .shared) { self.context = context }

    private let cacheLock = NSLock()
    private var cache: [CachedAdjustment] = []
    private var exactChannelTable: CachedAdjustment?

    private struct CachedAdjustment {
        let adjustment: Adjustment
        let operation: UInt32
        let parameters: any MTLBuffer
    }

    /// Writes the adjustment into a same-size rgba16Float premultiplied texture.
    public func encode(_ adjustment: Adjustment, input: any MTLTexture, output: any MTLTexture,
                       commandBuffer: any MTLCommandBuffer) throws {
        try encode(adjustment, input: input, output: output, origin: .zero, commandBuffer: commandBuffer)
    }

    func encode(_ adjustment: Adjustment, input: any MTLTexture, output: any MTLTexture,
                origin: IntPoint, commandBuffer: any MTLCommandBuffer) throws {
        try encode(adjustment, input: input, output: output, origin: origin, frameCommand: .legacy(commandBuffer))
    }

    func encode(_ adjustment: Adjustment, input: any MTLTexture, output: any MTLTexture,
                origin: IntPoint, frameCommand: FrameCommand) throws {
        let prepared = try preparedAdjustment(adjustment)
        let pipeline = try context.computePipeline("chroma_adjust")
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
        let setup = CachedAdjustment(adjustment: adjustment, operation: 17, parameters: buffer)
        exactChannelTable = setup
        return setup
    }

    private func preparedAdjustment(_ adjustment: Adjustment) throws -> CachedAdjustment {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let index = cache.lastIndex(where: { $0.adjustment == adjustment }) {
            let hit = cache.remove(at: index)
            cache.append(hit)
            return hit
        }
        let (operation, rows) = Self.pack(adjustment)
        let buffer = rows.withUnsafeBytes { bytes -> (any MTLBuffer)? in
            guard let address = bytes.baseAddress else { return nil }
            return context.makeDisplayBuffer(bytes: address, length: bytes.count)
        }
        guard let buffer else { throw FilterError.gpu("Couldn’t allocate adjustment parameters.") }
        let entry = CachedAdjustment(adjustment: adjustment, operation: operation, parameters: buffer)
        if cache.count == 32 { cache.removeFirst() }
        cache.append(entry)
        return entry
    }

    // Operation numbers and float4 rows are the buffer ABI in chroma_adjust.
    private static func pack(_ adjustment: Adjustment) -> (UInt32, [SIMD4<Float>]) {
        switch adjustment {
        case .brightnessContrast(let p):
            if p.useLegacy { return (0, [SIMD4(p.brightness / 255, p.contrast / 100, 0, 0)]) }
            // The modern curve is smooth and bounded, so this table can be sampled linearly.
            let count = 1025
            let lut = AdjustmentMath.channelLUTs(adjustment, count: count)?.r ?? []
            return (15, lut.map { SIMD4($0, 0, 0, 0) })
        case .levels(let p):
            let rows = [p.rgb, p.red, p.green, p.blue].flatMap { c in
                [SIMD4(c.inputBlack, c.inputWhite, 1 / max(0.01, c.gamma), c.outputBlack),
                 SIMD4(c.outputWhite, 0, 0, 0)]
            }
            return (1, rows)
        case .curves(let p):
            var rows = [SIMD4<Float>](repeating: .zero, count: 4)
            for (i, points) in [p.rgb, p.red, p.green, p.blue].enumerated() {
                let curve = AdjustmentCurve(points)
                rows[i] = SIMD4(Float(rows.count), Float(curve.segments.count / 2), curve.first, curve.last)
                rows.append(contentsOf: curve.segments)
            }
            return (2, rows)
        case .exposure(let p):
            return (3, [SIMD4(exp2(p.exposure), p.offset, 1 / (max(0.01, p.gamma) * p.toneGamma), p.toneGamma)])
        case .vibrance(let p):
            return (4, [SIMD4(p.vibrance / 100, p.saturation / 100, 0, 0)])
        case .hueSaturation(let p):
            let ranges = p.activeRanges
            if !ranges.isEmpty {
                let master = SIMD4(p.hue / 360, p.saturation / 100, p.lightness / 100, Float(ranges.count))
                return (18, [master] + ranges.flatMap { [$0.bounds, SIMD4($0.shift, 0)] })
            }
            return (5, [SIMD4(p.hue / 360, p.saturation / 100, p.lightness / 100, p.colorize ? 1 : 0)])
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
            return (10, [SIMD4(p.absolute ? 1 : 0, 0, 0, 0)] + rows)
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
