import ChromaCore

/// Fallback for tool contexts that supply a working buffer instead of a native composite.
final class PaintBufferBands: CompositeBandSource {
    let buffer: PixelBuffer
    var size: IntSize { buffer.size }

    init(_ buffer: PixelBuffer) { self.buffer = buffer }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        try buffer.data.withUnsafeBytes {
            try consume(CompositeBand(rows: 0..<size.height, bytesPerRow: size.width * PixelBuffer.bytesPerPixel,
                                      pixels: $0))
        }
    }
}

/// A local view of the merged source at compositor precision. Used for a healing dab's donor.
struct RetouchPatch: Sendable {
    let area: IntRect
    let pixels: [SIMD4<Float>]

    init(_ area: IntRect, source: any CompositeBandSource, shouldContinue: () -> Bool) throws {
        self.area = area
        pixels = try [SIMD4<Float>](unsafeUninitializedCapacity: area.area) { pixels, count in
            try source.visitPaintBands(in: area) { band, rows in
                for y in rows {
                    guard shouldContinue() else { throw CancellationError() }
                    var index = (y - area.y) * area.width
                    for x in area.minX..<area.maxX {
                        pixels[index] = band.pixel(x: x, y: y)
                        index += 1
                        count += 1
                    }
                }
            }
        }
    }

    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        area.contains(IntPoint(x: x, y: y)) ? pixels[(y - area.y) * area.width + x - area.x] : .zero
    }
}

extension CompositeBandSource {
    func visitPaintBands(in area: IntRect, _ body: (CompositeBand, Range<Int>) throws -> Void) throws {
        var row = area.minY
        while row < area.maxY {
            try withBand(containing: row) { band in
                let end = min(area.maxY, band.rows.upperBound)
                try body(band, row..<end)
                row = end
            }
        }
    }
}
