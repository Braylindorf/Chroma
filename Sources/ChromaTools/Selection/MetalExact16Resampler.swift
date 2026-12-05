import ChromaCore
import Foundation
import Metal
import simd

/// Resamples dense word rasters directly from straight device codes.
final class MetalExact16Resampler: @unchecked Sendable {
    static let shared = MetalExact16Resampler()

    // Interpolated samples with zero coverage are canonical clear. These two
    // patterns request Double sampling with or without a footprint coverage check.
    static let needsCoverage = SIMD4<UInt16>(.max, .max, .max, 0)
    static let needsInterior = SIMD4<UInt16>(.max, .max, 0, 0)
    static let flagSpan = 32

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLComputePipelineState

    private init?() {
        let options = MTLCompileOptions()
        options.mathMode = .safe
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: options),
              let function = library.makeFunction(name: "warpExact16"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
    }

    private struct Axis {
        var whole: SIMD2<Int32>
        var fraction: SIMD2<Float>

        init?(_ value: SIMD2<Double>) {
            guard abs(value.x) < 1e8, abs(value.y) < 1e8 else { return nil }
            let integer = value.rounded(.down)
            whole = SIMD2<Int32>(integer)
            fraction = SIMD2<Float>(value - integer)
        }
    }

    private struct Parameters {
        var size: SIMD2<Int32>
        var footprintRadius: SIMD2<Float>
        var width: UInt32
        var rows: UInt32
        var bicubic: UInt32
        var flagsPerRow: UInt32
    }

    typealias BandWriter = (IntRect, UnsafePointer<SIMD4<UInt16>>, UnsafeMutablePointer<SIMD4<UInt16>>,
                            UnsafePointer<UInt32>, Int) -> Void

    func render(_ raster: RasterContent, source: IntRect, output: IntRect, mapping: ImageMapping,
                interpolation: Interpolation, shouldContinue: () -> Bool, write: BandWriter) -> Bool {
        autoreleasepool {
            renderBands(raster, source: source, output: output, mapping: mapping, interpolation: interpolation,
                        shouldContinue: shouldContinue, write: write)
        }
    }

    private func renderBands(_ raster: RasterContent, source: IntRect, output: IntRect, mapping: ImageMapping,
                             interpolation: Interpolation, shouldContinue: () -> Bool, write: BandWriter) -> Bool {
        guard let (columns, rows, radius) = axes(source: source, output: output, mapping: mapping) else { return false }
        let pixelBytes = MemoryLayout<SIMD4<UInt16>>.stride
        let rowsPerBand = max(1, (16 << 20) / (output.width * Tile.size * pixelBytes)) * Tile.size
        let capacity = min(output.height, rowsPerBand)
        let flagsPerRow = (output.width + Self.flagSpan - 1) / Self.flagSpan
        let flagBytes = flagsPerRow * capacity * MemoryLayout<UInt32>.stride
        guard shouldContinue(),
              let input = device.makeBuffer(length: source.area * pixelBytes, options: .storageModeShared),
              let columnBuffer = upload(columns), let rowBuffer = upload(rows) else { return false }
        let firstInTile = (output.y - raster.offset.y) & (Tile.size - 1)
        var slots: [(words: any MTLBuffer, flags: any MTLBuffer)] = []
        for _ in 0..<(output.height + firstInTile <= rowsPerBand ? 1 : 2) {
            guard let words = device.makeBuffer(length: output.width * capacity * pixelBytes, options: .storageModeShared),
                  let flags = device.makeBuffer(length: flagBytes, options: .storageModeShared) else { return false }
            slots.append((words, flags))
        }
        _ = raster.copyExact16Words(in: source, to: input.contents(), detectVisibility: false)
        let width = pipeline.threadExecutionWidth
        let height = min(8, pipeline.maxTotalThreadsPerThreadgroup / width)

        func submit(y: Int, slot: Int) -> (any MTLCommandBuffer, IntRect)? {
            // A tile is written once, even when the document or raster is offset.
            let inTile = (y - raster.offset.y) & (Tile.size - 1)
            let count = min(output.maxY - y, rowsPerBand - inTile)
            guard shouldContinue(), let command = queue.makeCommandBuffer(),
                  let encoder = command.makeComputeCommandEncoder() else { return nil }
            let target = slots[slot]
            memset(target.flags.contents(), 0, count * flagsPerRow * MemoryLayout<UInt32>.stride)
            var params = Parameters(size: SIMD2(Int32(source.width), Int32(source.height)), footprintRadius: radius,
                                    width: UInt32(output.width), rows: UInt32(count),
                                    bicubic: interpolation == .bicubic ? 1 : 0, flagsPerRow: UInt32(flagsPerRow))
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(input, offset: 0, index: 0)
            encoder.setBuffer(target.words, offset: 0, index: 1)
            encoder.setBuffer(columnBuffer, offset: 0, index: 2)
            encoder.setBuffer(rowBuffer, offset: (y - output.y) * MemoryLayout<Axis>.stride, index: 3)
            encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 4)
            encoder.setBuffer(target.flags, offset: 0, index: 5)
            encoder.dispatchThreads(MTLSize(width: output.width, height: count, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
            encoder.endEncoding()
            command.commit()
            return (command, IntRect(x: output.x, y: y, width: output.width, height: count))
        }

        var slot = 0
        var pending = submit(y: output.minY, slot: slot)
        while let (command, band) = pending {
            command.waitUntilCompleted()
            guard command.status == .completed, shouldContinue() else { return false }
            let target = slots[slot]
            if band.maxY < output.maxY {
                slot = (slot + 1) % slots.count
                pending = submit(y: band.maxY, slot: slot)
                guard pending != nil else { return false }
            }
            // The GPU fills the next slot while the CPU copies this slot into native tiles.
            write(band, input.contents().assumingMemoryBound(to: SIMD4<UInt16>.self),
                  target.words.contents().assumingMemoryBound(to: SIMD4<UInt16>.self),
                  target.flags.contents().assumingMemoryBound(to: UInt32.self), flagsPerRow)
            if band.maxY == output.maxY { return true }
        }
        return false
    }

    private func upload(_ values: [Axis]) -> (any MTLBuffer)? {
        values.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { return nil }
            return device.makeBuffer(bytes: address, length: bytes.count, options: .storageModeShared)
        }
    }

