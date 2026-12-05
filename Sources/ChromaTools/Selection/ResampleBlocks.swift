import ChromaCore
import CoreGraphics
import Dispatch
import Foundation
import simd

/// The limits bound each job independently of the extent of the layer or mask.
struct ResampleLimits {
    var tilesPerSide = 4
    var blockSide: Int { tilesPerSide * Tile.size }
    var sourcePixels = 2_097_152
    var usesMetal = true
    var compactInputPixels = 0
    var compactOutputPixels = 0

    static let standard = Self(compactInputPixels: 3_145_728, compactOutputPixels: 6_291_456)
}

struct ResampleBlocks {
    let source: IntRect
    let output: IntRect
    let mapping: ImageMapping
    let limits: ResampleLimits

    var fitsOneBlock: Bool {
        guard !source.isEmpty, !output.isEmpty,
              max(source.width, source.height, output.width, output.height) <= 4096 else { return false }
        return source.area <= limits.compactInputPixels && output.area <= limits.compactOutputPixels
    }

    var blockSide: Int { fitsOneBlock ? max(output.width, output.height) : limits.blockSide }

    func coordinate(of point: IntPoint, relativeTo origin: IntPoint) -> TileCoord {
        TileCoord(x: floorDiv(point.x - origin.x, limits.blockSide),
                  y: floorDiv(point.y - origin.y, limits.blockSide))
    }

    func block(at coord: TileCoord, relativeTo origin: IntPoint) -> IntRect {
        let side = limits.blockSide
        return IntRect(x: origin.x + coord.x * side, y: origin.y + coord.y * side,
                       width: side, height: side).intersection(output)
    }

    /// Project occupied source tiles first so empty off-canvas space doesn't need an output grid.
    func visitAffected(by raster: RasterContent, origin: IntPoint, sourcePlane: CGPath?, exact: Bool,
                       shouldContinue: () -> Bool, _ body: (IntRect) -> Bool) -> Bool {
        var spans: [IntRect] = []
        spans.reserveCapacity(raster.surface.tiles.count)
        for tile in raster.surface.tiles.keys {
            guard shouldContinue() else { return false }
            let region = TiledSurface.tileRect(tile).offset(by: raster.offset)
                .insetBy(dx: -2, dy: -2).intersection(source)
            guard !region.isEmpty else { continue }
            let mapped = sourcePlane.map { mapping.rectifiedBounds(of: region, in: $0) } ?? mapping.bounds(of: region)
            guard let mapped else {
                if exact { return false }
                continue
            }
            let hit = mapped.intersection(output)
            guard !hit.isEmpty else { continue }
            guard (exact || max(hit.width, hit.height) <= Tile.size * 4096),
                  Double(hit.width) * Double(hit.height) <= Double(Tile.size * Tile.size) * 262_144
            else { return false }
            let first = coordinate(of: hit.origin, relativeTo: origin)
            let last = coordinate(of: IntPoint(x: hit.maxX - 1, y: hit.maxY - 1), relativeTo: origin)
            spans.append(IntRect(x: first.x, y: first.y,
                                 width: last.x - first.x + 1, height: last.y - first.y + 1))
        }
        guard !spans.isEmpty else { return true }
        if fitsOneBlock { return body(output) }
        spans.sort { $0.y < $1.y }
        let first = spans[0]
        var row = first.y
        var next = 0
        var active: [IntRect] = []
        // Merge spans one occupied row at a time. Storage grows with the input tiles,
        // including when one tile maps to a very large rectangle on the destination grid.
        while next < spans.count || !active.isEmpty {
            active.removeAll { $0.maxY <= row }
            if active.isEmpty, next < spans.count { row = max(row, spans[next].minY) }
            while next < spans.count, spans[next].minY <= row {
                active.append(spans[next])
                next += 1
            }
            var end = Int.min
            for span in active.sorted(by: { $0.x < $1.x }) {
                for x in max(end, span.minX)..<max(end, span.maxX) {
                    guard body(block(at: TileCoord(x: x, y: row), relativeTo: origin)) else { return false }
                }
                end = max(end, span.maxX)
            }
            row += 1
        }
        return true
    }

