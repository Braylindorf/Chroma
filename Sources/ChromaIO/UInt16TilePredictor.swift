import ChromaCore
import Foundation

/// Codec 6 in Chroma 1.7. Straight RGBA words become (R−G, G, B−G, A),
/// then each row starts with a zero predictor and codes are differenced left to right.
/// Arithmetic wraps modulo 65536. Each channel's high byte plane precedes its low byte plane.
enum UInt16TilePredictor {
    private static let area = Tile.size * Tile.size

    static func predict(_ bytes: UnsafeRawBufferPointer) -> Data {
        let pixels = bytes.bindMemory(to: SIMD4<UInt16>.self)
        var result = Data(count: bytes.count)
        result.withUnsafeMutableBytes { (planes: UnsafeMutableRawBufferPointer) in
            let out = planes.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let area = Self.area
            for row in 0..<Tile.size {
                var previous = SIMD4<UInt16>.zero
                for i in (row * Tile.size)..<((row + 1) * Tile.size) {
                    let pixel = pixels[i]
                    let current = pixel &- SIMD4(pixel.y, 0, pixel.y, 0)
                    let delta = current &- previous
                    previous = current
                    for channel in 0..<4 {
                        let offset = channel * 2 * area + i
                        out[offset] = UInt8(truncatingIfNeeded: delta[channel] >> 8)
                        out[offset + area] = UInt8(truncatingIfNeeded: delta[channel])
                    }
                }
            }
        }
        return result
    }

    static func restore(_ predicted: Data) -> Tile {
        predicted.withUnsafeBytes { (planes: UnsafeRawBufferPointer) in
            let input = planes.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let area = Self.area
            return withUnsafeTemporaryAllocation(of: SIMD4<UInt16>.self, capacity: area) { output in
                for row in 0..<Tile.size {
                    var current = SIMD4<UInt16>.zero
                    for i in (row * Tile.size)..<((row + 1) * Tile.size) {
                        var delta = SIMD4<UInt16>.zero
                        for channel in 0..<4 {
                            let offset = channel * 2 * area + i
                            delta[channel] = UInt16(input[offset]) << 8 | UInt16(input[offset + area])
                        }
                        current = current &+ delta
                        output.initializeElement(at: i, to: current &+ SIMD4(current.y, 0, current.y, 0))
                    }
                }
                return Tile(format: .rgba16u, bytes: UnsafeRawBufferPointer(output))
            }
        }
    }
}
