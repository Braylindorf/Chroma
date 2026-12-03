import ChromaCore
import Foundation

/// Mirrors the correlation in premultiplied half-float pixels: estimate one straight
/// RGB color per tile, predict RGB from the pixel's alpha, then difference the residuals
/// against the previous row. Byte planes keep the small signed deltas together.
enum HalfTilePredictor {
    static let headerSize = MemoryLayout<SIMD4<UInt16>>.size
    private static let side = Tile.size
    private static let area = side * side

    static func predict(_ source: UnsafeRawBufferPointer) -> Data {
        let pixels = source.bindMemory(to: SIMD4<UInt16>.self)
        let scale = estimate(pixels)
        var result = Data(count: headerSize + source.count)
        result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            output.storeBytes(of: unsafeBitCast(scale, to: SIMD4<UInt16>.self), as: SIMD4<UInt16>.self)
            let bytes = output.bindMemory(to: UInt8.self).baseAddress! + headerSize
            withUnsafeTemporaryAllocation(of: SIMD4<UInt16>.self, capacity: side) { previous in
                previous.initialize(repeating: .zero)
                for y in 0..<side {
                    for x in 0..<side {
                        let i = y * side + x
                        let pixel = pixels[i]
                        let residual = pixel &- prediction(pixel.w, scale: scale)
                        let delta = residual &- previous[x]
                        previous[x] = residual
                        for c in 0..<4 {
                            let word = delta[c]
                            let zigzag = (word << 1) ^ (0 &- (word >> 15))
                            bytes[(2 * c) * area + i] = UInt8(truncatingIfNeeded: zigzag)
                            bytes[(2 * c + 1) * area + i] = UInt8(zigzag >> 8)
                        }
                    }
                }
            }
        }
        return result
    }

    static func restore(_ input: Data) throws -> Tile {
        try withUnsafeTemporaryAllocation(of: SIMD4<UInt16>.self, capacity: area) { pixels in
            try decode(input, into: pixels)
            return Tile(format: .rgba16f, bytes: UnsafeRawBufferPointer(pixels))
        }
    }

    /// Restores the half-float bit patterns into caller-owned tile scratch.
    static func decode(_ input: Data, into pixels: UnsafeMutableBufferPointer<SIMD4<UInt16>>) throws {
        try input.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            let bits = source.loadUnaligned(as: SIMD4<UInt16>.self)
            let scale = unsafeBitCast(bits, to: SIMD4<Float16>.self)
            guard scale.x.isFinite, scale.y.isFinite, scale.z.isFinite, bits.w == 0 else {
                throw IOError.corrupt("invalid Chroma half-float predictor")
            }
            let src = source.bindMemory(to: UInt8.self).baseAddress! + headerSize
            withUnsafeTemporaryAllocation(of: SIMD4<UInt16>.self, capacity: side) { previous in
                previous.initialize(repeating: .zero)
                for y in 0..<side {
                    for x in 0..<side {
                        let i = y * side + x
                        var delta = SIMD4<UInt16>.zero
                        for c in 0..<4 {
                            let zigzag = UInt16(src[(2 * c) * area + i]) | UInt16(src[(2 * c + 1) * area + i]) << 8
                            delta[c] = (zigzag >> 1) ^ (0 &- (zigzag & 1))
                        }
                        let residual = delta &+ previous[x]
                        previous[x] = residual
                        pixels.initializeElement(at: i, to: residual &+ prediction(residual.w, scale: scale))
                    }
                }
            }
        }
    }

    /// Probe the tile on a small grid. An opaque or nearly opaque sample gives the
    /// most accurate estimate of the original straight color in a painted tile.
    private static func estimate(_ pixels: UnsafeBufferPointer<SIMD4<UInt16>>) -> SIMD4<Float16> {
        var best: Float16 = 0
        var sample = SIMD4<Float16>.zero
        for y in stride(from: side / 16, to: side, by: side / 8) {
            for x in stride(from: side / 16, to: side, by: side / 8) {
                let pixel = unsafeBitCast(pixels[y * side + x], to: SIMD4<Float16>.self)
                if pixel.w.isFinite, pixel.w > best {
                    best = pixel.w
                    sample = pixel
                }
            }
        }
        if best == 0 { return .zero }
        return SIMD4(estimate(sample.x, alpha: best), estimate(sample.y, alpha: best),
                     estimate(sample.z, alpha: best), 0)
    }

    private static func estimate(_ color: Float16, alpha: Float16) -> Float16 {
        let ratio = color / alpha
        return ratio.isFinite ? ratio : 0
    }

    @inline(__always) private static func prediction(_ bits: UInt16, scale: SIMD4<Float16>) -> SIMD4<UInt16> {
        let alpha = Float16(bitPattern: bits)
        guard alpha.isFinite else { return .zero }
        var prediction = unsafeBitCast(scale * SIMD4<Float16>(repeating: alpha), to: SIMD4<UInt16>.self)
        prediction.w = 0
        return prediction
    }
}
