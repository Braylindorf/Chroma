import ChromaCore
import Dispatch
import Metal
import simd

/// Samples bounded source windows on the GPU.
final class MetalImageResampler: @unchecked Sendable {
    static let shared = MetalImageResampler()
    private static let floatPipeline: (any MTLComputePipelineState)? = {
        guard let resampler = shared, let function = resampler.library.makeFunction(name: "warpFloatRGBA") else { return nil }
        return try? resampler.device.makeComputePipelineState(function: function)
    }()

    private static let wordMaskPipeline = makePipeline("warpWordMask")
    private static let wordAreaPipeline = makePipeline("warpWordArea")

    private static func makePipeline(_ name: String) -> (any MTLComputePipelineState)? {
        guard let resampler = shared, let function = resampler.library.makeFunction(name: name) else { return nil }
        return try? resampler.device.makeComputePipelineState(function: function)
    }

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let library: any MTLLibrary
    private let rgbaPipeline: any MTLComputePipelineState
    private let grayPipeline: any MTLComputePipelineState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.source, options: nil),
              let rgba = library.makeFunction(name: "warpRGBA"),
              let gray = library.makeFunction(name: "warpGray"),
              let rgbaPipeline = try? device.makeComputePipelineState(function: rgba),
              let grayPipeline = try? device.makeComputePipelineState(function: gray) else { return nil }
        self.device = device
        self.queue = queue
        self.library = library
        self.rgbaPipeline = rgbaPipeline
        self.grayPipeline = grayPipeline
    }

    private struct Parameters {
        var column0: SIMD4<Float>
        var column1: SIMD4<Float>
        var column2: SIMD4<Float>
        var sizes: SIMD4<UInt32>
        var method: UInt32
        var area: UInt32
        var permutation: UInt32
        var outside: UInt32
        var flagsPerRow: UInt32
    }

    func render(_ pixels: PixelBuffer, source: IntRect, output: IntRect, mapping: ImageMapping,
                interpolation: Interpolation, area: Bool,
                repair: @Sendable (Int, Int) -> SIMD4<Float>) -> PixelBuffer? {
        guard let input = upload(pixels.data),
              let result = device.makeBuffer(length: output.area * PixelBuffer.bytesPerPixel, options: .storageModeShared),
              let flags = dispatch(source: source, output: output, mapping: mapping,
                       interpolation: interpolation, area: area, outside: 0, pipeline: rgbaPipeline,
                       bind: { encoder in
                           encoder.setBuffer(input, offset: 0, index: 0)
                           encoder.setBuffer(result, offset: 0, index: 1)
                       }) else { return nil }
        let pixels = result.contents().assumingMemoryBound(to: SIMD4<Float16>.self)
        repairSamples(flags, pixels: pixels, output: output, stride: output.width) { simd_half(repair($0, $1)) }
        return readPixels(result, width: output.width, height: output.height)
    }

    func renderFloats(_ raster: RasterContent, source: IntRect, output: IntRect, mapping: ImageMapping,
                      interpolation: Interpolation, area: Bool, into result: inout RasterContent,
                      repair: @Sendable (Int, Int) -> SIMD4<Float>) -> Bool {
        guard let pipeline = Self.floatPipeline,
              let input = device.makeTexture(descriptor: floatTextureDescriptor(width: source.width, height: source.height,
                                                                                usage: .shaderRead)) else { return false }
        let bytesPerPixel = MemoryLayout<SIMD4<Float>>.stride
        raster.readFloatPixels(in: source).withUnsafeBytes { pixels in
            input.replace(region: MTLRegionMake2D(0, 0, source.width, source.height), mipmapLevel: 0,
                          withBytes: pixels.baseAddress!, bytesPerRow: source.width * bytesPerPixel)
        }
        let alignment = device.minimumLinearTextureAlignment(for: .rgba32Float)
        guard alignment > 0 else { return false }
        let rowBytes = (output.width * bytesPerPixel + alignment - 1) / alignment * alignment
        let descriptor = floatTextureDescriptor(width: output.width, height: output.height, usage: .shaderWrite)
        descriptor.allowGPUOptimizedContents = false
        guard let buffer = device.makeBuffer(length: rowBytes * output.height, options: .storageModeShared),
              let target = buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: rowBytes),
              let flags = dispatch(source: source, output: output, mapping: mapping,
                       interpolation: interpolation, area: area, outside: 0, pipeline: pipeline,
                       bind: { encoder in
                           encoder.setTexture(input, index: 0)
                           encoder.setTexture(target, index: 1)
                       }) else { return false }
        let stride = rowBytes / bytesPerPixel
        let pointer = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        repairSamples(flags, pixels: pointer, output: output, stride: stride, sample: repair)
        let pixels = UnsafeBufferPointer(start: pointer, count: stride * output.height)
        result.writeResampledFloats(pixels, stride: stride, in: output)
        return true
    }

    private func floatTextureDescriptor(width: Int, height: Int, usage: MTLTextureUsage) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                                                                  width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = usage
        return descriptor
    }

    private func readPixels(_ buffer: any MTLBuffer, width: Int, height: Int) -> PixelBuffer {
        let components = UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: Float16.self),
                                             count: width * height * 4)
        return PixelBuffer(width: width, height: height, data: Array(components))
    }

    func renderMask<Code: FixedWidthInteger & UnsignedInteger>(
        _ mask: UnsafePointer<Code>, source: IntRect, window: IntRect, output: IntRect, mapping: ImageMapping,
        interpolation: Interpolation, area: Bool, outside: Code, repair: @Sendable (Int, Int) -> Code
    ) -> [Code]? {
        let byteCount = MemoryLayout<Code>.stride
        guard let pipeline = byteCount == 1 ? grayPipeline : Self.wordMaskPipeline,
              let input = device.makeBuffer(length: window.area * byteCount, options: .storageModeShared),
              let target = device.makeBuffer(length: output.area * byteCount, options: .storageModeShared)
        else { return nil }
        let packed = input.contents().assumingMemoryBound(to: Code.self)
        for y in 0..<window.height {
            let start = (window.y - source.y + y) * source.width + window.x - source.x
            (packed + y * window.width).initialize(from: mask + start, count: window.width)
        }
        guard let flags = dispatch(source: window, output: output, mapping: mapping, interpolation: interpolation,
                       area: area, outside: UInt32(outside), pipeline: pipeline, bind: {
                           $0.setBuffer(input, offset: 0, index: 0)
                           $0.setBuffer(target, offset: 0, index: 1)
                       }) else { return nil }
        let pixels = target.contents().assumingMemoryBound(to: Code.self)
        repairSamples(flags, pixels: pixels, output: output, stride: output.width, sample: repair)
        let data = UnsafeBufferPointer(start: pixels, count: output.area)
        return Array(data)
    }

    func renderExactArea(_ raster: RasterContent, source: IntRect, output: IntRect, mapping: ImageMapping,
                         interpolation: Interpolation, repair: @Sendable (Int, Int) -> SIMD4<UInt16>,
                         write: (UnsafeRawPointer) -> Void) -> Bool {
        let bytes = MemoryLayout<SIMD4<UInt16>>.stride
        guard let pipeline = Self.wordAreaPipeline,
              let input = device.makeBuffer(length: source.area * bytes, options: .storageModeShared),
              let target = device.makeBuffer(length: output.area * bytes, options: .storageModeShared) else { return false }
        _ = raster.copyExact16Words(in: source, to: input.contents(), detectVisibility: false)
        guard let flags = dispatch(source: source, output: output, mapping: mapping, interpolation: interpolation,
                       area: true, outside: 0, pipeline: pipeline, bind: {
                           $0.setBuffer(input, offset: 0, index: 0)
                           $0.setBuffer(target, offset: 0, index: 1)
                       }) else { return false }
        let words = target.contents().assumingMemoryBound(to: SIMD4<UInt16>.self)
        repairSamples(flags, pixels: words, output: output, stride: output.width, sample: repair)
        write(words)
        return true
    }

    /// A scale by a whole fraction puts every Nearest Neighbor sample on a boundary, so there can be as many as pixels.
    private func repairSamples<Pixel>(_ flags: any MTLBuffer, pixels: UnsafeMutablePointer<Pixel>,
                                      output: IntRect, stride pitch: Int, sample: @Sendable (Int, Int) -> Pixel) {
        // Each lane writes rows of its own.
        nonisolated(unsafe) let pixels = pixels
        nonisolated(unsafe) let words = flags.contents().assumingMemoryBound(to: UInt32.self)
        let wordsPerRow = (output.width + 31) / 32, lanes = min(8, max(1, output.height / 32))
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            for y in stride(from: lane, to: output.height, by: lanes) {
                for i in 0..<wordsPerRow {
                    var bits = words[y * wordsPerRow + i]
                    while bits != 0 {
                        let x = i * 32 + bits.trailingZeroBitCount
                        pixels[y * pitch + x] = sample(output.x + x, output.y + y)
                        bits &= bits - 1
                    }
                }
            }
        }
    }

    private func upload<Element>(_ values: [Element]) -> (any MTLBuffer)? {
        values.withUnsafeBytes { buffer in
            buffer.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: buffer.count, options: .storageModeShared) }
        }
    }

    private func dispatch(source: IntRect, output: IntRect,
                          mapping: ImageMapping, interpolation: Interpolation, area: Bool, outside: UInt32,
                          pipeline: any MTLComputePipelineState,
                          bind: (any MTLComputeCommandEncoder) -> Void) -> (any MTLBuffer)? {
        let flagsPerRow = (output.width + 31) / 32
        let flagBytes = flagsPerRow * output.height * MemoryLayout<UInt32>.stride
        guard let flags = device.makeBuffer(length: flagBytes, options: .storageModeShared),
              let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
        else { return nil }
        memset(flags.contents(), 0, flagBytes)
        let toDocument = ImageMapping(CGAffineTransform(translationX: Double(output.x), y: Double(output.y))).forward
        let toSource = ImageMapping(CGAffineTransform(translationX: -Double(source.x), y: -Double(source.y))).forward
        let local = toSource * mapping.inverse * toDocument
        func floatColumn(_ c: SIMD3<Double>) -> SIMD4<Float> { SIMD4(Float(c.x), Float(c.y), Float(c.z), 0) }
        let method: UInt32 = switch interpolation {
        case .nearestNeighbor: 0
        case .bilinear: 1
        case .bicubic: 2
        }
        var params = Parameters(column0: floatColumn(local.columns.0), column1: floatColumn(local.columns.1),
                                column2: floatColumn(local.columns.2),
                                sizes: SIMD4(UInt32(source.width), UInt32(source.height),
                                             UInt32(output.width), UInt32(output.height)),
                                method: method, area: area ? 1 : 0, permutation: mapping.isPixelPermutation ? 1 : 0,
                                outside: outside, flagsPerRow: UInt32(flagsPerRow))
        encoder.setComputePipelineState(pipeline)
        bind(encoder)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 2)
        encoder.setBuffer(flags, offset: 0, index: 3)
        let width = pipeline.threadExecutionWidth
        let height = max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / width))
        encoder.dispatchThreads(MTLSize(width: output.width, height: output.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        return command.status == .completed ? flags : nil
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Parameters {
        float4 column0, column1, column2;
        uint4 sizes;
        uint method, area, permutation, outside, flagsPerRow;
    };

    float2 sourcePoint(float2 p, constant Parameters &u) {
        float3 point = u.column0.xyz * p.x + u.column1.xyz * p.y + u.column2.xyz;
        return point.xy / point.z;
    }

    bool inside(float2 point, float2 size) {
        return all(point >= 0.0f) && all(point < size);
    }

    float4 decoded(half4 value) { return float4(value); }
    float4 decoded(uchar value) { return float4(float(value) / 255.0f, 0.0f, 0.0f, 1.0f); }

    float4 decoded(ushort value) { return float4(float(value) / 65535.0f, 0.0f, 0.0f, 1.0f); }
    float4 decoded(ushort4 value) {
        float4 straight = float4(value) / 65535.0f;
        return straight * float4(straight.aaa, 1.0f);
    }

    template<typename Pixel>
    float4 texel(device const Pixel *pixels, int2 p, uint2 size) {
        int2 q = clamp(p, int2(0), int2(size) - 1);
        return decoded(pixels[uint(q.y) * size.x + uint(q.x)]);
    }

    float4 texel(texture2d<float, access::read> pixels, int2 p, uint2 size) {
        return pixels.read(uint2(clamp(p, int2(0), int2(size) - 1)));
    }

    float cubic(float x) {
        x = abs(x);
        if (x <= 1.0f) return ((1.5f * x - 2.5f) * x) * x + 1.0f;
        if (x < 2.0f) return ((-0.5f * x + 2.5f) * x - 4.0f) * x + 2.0f;
        return 0.0f;
    }

    float4 cubicWeights(float t) {
        float u = 1.0f - t;
        return float4(-0.5f * t * u * u, u * (1.0f + t - 1.5f * t * t),
                       t * (1.0f + u - 1.5f * u * u), -0.5f * u * t * t);
    }

    template<typename Pixels>
    float4 sampleAt(Pixels pixels, float2 p, uint2 size, uint method, bool exact) {
        if (method == 0) return texel(pixels, int2(floor(p)), size);
        float2 centered = p - 0.5f;
        int2 base = int2(floor(centered));
        float2 f = fract(centered);
        if (method == 1) {
            float4 a = mix(texel(pixels, base, size), texel(pixels, base + int2(1, 0), size), f.x);
            float4 b = mix(texel(pixels, base + int2(0, 1), size), texel(pixels, base + 1, size), f.x);
            return mix(a, b, f.y);
        }
        float4 value = 0.0f, lo = INFINITY, hi = -INFINITY;
        float4 wx = cubicWeights(f.x), wy = cubicWeights(f.y);
        for (int y = -1; y <= 2; ++y) {
            for (int x = -1; x <= 2; ++x) {
                float4 c = texel(pixels, base + int2(x, y), size);
                if (exact) value = fma(c, wx[x + 1] * wy[y + 1], value);
                else value += c * cubic(float(x) - f.x) * cubic(float(y) - f.y);
                lo = min(lo, c);
                hi = max(hi, c);
            }
        }
        value = clamp(value, lo, hi);
        return value.a > 0.0f ? value : float4(0.0f);
    }

    template<typename Pixels>
    float4 areaSample(Pixels pixels, float2 a, float2 b, uint2 size) {
        float2 extent = b - a;
        float area = extent.x * extent.y;
        float2 first = max(a, 0.0f), last = min(b, float2(size));
        if (any(first >= last)) return 0.0f;
        float4 color = 0.0f;
        for (int y = int(floor(first.y)); y < int(ceil(last.y)); ++y) {
            float wy = min(float(y + 1), last.y) - max(float(y), first.y);
            for (int x = int(floor(first.x)); x < int(ceil(last.x)); ++x) {
                float wx = min(float(x + 1), last.x) - max(float(x), first.x);
                color += texel(pixels, int2(x, y), size) * (wx * wy / area);
            }
        }
        return color;
    }

    // A probe on a boundary can change coverage by 1/16 if its coordinate
    // rounds across the boundary in Float32. Re-evaluate these probes in Double.
    bool ambiguousEdge(float2 p, float2 size, float margin) {
        return all(p >= -margin) && all(p <= size + margin)
            && any(min(abs(p), abs(size - p)) <= margin);
    }

    bool ambiguousNearest(float2 p) {
        return any(abs(p - rint(p)) < 0.002f);
    }

    void requestRepair(device atomic_uint *flags, constant Parameters &u, uint2 tid) {
        atomic_fetch_or_explicit(flags + tid.y * u.flagsPerRow + tid.x / 32,
                                 1u << (tid.x % 32), memory_order_relaxed);
    }

    template<typename Pixels>
    float4 warp(Pixels pixels, constant Parameters &u, uint2 tid, device atomic_uint *flags, bool exact = false) {
        float2 p = float2(tid) + 0.5f;
        float2 source = sourcePoint(p, u);
        float2 size = float2(u.sizes.xy);
        if (u.permutation) {
            return inside(source, size) ? sampleAt(pixels, source, u.sizes.xy, 0, exact) : float4(0);
        }
        float2 tl = sourcePoint(p - 0.5f, u), br = sourcePoint(p + 0.5f, u);
        if (u.area && any((br - tl) > 1.00001f)) {
            return areaSample(pixels, tl, br, u.sizes.xy);
        }
        float2 bl = sourcePoint(p + float2(-0.5f, 0.5f), u);
        float2 tr = sourcePoint(p + float2(0.5f, -0.5f), u);
        const float margin = 0.002f;
        float2 low = min(min(tl, br), min(bl, tr));
        float2 high = max(max(tl, br), max(bl, tr));
        if (any(high < -margin) || any(low > size + margin)) return float4(0);
        if (all(low > margin) && all(high < size - margin)) {
            if (u.method == 0 && ambiguousNearest(source)) requestRepair(flags, u, tid);
            return sampleAt(pixels, source, u.sizes.xy, u.method, exact);
        }
        float2 sum = 0.0f;
        bool repair = false;
        uint hits = 0;
        for (uint y = 0; y < 4; ++y) {
            for (uint x = 0; x < 4; ++x) {
                float2 q = sourcePoint(p + (float2(x, y) - 1.5f) / 4.0f, u);
                if (inside(q, size)) { sum += q; ++hits; }
                repair |= ambiguousEdge(q, size, margin);
            }
        }
        if (repair || (hits && u.method == 0 && ambiguousNearest(sum / float(hits)))) {
            requestRepair(flags, u, tid);
        }
        return hits ? sampleAt(pixels, sum / float(hits), u.sizes.xy, u.method, exact) * (float(hits) / 16.0f)
                    : float4(0);
    }

    kernel void warpRGBA(device const half4 *pixels [[buffer(0)]], device half4 *output [[buffer(1)]],
                         constant Parameters &u [[buffer(2)]], device atomic_uint *flags [[buffer(3)]],
                         uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= u.sizes.zw)) return;
        output[tid.y * u.sizes.z + tid.x] = half4(warp(pixels, u, tid, flags));
    }

    kernel void warpFloatRGBA(texture2d<float, access::read> pixels [[texture(0)]],
                              texture2d<float, access::write> output [[texture(1)]],
                              constant Parameters &u [[buffer(2)]], device atomic_uint *flags [[buffer(3)]],
                         uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= u.sizes.zw)) return;
        output.write(warp(pixels, u, tid, flags), tid);
    }

    kernel void warpGray(device const uchar *pixels [[buffer(0)]], device uchar *output [[buffer(1)]],
                         constant Parameters &u [[buffer(2)]], device atomic_uint *flags [[buffer(3)]],
                         uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= u.sizes.zw)) return;
        float4 value = warp(pixels, u, tid, flags);
        float gray = saturate(value.x + (float(u.outside) / 255.0f) * (1.0f - value.w));
        output[tid.y * u.sizes.z + tid.x] = uchar(gray * 255.0f + 0.5f);
    }

    kernel void warpWordMask(device const ushort *pixels [[buffer(0)]], device ushort *output [[buffer(1)]],
                             constant Parameters &u [[buffer(2)]], device atomic_uint *flags [[buffer(3)]],
                         uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= u.sizes.zw)) return;
        float4 value = warp(pixels, u, tid, flags, true);
        float gray = saturate(value.x + (float(u.outside) / 65535.0f) * (1.0f - value.w));
        output[tid.y * u.sizes.z + tid.x] = ushort(gray * 65535.0f + 0.5f);
    }

    kernel void warpWordArea(device const ushort4 *pixels [[buffer(0)]], device ushort4 *output [[buffer(1)]],
                             constant Parameters &u [[buffer(2)]], device atomic_uint *flags [[buffer(3)]],
                         uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= u.sizes.zw)) return;
        float4 value = warp(pixels, u, tid, flags, true);
        ushort alpha = ushort(saturate(value.a) * 65535.0f + 0.5f);
        output[tid.y * u.sizes.z + tid.x] = alpha
            ? ushort4(ushort3(saturate(value.rgb / value.a) * 65535.0f + 0.5f), alpha)
            : ushort4(0);
    }
    """
}