    private func axes(source: IntRect, output: IntRect, mapping: ImageMapping) -> ([Axis], [Axis], SIMD2<Float>)? {
        let (a, b, c) = mapping.inverse.columns
        let x = Double(output.x) + 0.5, y = Double(output.y) + 0.5
        let center = a * x + b * y + c
        let origin = SIMD2(Double(source.x), Double(source.y))
        let start = SIMD2(center.x, center.y) / center.z - origin
        let dx = SIMD2(a.x, a.y) / center.z, dy = SIMD2(b.x, b.y) / center.z
        let radius = (simd_abs(dx) + simd_abs(dy)) * 0.5

        // A quad constructed from an affine transform can acquire a tiny projective term.
        // Bound its displacement over the destination, including the outer pixel footprint.
        let w = Double(output.width), h = Double(output.height)
        let drift = (abs(a.z) * w + abs(b.z) * h) / abs(center.z)
        let reach = simd_abs(start + origin) + simd_abs(dx) * w + simd_abs(dy) * h
        let absoluteError = simd_reduce_max(reach) * drift / (1 - drift)
        guard drift < 0.5, absoluteError < 1e-8, simd_reduce_max(radius) <= 4,
              max(abs(Double(source.x)), abs(Double(source.y)), abs(x), abs(y)) < 1e6 else { return nil }

        // Float32 never holds the full source coordinate. Split the two affine components
        // in Double, then combine only their subpixel fractions on the GPU.
        var columns: [Axis] = []
        columns.reserveCapacity(output.width)
        for i in 0..<output.width {
            guard let axis = Axis(dx * Double(i)) else { return nil }
            columns.append(axis)
        }
        var rows: [Axis] = []
        rows.reserveCapacity(output.height)
        for i in 0..<output.height {
            guard let axis = Axis(start + dy * Double(i)) else { return nil }
            rows.append(axis)
        }
        return (columns, rows, SIMD2<Float>(radius))
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Axis { int2 whole; float2 fraction; };

    struct Parameters {
        int2 size;
        float2 footprintRadius;
        uint width, rows, bicubic, flagsPerRow;
    };

    float4 associated(ushort4 words) {
        float4 v = float4(words) * (1.0f / 65535.0f);
        return float4(v.rgb * v.a, v.a);
    }

    float4 cubicWeights(float t) {
        float u = 1.0f - t;
        return float4(-0.5f * t * u * u, u * fma(-1.5f * t, t, 1.0f + t),
                      t * fma(-1.5f * u, u, 1.0f + u), -0.5f * u * t * t);
    }

    float4 texel(device const ushort4 *pixels, int2 p, int2 size) {
        int2 q = clamp(p, int2(0), size - 1);
        return associated(pixels[q.y * size.x + q.x]);
    }

    kernel void warpExact16(device const ushort4 *pixels [[buffer(0)]],
                            device ushort4 *output [[buffer(1)]],
                            device const Axis *columns [[buffer(2)]],
                            device const Axis *rows [[buffer(3)]],
                            constant Parameters &u [[buffer(4)]],
                            device atomic_uint *flags [[buffer(5)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= u.width || gid.y >= u.rows) return;
        device ushort4 &dst = output[gid.y * u.width + gid.x];
        const ushort4 needsCoverage = ushort4(65535, 65535, 65535, 0);
        const ushort4 needsInterior = ushort4(65535, 65535, 0, 0);
        int2 whole = columns[gid.x].whole + rows[gid.y].whole;
        float2 fraction = columns[gid.x].fraction + rows[gid.y].fraction;
        // Classify the full affine footprint using nearby integer boundaries.
        // The CPU evaluates exact subpixel coverage in the boundary strip.
        float2 lower = float2(whole) + fraction;
        float2 upper = float2(u.size - whole) - fraction;
        float2 margin = u.footprintRadius + 0.00001f;
        if (any(lower < -margin) || any(upper < -margin)) {
            dst = 0;
            return;
        }
        if (any(lower <= margin) || any(upper <= margin)) {
            dst = needsCoverage;
            atomic_store_explicit(flags + gid.y * u.flagsPerRow + gid.x / 32, 1, memory_order_relaxed);
            return;
        }

        float2 centered = fraction - 0.5f;
        float2 shift = floor(centered);
        int2 base = whole + int2(shift);
        float2 f = centered - shift;
        float4 value;
        float peak;
        if (u.bicubic == 0) {
            float4 a = texel(pixels, base, u.size);
            float4 b = texel(pixels, base + int2(1, 0), u.size);
            float4 c = texel(pixels, base + int2(0, 1), u.size);
            float4 d = texel(pixels, base + 1, u.size);
            value = mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
            peak = max(max(a.a, b.a), max(c.a, d.a));
        } else {
            float4 wx = cubicWeights(f.x), wy = cubicWeights(f.y);
            float4 lo = INFINITY, hi = -INFINITY;
            value = 0.0f;
            #pragma unroll
            for (int j = 0; j < 4; ++j) {
                float4 row = 0.0f;
                #pragma unroll
                for (int i = 0; i < 4; ++i) {
                    float4 tap = texel(pixels, base + int2(i - 1, j - 1), u.size);
                    row = fma(tap, wx[i], row);
                    lo = min(lo, tap);
                    hi = max(hi, tap);
                }
                value = fma(row, wy[j], value);
            }
            value = clamp(value, lo, hi);
            peak = hi.a;
        }

        if (peak == 0.0f) {
            dst = 0;
            return;
        }
        float alphaCode = value.a * 65535.0f;
        // Small coverage relative to the taps amplifies weight and sum errors on
        // unassociation. Also resolve alpha rounding through zero in Double.
        float alphaError = 0.3f * peak;
        if (alphaCode < 0.5f - alphaError) {
            dst = 0;
            return;
        }
        if (value.a < 0.75f * peak || alphaCode <= 0.5f + alphaError) {
            dst = needsInterior;
            atomic_store_explicit(flags + gid.y * u.flagsPerRow + gid.x / 32, 1, memory_order_relaxed);
            return;
        }
        ushort alpha = ushort(floor(alphaCode + 0.5f));
        if (alpha == 0) {
            dst = 0;
            return;
        }
        float3 straight = saturate(value.rgb / value.a);
        dst = ushort4(ushort3(floor(fma(straight, 65535.0f, 0.5f))), alpha);
    }
    """
}
