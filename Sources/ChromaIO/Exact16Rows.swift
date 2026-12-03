import ChromaCore
import Foundation

/// Straight, interleaved device rows shared by the flat codecs. Decode scratch is one tile band,
/// even when the file uses a single contiguous strip or compressed stream.
enum Exact16Rows {
    static func document(size: IntSize, gray: Bool, alpha: Bool, profile: Data?, resolution: Double = 72,
                         littleEndian: Bool, row: (Int) throws -> Data) throws -> Document {
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: 8)
        let working: WorkingColorProfile = try gray ? .fileGray(profile, depth: .sixteen) : .fileRGB(profile, depth: .sixteen)
        let channels = (gray ? 1 : 3) + (alpha ? 1 : 0)
        let side = Tile.size
        let columns = (size.width + side - 1) / side
        let tileArea = side * side
        var surface = TiledSurface(format: .rgba16u)
        var band = [SIMD4<UInt16>](repeating: .zero, count: columns * tileArea)
        for y0 in stride(from: 0, to: size.height, by: side) {
            for y in y0..<min(y0 + side, size.height) {
                try Task.checkCancellation()
                let data = try row(y)
                guard data.count == size.width * channels * 2 else { throw IOError.corrupt("invalid exact 16-bit row size") }
                let rowOffset = (y - y0) * side
                data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    band.withUnsafeMutableBufferPointer { output in
                        var wordOffset = 0
                        for column in 0..<columns {
                            var index = column * tileArea + rowOffset
                            for _ in 0..<min(side, size.width - column * side) {
                                @inline(__always) func read(_ word: Int) -> UInt16 {
                                    let value = bytes.loadUnaligned(fromByteOffset: wordOffset + word * 2, as: UInt16.self)
                                    return littleEndian ? UInt16(littleEndian: value) : UInt16(bigEndian: value)
                                }
                                let r = read(0)
                                output[index] = SIMD4(r, gray ? r : read(1), gray ? r : read(2), alpha ? read(channels - 1) : .max)
                                index += 1
                                wordOffset += channels * 2
                            }
                        }
                    }
                }
            }
            // On the final band, bytes below the last row must be zero even when scratch was reused.
            let rows = min(side, size.height - y0)
            band.withUnsafeMutableBufferPointer { pixels in
                for x in 0..<columns {
                    guard let base = pixels.baseAddress?.advanced(by: x * tileArea) else { continue }
                    base.advanced(by: rows * side).update(repeating: .zero, count: (side - rows) * side)
                    let tile = Tile(format: .rgba16u, bytes: UnsafeRawBufferPointer(start: base, count: tileArea * 8))
                    if tile.uniformPixelBits != 0 { surface.setTile(tile, at: TileCoord(x: x, y: y0 / side)) }
                }
            }
        }
        var layer = Layer(name: "Background", content: .pixels(.init(surface: surface, declaredExtent: IntRect(size: size))))
        layer.locks = [.position]
        var result = Document(size: size, resolution: resolution, workingProfile: working, pixelFormat: .rgba16u, layers: [layer])
        result.colorMode = gray ? .grayscale : .rgb
        return result
    }

    /// Scans the existing tiles and treats missing pixels as transparent.
    static func isOpaque(_ raster: RasterContent, size: IntSize) throws -> Bool {
        let bounds = IntRect(x: -raster.offset.x, y: -raster.offset.y, width: size.width, height: size.height)
        for coord in TiledSurface.tileCoords(covering: bounds) {
            try Task.checkCancellation()
            guard let tile = raster.surface.tiles[coord] else { return false }
            if let uniform = tile.uniformPixelBits {
                if uniform >> 48 != UInt64(UInt16.max) { return false }
                continue
            }
            let rect = TiledSurface.tileRect(coord)
            let overlap = rect.intersection(bounds)
            let opaque = tile.withUnsafeBytes { raw in
                let words = raw.bindMemory(to: SIMD4<UInt16>.self)
                for y in (overlap.minY - rect.minY)..<(overlap.maxY - rect.minY) {
                    for x in (overlap.minX - rect.minX)..<(overlap.maxX - rect.minX)
                        where words[y * Tile.size + x].w != UInt16.max { return false }
                }
                return true
            }
            if !opaque { return false }
        }
        return true
    }

    /// Supplies one row at a time. Includes straight alpha when requested.
    static func encode(_ raster: RasterContent, size: IntSize, gray: Bool, littleEndian: Bool,
                       alpha: Bool = true, leadingBytes: Int = 0, rows: Range<Int>? = nil, consume: (Data) throws -> Void) throws {
        let stride = ((gray ? 1 : 3) + (alpha ? 1 : 0)) * 2
        var row = Data(count: size.width * stride + leadingBytes)
        for y in rows ?? 0..<size.height {
            try Task.checkCancellation()
            let localY = y - raster.offset.y
            let ty = floorDiv(localY, Tile.size)
            let iy = localY - ty * Tile.size
            try row.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                var x = 0
                while x < size.width {
                    let localX = x - raster.offset.x
                    let tx = floorDiv(localX, Tile.size)
                    let ix = localX - tx * Tile.size
                    let count = min(size.width - x, Tile.size - ix)
                    let start = x * stride + leadingBytes
                    if let tile = raster.surface.tiles[TileCoord(x: tx, y: ty)] {
                        try tile.withUnsafeBytes { raw in
                            let words = raw.bindMemory(to: SIMD4<UInt16>.self)
                            for i in 0..<count {
                                let pixel = words[iy * Tile.size + ix + i]
                                let target = start + i * stride
                                @inline(__always) func store(_ word: UInt16, at offset: Int) {
                                    let word = littleEndian ? word.littleEndian : word.bigEndian
                                    // PNG's filter byte leaves the 16-bit samples unaligned.
                                    output[offset] = UInt8(truncatingIfNeeded: word)
                                    output[offset + 1] = UInt8(word >> 8)
                                }
                                store(pixel.x, at: target)
                                if gray {
                                    guard pixel.x == pixel.y, pixel.y == pixel.z else {
                                        throw IOError.writeFailed("the Grayscale raster contains unequal device codes")
                                    }
                                } else {
                                    store(pixel.y, at: target + 2)
                                    store(pixel.z, at: target + 4)
                                }
                                if alpha { store(pixel.w, at: target + stride - 2) }
                            }
                        }
                    } else {
                        output.baseAddress?.advanced(by: start).initializeMemory(as: UInt8.self, repeating: 0, count: count * stride)
                    }
                    x += count
                }
            }
            try consume(row)
        }
    }
}
