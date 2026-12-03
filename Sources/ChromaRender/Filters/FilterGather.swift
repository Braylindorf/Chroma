import ChromaCore
import Foundation
import simd

/// Source taps are gathered on demand. The distance between the output and a tap
/// does not affect scratch allocation, even when a tap crosses a canvas edge.
struct FilterGather: Sendable {
    private enum Operation: Sendable {
        case sample(GatheredFilter)
        case offset(shift: IntPoint, wrap: Bool)
    }

    private let operation: Operation
    private let canvas: IntRect
    private let domain: IntRect

    init?(_ filter: Filter, canvas: IntSize, domain: IntRect) {
        let bounds = IntRect(size: canvas)
        if case .offset(let dx, let dy, let wrap) = filter {
            operation = .offset(shift: FilterEngine.filterOffset(dx: dx, dy: dy, wrap: wrap, canvas: bounds), wrap: wrap)
        } else if let effect = GatheredFilter(filter, canvas: canvas) {
            operation = .sample(effect)
        } else {
            return nil
        }
        self.canvas = bounds
        self.domain = domain
    }

    func floatPixels<Source: FilterGatherSource>(in output: IntRect, source: Source) throws -> [SIMD4<Float>] {
        try pixels(in: output, source: source) { $0 }
    }

    func halfPixels<Source: FilterGatherSource>(in output: IntRect, source: Source) throws -> PixelBuffer {
        let packed = try pixels(in: output, source: source, convert: simd_half)
        let result = packed.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
        return PixelBuffer(width: output.width, height: output.height, data: result)
    }

    private func pixels<Source: FilterGatherSource, Sample>(
        in output: IntRect, source: Source, convert: @Sendable (SIMD4<Float>) -> Sample
    ) throws -> [Sample] {
        try Task.checkCancellation()
        let result = [Sample](unsafeUninitializedCapacity: output.area) { buffer, initialized in
            nonisolated(unsafe) let address = buffer.baseAddress!
            forFilterRows(in: output, minimumPixelsPerLane: 4096) { rows in
                var source = source
                for y in rows {
                    let row = (y - output.y) * output.width - output.x
                    for x in output.minX..<output.maxX {
                        let pixel = pixel(IntPoint(x: x, y: y), source: &source)
                        (address + row + x).initialize(to: convert(pixel))
                    }
                }
            }
            initialized = output.area
        }
        try Task.checkCancellation()
        return result
    }

    @inline(__always)
    private func pixel<Source: FilterGatherSource>(_ p: IntPoint, source: inout Source) -> SIMD4<Float> {
        switch operation {
        case .offset(let shift, let wrap):
            let from = p - shift
            if wrap {
                guard canvas.contains(p) else { return source.read(p.x, p.y) }
                let x = from.x < 0 ? from.x + canvas.width : from.x
                let y = from.y < 0 ? from.y + canvas.height : from.y
                return source.read(x, y)
            }
            return domain.contains(from) ? source.read(from.x, from.y) : .zero
        case .sample(let gather):
            return gather.pixel(SIMD2(Double(p.x) + 0.5, Double(p.y) + 0.5), source.read(p.x, p.y)) {
                bilinear($0, source: &source)
            }
        }
    }

    @inline(__always)
    private func bilinear<Source: FilterGatherSource>(_ p: SIMD2<Double>, source: inout Source) -> SIMD4<Float> {
        let x = clamp(p.x - 0.5, Double(domain.minX), Double(domain.maxX - 1))
        let y = clamp(p.y - 0.5, Double(domain.minY), Double(domain.maxY - 1))
        let i = Int(x.rounded(.down)), j = Int(y.rounded(.down))
        let fx = x - Double(i), fy = y - Double(j)
        let nextX = min(i + 1, domain.maxX - 1), nextY = min(j + 1, domain.maxY - 1)
        let a = SIMD4<Double>(source.read(i, j))
        let b = SIMD4<Double>(source.read(nextX, j))
        let c = SIMD4<Double>(source.read(i, nextY))
        let d = SIMD4<Double>(source.read(nextX, nextY))
        let top = a + (b - a) * fx
        let bottom = c + (d - c) * fx
        return SIMD4<Float>(top + (bottom - top) * fy)
    }
}

protocol FilterGatherSource: Sendable {
    mutating func read(_ x: Int, _ y: Int) -> SIMD4<Float>
}

struct RasterGatherSource: FilterGatherSource {
    private var tiles: FilterRasterTiles
    private let format: PixelFormat
    private let extended: Bool

    init(_ raster: RasterContent, extended: Bool = false) {
        tiles = FilterRasterTiles(raster)
        format = raster.surface.format
        self.extended = extended
    }

    @inline(__always)
    mutating func read(_ x: Int, _ y: Int) -> SIMD4<Float> {
        let sample = tiles.pixel(x, y, format: format)
        switch format {
        case .rgba32f: return extended ? finiteFilterPixel(sample) : sample
        case .rgba16f: return sample
        default: return simd_float(simd_half(sample))
        }
    }
}

extension PixelBuffer: FilterGatherSource {
    func read(_ x: Int, _ y: Int) -> SIMD4<Float> { pixel(x, y) }
}

struct ByteMaskGatherSource: FilterGatherSource {
    private let coverage: GrayBuffer
    private let bounds: IntRect
    private let outside: UInt8

    init(_ mask: LayerMask) {
        coverage = mask.buffer
        bounds = mask.bounds.offset(by: mask.origin)
        outside = mask.defaultValue
    }

    func read(_ x: Int, _ y: Int) -> SIMD4<Float> {
        let point = IntPoint(x: x, y: y)
        let code = bounds.contains(point) ? coverage[x - bounds.x, y - bounds.y] : outside
        let gray = Float(Float16(Float(code) / 255))
        return SIMD4(gray, gray, gray, 1)
    }
}
