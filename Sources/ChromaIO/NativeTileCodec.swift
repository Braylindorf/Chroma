import Accelerate
import ChromaCore
import Compression
import Foundation

enum NativeTileCodec {
    enum Codec: UInt32, Sendable {
        case raw = 0
        case lzfse = 1
        case uniform = 2
        case predictedLZ4 = 3
        case predictedLZFSE = 4
        case lz4 = 5
        /// Chroma 1.7: straight UInt16, decorrelated and left-predicted, with byte planes.
        case uint16LZFSE = 6
        /// Chroma 1.7: LZFSE half guide followed by LZ4 wrapping residuals.
        case uint16HalfGuide = 7

        var algorithm: compression_algorithm? {
            switch self {
            case .lzfse, .predictedLZFSE, .uint16LZFSE: COMPRESSION_LZFSE
            case .predictedLZ4, .lz4: COMPRESSION_LZ4
            default: nil
            }
        }

        var isPredicted: Bool { self == .predictedLZ4 || self == .predictedLZFSE }

        func isValid(for format: ChromaCore.PixelFormat?, version: Int) -> Bool {
            if format == .rgba16u {
                return version >= 7 && (self == .raw || self == .uniform || self == .uint16LZFSE || self == .uint16HalfGuide)
            }
            if self == .uint16LZFSE || self == .uint16HalfGuide { return false }
            return !isPredicted || format == .rgba8 || format == .rgba16f
        }
    }

    static func encode(_ tile: Tile) -> (Codec, Data) {
        tile.withUnsafeBytes { bytes in
            if tile.uniformPixelBits != nil {
                return (.uniform, Data(bytes.prefix(tile.format.bytesPerPixel)))
            }
            if tile.format == .rgba16u {
                let words = bytes.bindMemory(to: SIMD4<UInt16>.self)
                if UInt16HalfGuide.matches(words), let guided = UInt16HalfGuide.encode(words) {
                    return (.uint16HalfGuide, guided)
                }
                let predicted = UInt16TilePredictor.predict(bytes)
                if let packed = FileIO.compress(predicted, algorithm: COMPRESSION_LZFSE, capacity: bytes.count - 1) {
                    return (.uint16LZFSE, packed)
                }
                return (.raw, Data(bytes))
            }
            if tile.format == .rgba32f {
                if let packed = FileIO.compress(Data(bytes), algorithm: COMPRESSION_LZ4, capacity: bytes.count - 1) {
                    return (.lz4, packed)
                }
                return (.raw, Data(bytes))
            }
            let predicted = predict(bytes, format: tile.format)
            // On the release photo/paint fixtures LZ4 was substantially faster than LZFSE
            // on sparse tiles. A quarter-tile cap sends denser tiles to LZFSE for a better ratio.
            if tile.format == .rgba8, let packed = FileIO.compress(predicted, algorithm: COMPRESSION_LZ4, capacity: bytes.count / 4) {
                return (.predictedLZ4, packed)
            }
            if let packed = FileIO.compress(predicted, algorithm: COMPRESSION_LZFSE, capacity: bytes.count - 1) {
                return (.predictedLZFSE, packed)
            }
            return (.raw, Data(bytes))
        }
    }

    /// Groups the bytes for each channel into planes. An 8-bit tile first decorrelates red
    /// and blue from green, then subtracts the pixel above, wrapping modulo 256.
    /// Half floats use the separate premultiplied predictor.
    static func predict(_ source: UnsafeRawBufferPointer, format: ChromaCore.PixelFormat) -> Data {
        if format == .rgba16f { return HalfTilePredictor.predict(source) }
        let side = Tile.size
        let area = side * side
        var result = Data(count: source.count)
        result.withUnsafeMutableBytes { dest in
            let src = source.bindMemory(to: UInt8.self).baseAddress!
            let dst = dest.bindMemory(to: UInt8.self).baseAddress!
            let stride = format.bytesPerPixel
            // Accelerate provides the interleaved-to-planar transpose.
            var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: UInt(side),
                                      width: UInt(side), rowBytes: side * stride)
            var r = vImage_Buffer(data: dst, height: UInt(side), width: UInt(side), rowBytes: side)
            var g = vImage_Buffer(data: dst + area, height: UInt(side), width: UInt(side), rowBytes: side)
            var b = vImage_Buffer(data: dst + 2 * area, height: UInt(side), width: UInt(side), rowBytes: side)
            var a = vImage_Buffer(data: dst + 3 * area, height: UInt(side), width: UInt(side), rowBytes: side)
            vImageConvert_ARGB8888toPlanar8(&input, &r, &g, &b, &a, vImage_Flags(kvImageDoNotTile))
            for i in 0..<area {
                let green = dst[area + i]
                dst[i] &-= green
                dst[2 * area + i] &-= green
            }
            for byte in 0..<stride {
                let plane = dst + byte * area
                // Work backwards so each reference row is still unmodified.
                for y in Swift.stride(from: side - 1, through: 1, by: -1) {
                    let row = plane + y * side
                    for x in 0..<side { row[x] &-= (row - side)[x] }
                }
            }
        }
        return result
    }

    static func restore(_ predicted: inout Data, format: ChromaCore.PixelFormat) throws -> Tile {
        if format == .rgba16f { return try HalfTilePredictor.restore(predicted) }
        let side = Tile.size
        let area = side * side
        let stride = format.bytesPerPixel
        return predicted.withUnsafeMutableBytes { raw in
            let src = raw.bindMemory(to: UInt8.self).baseAddress!
            for byte in 0..<stride {
                let plane = src + byte * area
                for y in 1..<side {
                    let row = plane + y * side
                    for x in 0..<side { row[x] &+= (row - side)[x] }
                }
            }
            return withUnsafeTemporaryAllocation(byteCount: raw.count, alignment: 16) { dest in
                let dst = dest.bindMemory(to: UInt8.self).baseAddress!
                let green = src + area
                let blue = src + 2 * area
                for i in 0..<area {
                    src[i] &+= green[i]
                    blue[i] &+= green[i]
                }
                var r = vImage_Buffer(data: src, height: UInt(side), width: UInt(side), rowBytes: side)
                var g = vImage_Buffer(data: green, height: UInt(side), width: UInt(side), rowBytes: side)
                var b = vImage_Buffer(data: blue, height: UInt(side), width: UInt(side), rowBytes: side)
                var a = vImage_Buffer(data: src + 3 * area, height: UInt(side), width: UInt(side), rowBytes: side)
                var output = vImage_Buffer(data: dst, height: UInt(side), width: UInt(side), rowBytes: side * stride)
                vImageConvert_Planar8toARGB8888(&r, &g, &b, &a, &output, vImage_Flags(kvImageDoNotTile))
                return Tile(format: format, bytes: UnsafeRawBufferPointer(dest))
            }
        }
    }
}
