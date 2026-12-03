import Foundation
import PrismColorCore

extension CompositeBandSource {
    /// Converts an associated Float32 composite directly into placed tiles. The input scratch is one tile row.
    package func rasterizingTransfer(from source: WorkingColorProfile, to destination: WorkingColorProfile,
                                     format: PixelFormat, settings: InkConversionSettings, selection: Selection? = nil,
                                     whiteMatte: Bool = false) throws -> RasterContent {
        var surface = TiledSurface(format: format)
        let conversion: Exact16ColorConversion? = if source.digest == destination.digest {
            nil
        } else {
            try Exact16ColorConversion.transfer(from: source, to: destination, format: format, settings: settings)
        }
        let size = self.size
        let floatStride = MemoryLayout<SIMD4<Float>>.stride
        for start in stride(from: 0, to: size.height, by: Tile.size) {
            let limit = min(start + Tile.size, size.height)
            var scratch = RasterContent(format: .rgba32f, at: IntPoint(x: 0, y: start))
            var row = start
            while row < limit {
                try Task.checkCancellation()
                try withBand(containing: row) { band in
                    guard band.format == .rgba32f, band.rows.contains(row), band.bytesPerRow.isMultiple(of: floatStride),
                          let base = band.pixels.baseAddress else {
                        throw ColorError("Layered placement requires Float32 composite rows.")
                    }
                    let end = min(limit, band.rows.upperBound)
                    let offset = (row - band.rows.lowerBound) * band.bytesPerRow
                    let stride = band.bytesPerRow / floatStride
                    let samples = UnsafeBufferPointer(start: (base + offset).assumingMemoryBound(to: SIMD4<Float>.self),
                                                      count: stride * (end - row))
                    let area = IntRect(x: 0, y: row, width: size.width, height: end - row)
                    if selection != nil || whiteMatte {
                        let resolved = [SIMD4<Float>](unsafeUninitializedCapacity: area.area) { pixels, count in
                            for y in 0..<area.height {
                                for x in 0..<area.width {
                                    var pixel = samples[y * stride + x]
                                    if let selection { pixel *= selection.coverage(x, row + y) }
                                    if whiteMatte && pixel.w != 1 {
                                        let white = 1 - pixel.w
                                        pixel += SIMD4<Float>(repeating: white)
                                    }
                                    pixels[y * area.width + x] = pixel
                                }
                            }
                            count = pixels.count
                        }
                        resolved.withUnsafeBufferPointer { scratch.writeFloatPixels($0, stride: area.width, in: area) }
                    } else {
                        scratch.writeFloatPixels(samples, stride: stride, in: area)
                    }
                    row = end
                }
            }
            for (coord, tile) in scratch.surface.tiles {
                let converted = try conversion?.convert(tile, to: format) ?? tile.converted(to: format)
                surface.setTile(converted, at: TileCoord(x: coord.x, y: start / Tile.size))
            }
        }
        surface.prune()
        let extent = format == .rgba16u ? IntRect(size: size) : nil
        return RasterContent(surface: surface, declaredExtent: extent)
    }
}
