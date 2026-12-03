import ChromaCore
import Metal
import simd

/// GPU path for dense image operations. The CPU sampler handles sparse surfaces and Metal failures.
final class MetalImageResampler: @unchecked Sendable {
    static let shared = MetalImageResampler()
    static let contiguousPixelLimit = 16_777_216
    private static let floatPipeline: (any MTLComputePipelineState)? = {
        guard let resampler = shared, let function = resampler.library.makeFunction(name: "warpFloatRGBA") else { return nil }
        return try? resampler.device.makeComputePipelineState(function: function)
    }()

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
        var firstRow: UInt32
    }

    func render(_ pixels: PixelBuffer, source: IntRect, output: IntRect, mapping: ImageMapping,
                interpolation: Interpolation, area: Bool) -> PixelBuffer? {
        guard let input = upload(pixels.data),
              let result = device.makeBuffer(length: output.area * PixelBuffer.bytesPerPixel, options: .storageModeShared),
              dispatch(source: source, output: output, mapping: mapping,
                       interpolation: interpolation, area: area, outside: 0, pipeline: rgbaPipeline,
                       firstRow: 0, rows: output.height, bind: { encoder in
                           encoder.setBuffer(input, offset: 0, index: 0)
                           encoder.setBuffer(result, offset: 0, index: 1)
                       }) else { return nil }
        return readPixels(result, width: output.width, height: output.height)
    }

    func renderRaster(_ pixels: PixelBuffer, source: IntRect, output: IntRect, mapping: ImageMapping,
                      interpolation: Interpolation, area: Bool, format: PixelFormat) -> RasterContent? {
        if output.area <= Self.contiguousPixelLimit {
            return render(pixels, source: source, output: output, mapping: mapping, interpolation: interpolation,
                          area: area).map { RasterContent(buffer: $0, at: output.origin, format: format) }
        }
        // Reuse about 16 MiB of scratch, rounded to whole tile rows. Keep the last partial band
        // inside the original output bounds and sample with the same mapping across band edges.
        let rowsPerBand = max(1, 2_097_152 / (output.width * Tile.size)) * Tile.size
        guard let input = upload(pixels.data),
              let result = device.makeBuffer(length: output.width * rowsPerBand * PixelBuffer.bytesPerPixel,
                                             options: .storageModeShared) else { return nil }
        var raster = RasterContent(format: format, at: output.origin)
        for firstRow in stride(from: 0, to: output.height, by: rowsPerBand) {
            let rows = min(rowsPerBand, output.height - firstRow)
            guard dispatch(source: source, output: output, mapping: mapping,
                           interpolation: interpolation, area: area, outside: 0, pipeline: rgbaPipeline,
                           firstRow: firstRow, rows: rows, bind: { encoder in
                               encoder.setBuffer(input, offset: 0, index: 0)
                               encoder.setBuffer(result, offset: 0, index: 1)
                           }) else { return nil }
            let band = readPixels(result, width: output.width, height: rows)
            raster.write(band, atDocument: IntPoint(x: output.x, y: output.y + firstRow))
        }
        return raster
    }

    func renderFloatRaster(_ raster: RasterContent, source: IntRect, output: IntRect, mapping: ImageMapping,
                           interpolation: Interpolation, area: Bool, shouldContinue: () -> Bool) -> RasterContent? {
        let textureLimit = 16_384
        guard shouldContinue(), max(source.width, source.height, output.width) <= textureLimit,
              let pipeline = Self.floatPipeline,
              let input = device.makeTexture(descriptor: floatTextureDescriptor(width: source.width, height: source.height,
                                                                                usage: .shaderRead)) else { return nil }
        let bytesPerPixel = MemoryLayout<SIMD4<Float>>.stride
        raster.readFloatPixels(in: source).withUnsafeBytes { pixels in
            if let base = pixels.baseAddress {
                input.replace(region: MTLRegionMake2D(0, 0, source.width, source.height), mipmapLevel: 0,
                              withBytes: base, bytesPerRow: source.width * bytesPerPixel)
            }
        }

        // Reuse a bounded Float32 output texture, keeping tile boundaries aligned across bands.
        let alignment = device.minimumLinearTextureAlignment(for: .rgba32Float)
        guard alignment > 0 else { return nil }
        let rowBytes = (output.width * bytesPerPixel + alignment - 1) / alignment * alignment
        let rowsPerBand = min(output.height, textureLimit, max(1, (16 << 20) / (rowBytes * Tile.size)) * Tile.size)
        let descriptor = floatTextureDescriptor(width: output.width, height: rowsPerBand, usage: .shaderWrite)
        descriptor.allowGPUOptimizedContents = false
        guard let buffer = device.makeBuffer(length: rowBytes * rowsPerBand, options: .storageModeShared),
              let band = buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: rowBytes) else { return nil }
        let rowStride = rowBytes / bytesPerPixel
        let base = buffer.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        var result = RasterContent(format: .rgba32f, at: output.origin)
        for firstRow in stride(from: 0, to: output.height, by: rowsPerBand) {
            let rows = min(rowsPerBand, output.height - firstRow)
            guard shouldContinue(),
                  dispatch(source: source, output: output, mapping: mapping, interpolation: interpolation,
                           area: area, outside: 0, pipeline: pipeline, firstRow: firstRow, rows: rows, bind: { encoder in
                               encoder.setTexture(input, index: 0)
                               encoder.setTexture(band, index: 1)
                           }),
                  shouldContinue() else { return nil }
            let rect = IntRect(x: output.x, y: output.y + firstRow, width: output.width, height: rows)
            let pixels = UnsafeBufferPointer(start: base, count: rowStride * rows)
            result.writeFloatPixels(pixels, stride: rowStride, in: rect)
        }
        return result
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

    func renderGray(_ mask: GrayBuffer, source: IntRect, output: IntRect, mapping: ImageMapping,
                    interpolation: Interpolation, area: Bool, outside: UInt8) -> GrayBuffer? {
        guard let input = upload(mask.data),
              let result = device.makeBuffer(length: output.area, options: .storageModeShared),
              dispatch(source: source, output: output, mapping: mapping,
                       interpolation: interpolation, area: area, outside: outside, pipeline: grayPipeline,
                       firstRow: 0, rows: output.height, bind: { encoder in
                           encoder.setBuffer(input, offset: 0, index: 0)
                           encoder.setBuffer(result, offset: 0, index: 1)
                       }) else { return nil }
        let data = UnsafeBufferPointer(start: result.contents().assumingMemoryBound(to: UInt8.self), count: output.area)
        return GrayBuffer(width: output.width, height: output.height, data: Array(data))
    }

    private func upload<Element>(_ values: [Element]) -> (any MTLBuffer)? {
        values.withUnsafeBytes { buffer in
            buffer.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: buffer.count, options: .storageModeShared) }
        }
    }

    private func dispatch(source: IntRect, output: IntRect,
                          mapping: ImageMapping, interpolation: Interpolation, area: Bool, outside: UInt8,
                          pipeline: any MTLComputePipelineState, firstRow: Int, rows: Int,
                          bind: (any MTLComputeCommandEncoder) -> Void) -> Bool {
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else { return false }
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
                                             UInt32(output.width), UInt32(rows)),
                                method: method, area: area ? 1 : 0, permutation: mapping.isPixelPermutation ? 1 : 0,
                                outside: UInt32(outside), firstRow: UInt32(firstRow))
        encoder.setComputePipelineState(pipeline)
        bind(encoder)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 2)
        let width = pipeline.threadExecutionWidth
        let height = max(1, min(8, pipeline.maxTotalThreadsPerThreadgroup / width))
        encoder.dispatchThreads(MTLSize(width: output.width, height: rows, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        return command.status == .completed
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Parameters {
        float4 column0, column1, column2;
        uint4 sizes;
        uint method, area, permutation, outside, firstRow;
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

    template<typename Pixels>
    float4 sampleAt(Pixels pixels, float2 p, uint2 size, uint method) {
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
        for (int y = -1; y <= 2; ++y) {
            for (int x = -1; x <= 2; ++x) {
                float4 c = texel(pixels, base + int2(x, y), size);
                value += c * cubic(float(x) - f.x) * cubic(float(y) - f.y);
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

    template<typename Pixels>
    float4 warp(Pixels pixels, constant Parameters &u, uint2 tid) {
        float2 p = float2(tid) + 0.5f;
        float2 source = sourcePoint(p, u);
        float2 size = float2(u.sizes.xy);
        if (u.permutation) {
            return inside(source, size) ? sampleAt(pixels, source, u.sizes.xy, 0) : float4(0);
        }
        float2 tl = sourcePoint(p - 0.5f, u), br = sourcePoint(p + 0.5f, u);
        if (u.area && any((br - tl) > 1.00001f)) {
            return areaSample(pixels, tl, br, u.sizes.xy);
        }
        if (inside(tl, size) && inside(br, size)
            && inside(sourcePoint(p + float2(-0.5f, 0.5f), u), size)
            && inside(sourcePoint(p + float2(0.5f, -0.5f), u), size)) {
            return sampleAt(pixels, source, u.sizes.xy, u.method);
        }
        float2 sum = 0.0f;
        uint hits = 0;
        for (uint y = 0; y < 4; ++y) {
            for (uint x = 0; x < 4; ++x) {
                float2 q = sourcePoint(p + (float2(x, y) - 1.5f) / 4.0f, u);
                if (inside(q, size)) { sum += q; ++hits; }
            }
        }
        return hits ? sampleAt(pixels, sum / float(hits), u.sizes.xy, u.method) * (float(hits) / 16.0f)
                    : float4(0);
    }

    kernel void warpRGBA(device const half4 *pixels [[buffer(0)]], device half4 *output [[buffer(1)]],
                         constant Parameters &u [[buffer(2)]], uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= u.sizes.zw)) return;
        output[tid.y * u.sizes.z + tid.x] = half4(warp(pixels, u, tid + uint2(0, u.firstRow)));
    }

    kernel void warpFloatRGBA(texture2d<float, access::read> pixels [[texture(0)]],
                              texture2d<float, access::write> output [[texture(1)]],
                              constant Parameters &u [[buffer(2)]], uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= u.sizes.zw)) return;
        output.write(warp(pixels, u, tid + uint2(0, u.firstRow)), tid);
    }

    kernel void warpGray(device const uchar *pixels [[buffer(0)]], device uchar *output [[buffer(1)]],
                         constant Parameters &u [[buffer(2)]], uint2 tid [[thread_position_in_grid]]) {
        if (any(tid >= u.sizes.zw)) return;
        float4 value = warp(pixels, u, tid);
        float gray = saturate(value.x + (float(u.outside) / 255.0f) * (1.0f - value.w));
        output[tid.y * u.sizes.z + tid.x] = uchar(gray * 255.0f + 0.5f);
    }
    """
}
