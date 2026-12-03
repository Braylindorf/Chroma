import ChromaCore
import Foundation

extension FilterEngine {
    /// Shares the native write-intent policy with the banded filters. Tile-sized output units
    /// keep destination writes independent even when their source taps span the entire canvas.
    func applyExact16TileFilter(
        to raster: inout RasterContent, domain: IntRect, affected: IntRect, selection: Selection?, gray: Bool,
        render: @Sendable (inout Exact16FilterSource, IntPoint, SIMD4<Float>) -> SIMD4<Float>
    ) throws {
        guard !affected.isEmpty else { throw FilterError.notEditable("The selection misses the layer.") }
        let baseline = raster
        var edited = raster
        let offset = raster.offset
        let local = affected.offset(by: .zero - offset)
        let coords = TiledSurface.tileCoords(covering: local)
        let mask = selection?.mask
        // Limit both concurrent source gathers and the number of output jobs built at once.
        for start in stride(from: 0, to: coords.count, by: 16) {
            try Task.checkCancellation()
            let batch = Array(coords[start..<min(start + 16, coords.count)])
            _ = edited.surface.editIndependentTiles(at: batch, lanes: min(batch.count, 8)) { coord, address in
                var source = Exact16FilterSource(raster: baseline, domain: domain)
                let tile = TiledSurface.tileRect(coord)
                let hit = tile.intersection(local)
                let output = address.assumingMemoryBound(to: SIMD4<UInt16>.self)
                var changed = false
                for y in hit.minY..<hit.maxY {
                    let row = (y - tile.y) * Tile.size - tile.x
                    for x in hit.minX..<hit.maxX {
                        let p = IntPoint(x: x + offset.x, y: y + offset.y)
                        let coverage = mask?[p.x, p.y] ?? 255
                        guard coverage != 0 else { continue }
                        let i = row + x
                        let words = output[i]
                        let candidate = Self.exactTileResult(words, p: p, coverage: coverage, gray: gray,
                                                             source: &source, render: render)
                        if candidate != words {
                            output[i] = candidate
                            changed = true
                        }
                    }
                }
                return changed
            }
        }
        try Task.checkCancellation()
        raster = edited
    }

    @inline(__always)
    static func exactTileResult(_ words: SIMD4<UInt16>, p: IntPoint, coverage: UInt8, gray: Bool,
                                source: inout Exact16FilterSource,
                                render: (inout Exact16FilterSource, IntPoint, SIMD4<Float>) -> SIMD4<Float>) -> SIMD4<UInt16> {
        let original = PixelConversion.unpackRGBA16(words)
        var filtered = render(&source, p, original)
        guard filtered != original else { return words }
        if gray, filtered.x != filtered.y || filtered.x != filtered.z {
            let luma = filtered.x * 0.299 + filtered.y * 0.587 + filtered.z * 0.114
            filtered = SIMD4(luma, luma, luma, filtered.w)
        }
        let mix = coverage == 255 ? filtered : original + (filtered - original) * (Float(coverage) / 255)
        return Exact16.encodeEdit(mix, over: words)
    }
}
