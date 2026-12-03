import ChromaCore
import Foundation
import PrismColorApple
import PrismColorCore

/// Packed Lab file codes at the boundary of the RGB working raster.
enum LabFileSamples {
    static func surface<T: FixedWidthInteger & UnsignedInteger & SIMDScalar & Sendable>(
        size: IntSize, format: PixelFormat, samples: @escaping @Sendable (Int, Int) -> SIMD4<T>,
        convert: @escaping @Sendable ([T], [T]) throws -> [T]
    ) throws -> TiledSurface {
        _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: format.bytesPerPixel)
        let bounds = IntRect(size: size)
        let coordinates = TiledSurface.tileCoords(covering: bounds)
        let tiles = try ParallelIO.tryCollect(count: coordinates.count) { i -> Tile in
            let rect = TiledSurface.tileRect(coordinates[i]).intersection(bounds)
            return try tile(in: rect, format: format, samples: samples, convert: convert)
        }
        var output = TiledSurface(format: format)
        for (coord, tile) in zip(coordinates, tiles) where tile.uniformPixelBits != 0 {
            output.setTile(tile, at: coord)
        }
        return output
    }

    static func tile<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(
        in rect: IntRect, format: PixelFormat, samples: (Int, Int) -> SIMD4<T>,
        convert: ([T], [T]) throws -> [T]
    ) throws -> Tile {
        var packed = [T]()
        var alpha = [T]()
        packed.reserveCapacity(rect.area * 3)
        alpha.reserveCapacity(rect.area)
        for y in rect.minY..<rect.maxY {
            for x in rect.minX..<rect.maxX {
                let code = samples(x, y)
                packed.append(code.x)
                packed.append(code.y)
                packed.append(code.z)
                alpha.append(code.w)
            }
        }
        let rgb = try convert(packed, alpha)
        return withUnsafeTemporaryAllocation(of: SIMD4<T>.self, capacity: Tile.size * Tile.size) { output in
            output.initialize(repeating: .zero)
            for y in 0..<rect.height {
                for x in 0..<rect.width {
                    let i = y * rect.width + x, j = i * 3
                    output[y * Tile.size + x] = SIMD4(rgb[j], rgb[j + 1], rgb[j + 2], alpha[i])
                }
            }
            return Tile(format: format, bytes: UnsafeRawBufferPointer(output))
        }
    }

    /// Encodes a band of straight working samples as interleaved Lab and alpha, in big endian.
    static func encode(width: Int, rows: Range<Int>, depth: Int, encoding: LabEncoding, transform: LabConversion,
                       pixel: (Int, Int) -> RGBA) throws -> Data {
        let count = width * rows.count
        var packed = [Float]()
        var alpha = [Float]()
        packed.reserveCapacity(count * 3)
        alpha.reserveCapacity(count)
        for y in rows {
            for x in 0..<width {
                let color = pixel(x, y)
                packed.append(color.r)
                packed.append(color.g)
                packed.append(color.b)
                alpha.append(RasterIO.unit(color.a))
            }
        }
        let lab = try transform.convert(packed)
        var bytes = Data(count: count * 4 * (depth / 8))
        bytes.withUnsafeMutableBytes { raw in
            if depth == 8 {
                let dst = raw.bindMemory(to: SIMD4<UInt8>.self)
                for i in 0..<count {
                    let j = i * 3
                    let code = encoding.encode8(Lab(Double(lab[j]), Double(lab[j + 1]), Double(lab[j + 2])))
                    dst[i] = SIMD4(code, UInt8((alpha[i] * 255).rounded()))
                }
            } else {
                let dst = raw.bindMemory(to: SIMD4<UInt16>.self)
                for i in 0..<count {
                    let j = i * 3
                    let code = encoding.encode16(Lab(Double(lab[j]), Double(lab[j + 1]), Double(lab[j + 2])))
                    dst[i] = SIMD4(code.x.bigEndian, code.y.bigEndian, code.z.bigEndian, Exact16.quantize(alpha[i]).bigEndian)
                }
            }
        }
        return bytes
    }

    static func straightPixel(_ raster: RasterContent, x: Int, y: Int) -> RGBA {
        let point = IntPoint(x: x, y: y)
        if let codes = raster.exact16Pixel(at: point) { return RGBA(SIMD4<Float>(codes) / 65535) }
        if raster.surface.format == .rgba8 {
            let location = point - raster.offset
            let coord = TileCoord(x: floorDiv(location.x, Tile.size), y: floorDiv(location.y, Tile.size))
            if let tile = raster.surface.tiles[coord] {
                let rect = TiledSurface.tileRect(coord)
                return tile.withUnsafeBytes { bytes in
                    let i = (location.y - rect.y) * Tile.size + location.x - rect.x
                    return RGBA(SIMD4<Float>(bytes.bindMemory(to: SIMD4<UInt8>.self)[i]) / 255)
                }
            }
        }
        return RGBA(premultiplied: raster.pixel(atDocument: point))
    }
}