    /// A projective coordinate attains its extrema at the corners of a rectangle
    /// while its denominator has constant sign. The corners also enclose every
    /// subpixel coverage probe and both endpoints of every area footprint.
    private func window(for block: IntRect) -> IntRect? {
        let corners = block.cgRect.corners.map { mapping.inverse * SIMD3(Double($0.x), Double($0.y), 1) }
        guard corners.allSatisfy({ $0.z > 0 }) || corners.allSatisfy({ $0.z < 0 }) else { return nil }
        var low = SIMD2<Double>(repeating: .infinity), high = -low
        for corner in corners {
            let point = SIMD2(corner.x, corner.y) / corner.z
            guard point.x.isFinite, point.y.isFinite else { return nil }
            low = simd_min(low, point)
            high = simd_max(high, point)
        }
        // The two-pixel cubic halo also leaves the nearest and linear taps
        // inside the window. The extra pixel keeps a rounded GPU coordinate away from a cut.
        let start = SIMD2(Double(source.minX), Double(source.minY))
        let end = SIMD2(Double(source.maxX), Double(source.maxY))
        low = simd_clamp((low - 3).rounded(.down), start, end)
        high = simd_clamp((high + 3).rounded(.up), start, end)
        return IntRect(x: Int(low.x), y: Int(low.y), width: Int(high.x - low.x), height: Int(high.y - low.y))
    }

    /// An unsplittable footprint that exceeds the staging limit is sampled in place on the CPU.
    func visit(_ block: IntRect, shouldContinue: () -> Bool = { true },
               _ body: (IntRect, IntRect?) -> Void) -> Bool {
        guard shouldContinue() else { return false }
        let sourceLimit = fitsOneBlock ? limits.compactInputPixels : limits.sourcePixels
        if let input = window(for: block), input.isEmpty ||
            (max(input.width, input.height) <= 16_384 && input.width <= sourceLimit / input.height) {
            autoreleasepool { body(block, input) }
            return true
        }
        guard block.width > 1 || block.height > 1 else {
            autoreleasepool { body(block, nil) }
            return true
        }
        // Keep splits on tile boundaries when the footprint fits at that granularity.
        let horizontal = block.width >= block.height
        let extent = horizontal ? block.width : block.height
        let midpoint = extent > 2 * Tile.size ? extent / 2 / Tile.size * Tile.size : extent / 2
        let first = IntRect(origin: block.origin,
                            size: IntSize(width: horizontal ? midpoint : block.width,
                                          height: horizontal ? block.height : midpoint))
        let second = IntRect(x: horizontal ? first.maxX : block.x, y: horizontal ? block.y : first.maxY,
                             width: horizontal ? block.width - midpoint : block.width,
                             height: horizontal ? block.height : block.height - midpoint)
        return visit(first, shouldContinue: shouldContinue, body) && visit(second, shouldContinue: shouldContinue, body)
    }

    func hasTiles(in window: IntRect, raster: RasterContent) -> Bool {
        TiledSurface.tileCoords(covering: window.offset(by: .zero - raster.offset)).contains {
            raster.surface.tiles[$0] != nil
        }
    }

    /// At large absolute coordinates use the reference sampler's Double arithmetic
    /// for coverage and subpixel weights, including points on rounding boundaries.
    var usesMetal: Bool {
        limits.usesMetal && max(abs(source.minX), abs(source.minY), abs(source.maxX), abs(source.maxY),
                                abs(output.minX), abs(output.minY), abs(output.maxX), abs(output.maxY)) < 1 << 24
    }

    static func samples<Pixel: Sendable>(in block: IntRect, _ sample: @Sendable (Int, Int) -> Pixel) -> [Pixel] {
        [Pixel](unsafeUninitializedCapacity: block.area) { buffer, count in
            // Each worker initializes a disjoint set of complete rows and joins before returning.
            nonisolated(unsafe) let destination = buffer.baseAddress!
            let lanes = min(8, max(1, block.area / 4096), block.height)
            DispatchQueue.concurrentPerform(iterations: lanes) { lane in
                for y in stride(from: lane, to: block.height, by: lanes) {
                    let row = destination + y * block.width
                    for x in 0..<block.width {
                        (row + x).initialize(to: sample(x + block.x, y + block.y))
                    }
                }
            }
            count = block.area
        }
    }
}
