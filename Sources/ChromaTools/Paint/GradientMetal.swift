import ChromaCore
import Foundation
import Metal

/// Keeps the base and selection in shared Metal buffers throughout a large
/// gradient drag. Other blend modes use the CPU BlendMath reference path.
final class GradientMetal {
    private struct Backend: Sendable {
        let device: any MTLDevice
        let queue: any MTLCommandQueue
        let pipeline: any MTLComputePipelineState

        init?() {
            guard let device = MTLCreateSystemDefaultDevice(),
                  let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: GradientMetal.shader, options: nil),
                  let function = library.makeFunction(name: "paintGradient"),
                  let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
            self.device = device
            self.queue = queue
            self.pipeline = pipeline
        }
    }

    private struct Parameters {
        let origin: SIMD2<Float>
        let parallel: SIMD2<Float>
        let region: SIMD2<Int32>
        let width: UInt32
        let height: UInt32
        let style: UInt32
        let flags: UInt32
        let lutCount: UInt32
        let opacity: Float
    }

    private static let backend = Backend()
    private let area: IntRect
    private let destination: PaintDestination
    private let paint: GradientPaint
    private let basePixels: any MTLBuffer
    private let selection: any MTLBuffer
    private let table: any MTLBuffer
    private let output: any MTLBuffer
    private let format: PixelFormat

    init?(destination: PaintDestination, paint: GradientPaint) {
        let area = destination.selectionBounds
        guard area.area >= 128 * 1024, !destination.original.usesExact16Storage, !destination.isMask, paint.mode == .normal,
              case .raster(let raster) = destination.original, let device = Self.backend?.device else { return nil }
        let mask = destination.selection?.cropped(to: area).data ?? [255]
        let format = raster.surface.format
        let bytes = area.area * format.bytesPerPixel
        let options: MTLResourceOptions = .storageModeShared
        func makeBuffer<T>(_ array: [T]) -> (any MTLBuffer)? {
            array.withUnsafeBytes { raw in
                guard let address = raw.baseAddress else { return nil }
                return device.makeBuffer(bytes: address, length: raw.count, options: options)
            }
        }
        let baseBuffer = format == .rgba32f
            ? makeBuffer(raster.readFloatPixels(in: area))
            : makeBuffer(destination.original.read(area).data)
        let colors = paint.floatStops.map { stops in
            stops.flatMap { [SIMD4($0.location, $0.midpoint, 0, 0), $0.color.simd] }
        } ?? paint.lut
        guard !colors.isEmpty, let base = baseBuffer, let selection = makeBuffer(mask),
              let table = makeBuffer(colors),
              let output = device.makeBuffer(length: bytes, options: options) else { return nil }
        self.area = area
        self.destination = destination
        self.paint = paint
        self.basePixels = base
        self.selection = selection
        self.table = table
        self.output = output
        self.format = format
    }

    /// Nil delegates this preview to the CPU path if Metal is unavailable.
    func render(_ axis: GradientAxis, from base: Layer) -> AreaPaintResult? {
        guard let backend = Self.backend, let command = backend.queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else { return nil }
        let style: UInt32
        switch axis.style {
        case .linear: style = 0
        case .radial: style = 1
        case .angle: style = 2
        case .reflected: style = 3
        case .diamond: style = 4
        }
        var flags: UInt32 = 0
        if paint.reverse { flags |= 1 }
        if paint.dither { flags |= 2 }
        if destination.selection != nil { flags |= 4 }
        if destination.preserveTransparency { flags |= 8 }
        if format == .rgba8 { flags |= 16 }
        if format == .rgba32f { flags |= 32 }
        if paint.floatStops != nil { flags |= 64 }
        var params = Parameters(origin: axis.origin, parallel: axis.parallel,
                                region: SIMD2(Int32(area.x), Int32(area.y)),
                                width: UInt32(area.width), height: UInt32(area.height), style: style,
                                flags: flags, lutCount: UInt32(paint.floatStops?.count ?? paint.lut.count), opacity: paint.opacity)
        encoder.setComputePipelineState(backend.pipeline)
        encoder.setBuffer(basePixels, offset: 0, index: 0)
        encoder.setBuffer(selection, offset: 0, index: 1)
        encoder.setBuffer(table, offset: 0, index: 2)
        encoder.setBuffer(output, offset: 0, index: 3)
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 4)
        encoder.dispatchThreads(MTLSize(width: area.width, height: area.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: backend.pipeline.threadExecutionWidth, height: 4, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { return nil }
        var layer = base
        let dirty = writePreview(into: &layer)
        return AreaPaintResult(destination: destination, layer: layer, dirty: dirty)
    }

    private func writePreview(into layer: inout Layer) -> IntRect? {
        let source = output.contents()
        let bpp = format.bytesPerPixel
        var dirty: IntRect?
        layer.withPixels { raster in
            let offset = raster.offset
            for coord in TiledSurface.tileCoords(covering: area.offsetBy(dx: -offset.x, dy: -offset.y)) {
                let tile = TiledSurface.tileRect(coord).offset(by: offset)
                let overlap = area.intersection(tile)
                let changed = raster.surface.editTileBytes(at: coord) { address in
                    var changed = false
                    let rowBytes = overlap.width * bpp
                    for y in overlap.minY..<overlap.maxY {
                        let src = ((y - area.y) * area.width + overlap.x - area.x) * bpp
                        let dst = ((y - tile.y) * Tile.size + overlap.x - tile.x) * bpp
                        if memcmp(source + src, address + dst, rowBytes) == 0 { continue }
                        (address + dst).copyMemory(from: source + src, byteCount: rowBytes)
                        changed = true
                    }
                    return changed
                }
                if changed { dirty = dirty.union(overlap) }
            }
        }
        return dirty
    }

    private nonisolated static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Parameters {
        float2 origin;
        float2 parallel;
        int2 region;
        uint width, height, style, flags, lutCount;
        float opacity;
    };

    constant ushort bayer[] = { \(GradientPaint.bayer.map(String.init).joined(separator: ", ")) };

    // Retain the existing gradient noise for half-float output.
    float gradientNoise(uint2 point) {
        uint hash = (point.x * 0x9E3779B9u) ^ (point.y * 0x85EBCA6Bu);
        hash = (hash ^ (hash >> 16)) * 0x7FEB352Du;
        hash = (hash ^ (hash >> 15)) * 0x846CA68Bu;
        return float((hash ^ (hash >> 16)) & 0x00FFFFFFu) / 16777216.0f;
    }

    // Each stop occupies two vectors: (location, midpoint, 0, 0), then straight RGBA.
    float4 gradientStops(device const float4 *stops, uint count, float t) {
        if (count == 0) return float4(0.0f);
        if (t <= stops[0].x) return stops[1];
        for (uint i = 2; i < 2 * count; i += 2) {
            if (t <= stops[i].x) {
                float u = (t - stops[i - 2].x) / max(stops[i].x - stops[i - 2].x, 1e-6f);
                float m = clamp(stops[i - 2].y, 0.01f, 0.99f);
                u = u < m ? 0.5f * u / m : 0.5f + 0.5f * (u - m) / (1.0f - m);
                return mix(stops[i - 1], stops[i + 1], u);
            }
        }
        return stops[2 * count - 1];
    }

    kernel void paintGradient(device const uchar *base [[buffer(0)]],
                              device const uchar *selection [[buffer(1)]],
                              device const float4 *lut [[buffer(2)]],
                              device uchar *output [[buffer(3)]],
                              constant Parameters &p [[buffer(4)]],
                              uint2 local [[thread_position_in_grid]]) {
        if (local.x >= p.width || local.y >= p.height) return;
        uint i = local.y * p.width + local.x;
        int2 point = int2(local) + p.region;
        float2 position = float2(point) + 0.5f - p.origin;
        float u = dot(position, p.parallel);
        float v = dot(position, float2(-p.parallel.y, p.parallel.x));
        float t = u;
        switch (p.style) {
            case 1: t = length(float2(u, v)); break;
            case 2:
                t = (u == 0 && v == 0) ? 0.0f : atan2(v, u) / 6.28318530718f;
                if (t < 0) t += 1.0f;
                break;
            case 3: t = abs(u); break;
            case 4: t = abs(u) + abs(v); break;
        }
        t = clamp(t, 0.0f, 1.0f);
        float location = (p.flags & 1u) ? 1.0f - t : t;
        bool exactStops = (p.flags & 64u) != 0;
        float4 color;
        if (exactStops) {
            color = gradientStops(lut, p.lutCount, location);
        } else {
            float f = location * float(p.lutCount - 1u);
            uint n = uint(f);
            color = mix(lut[n], lut[min(n + 1u, p.lutCount - 1u)], f - float(n));
        }
        bool byteOutput = (p.flags & 16u) != 0;
        bool dither = (p.flags & 2u) && t > 0 && t < 1;
        if (!byteOutput && dither) {
            float3 dithered = clamp(color.rgb + (gradientNoise(uint2(point)) - 0.5f) / 255.0f, 0.0f, 1.0f);
            color.rgb = exactStops ? select(color.rgb, dithered, (color.rgb >= 0.0f) & (color.rgb <= 1.0f)) : dithered;
        }
        bool floatOutput = (p.flags & 32u) != 0;
        float4 dst = floatOutput ? ((device const float4 *)base)[i] : float4(((device const half4 *)base)[i]);
        float a = color.a * p.opacity * ((p.flags & 4u) ? float(selection[i]) / 255.0f : 1.0f);
        float4 result;
        if (p.flags & 8u) {
            result = float4(color.rgb * a * dst.a + dst.rgb * (1.0f - a), dst.a);
        } else {
            result = float4(color.rgb * a, a) + dst * (1.0f - a);
        }
        if (byteOutput) {
            float alpha = clamp(result.a, 0.0f, 1.0f);
            uchar4 encoded = uchar4(0);
            if (alpha >= 0.5f / 255.0f) {
                float noise = 0;
                if (dither && any(result != dst)) {
                    uint phase = (uint(point.y) & 3u) * 4u + (uint(point.x) & 3u);
                    noise = (float(bayer[phase]) + 0.5f) / 16.0f - 0.5f;
                }
                encoded = uchar4(clamp(float4(result.rgb * (255.0f / result.a) + noise, alpha * 255.0f),
                                        0.0f, 255.0f) + 0.5f);
            }
            ((device uchar4 *)output)[i] = encoded;
        } else if (floatOutput) {
            ((device float4 *)output)[i] = result;
        } else {
            ((device half4 *)output)[i] = half4(result);
        }
    }
    """
}
