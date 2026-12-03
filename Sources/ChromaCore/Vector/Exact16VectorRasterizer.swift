import CoreGraphics

/// Keeps Core Graphics in associated Float32 until the band's native write.
package enum Exact16VectorRasterizer {
    static func render(in rect: IntRect, colorSpace: CGColorSpace, retaining baseline: RasterContent?,
                       _ draw: (CGContext) -> Void) -> RasterContent? {
        guard !rect.isEmpty else { return RasterContent(format: .rgba16u) }
        var raster = baseline?.clippingExact16(to: rect) ?? RasterContent(format: .rgba16u, at: rect.origin)
        let width = rect.width
        let rowsPerBand = max(1, (16 << 20) / (width * Tile.size * 16)) * Tile.size
        // Small layers fit in one draw after eliminating the intermediate word buffer.
        let singleBand = rect.area <= (24 << 20) / MemoryLayout<SIMD4<Float>>.stride
        // Keep the work bands aligned to the raster grid, including any retained tile baseline.
        var y = rect.y
        while y < rect.maxY {
            let localY = y - raster.offset.y
            let limit = raster.offset.y + (floorDiv(localY, Tile.size) * Tile.size) + rowsPerBand
            let rows = singleBand ? rect.height : min(rect.maxY, limit) - y
            let band = IntRect(x: rect.x, y: y, width: width, height: rows)
            guard let pixels = drawBand(band, colorSpace: colorSpace, draw) else { return nil }
            write(pixels, in: band, to: &raster)
            y += rows
        }
        raster.surface.prune()
        return raster
    }

    private static func write(_ pixels: [SIMD4<Float>], in band: IntRect, to raster: inout RasterContent) {
        let local = band.offset(by: .zero - raster.offset)
        let coords = TiledSurface.tileCoords(covering: local)
        let lanes = min(8, max(1, coords.count / 4))
        pixels.withUnsafeBufferPointer { buffer in
            // Workers borrow the finished Quartz pixels and own disjoint destination tiles.
            nonisolated(unsafe) let source = buffer
            _ = raster.surface.editIndependentTiles(at: coords, lanes: lanes) { coord, bytes in
                let tile = TiledSurface.tileRect(coord)
                let hit = tile.intersection(local)
                let target = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
                var changed = false
                for y in hit.minY..<hit.maxY {
                    let input = (y - local.y) * local.width - local.x
                    let output = (y - tile.y) * Tile.size - tile.x
                    for x in hit.minX..<hit.maxX {
                        let words = Exact16.encodeAssociated(source[input + x])
                        if words != target[output + x] {
                            target[output + x] = words
                            changed = true
                        }
                    }
                }
                return changed
            }
        }
    }

    package static func drawBand(_ rect: IntRect, colorSpace: CGColorSpace, _ draw: (CGContext) -> Void) -> [SIMD4<Float>]? {
        var pixels = [SIMD4<Float>](repeating: .zero, count: rect.area)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            let info = CGBitmapInfo.floatComponents.union(.byteOrder32Little)
                .union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
            guard let context = CGContext(data: bytes.baseAddress, width: rect.width, height: rect.height,
                                          bitsPerComponent: 32, bytesPerRow: rect.width * 16,
                                          space: colorSpace, bitmapInfo: info.rawValue) else { return false }
            context.translateBy(x: 0, y: Double(rect.height))
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: -Double(rect.x), y: -Double(rect.y))
            draw(context)
            return true
        }
        return drawn ? pixels : nil
    }
}
