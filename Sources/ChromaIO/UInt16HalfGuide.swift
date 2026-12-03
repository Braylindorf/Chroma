import ChromaCore
import Compression
import Foundation
import simd

/// An associated half-float guide recovers the quantization structure of formerly half-float
/// samples, especially when unassociation amplified the rounding in translucent paint.
/// Every word also has a wrapping residual, including alpha and color below zero coverage.
enum UInt16HalfGuide {
    private static let area = Tile.size * Tile.size
    private static let tileBytes = area * 8
    static let headerSize = MemoryLayout<UInt32>.size

    /// Probe real covered samples before committing to a second compression stream.
    static func matches(_ pixels: UnsafeBufferPointer<SIMD4<UInt16>>) -> Bool {
        var covered = 0
        var exact = 0
        for y in stride(from: 14, to: Tile.size, by: 32) {
            for x in stride(from: 17, to: Tile.size, by: 32) {
                let sample = pixels[y * Tile.size + x]
                guard sample.w > 0 else { continue }
                covered += 1
                if sample == estimate(guide(sample)) { exact += 1 }
            }
        }
        return covered >= 4 && exact * 5 >= covered * 4
    }

    static func encode(_ pixels: UnsafeBufferPointer<SIMD4<UInt16>>) -> Data? {
        withUnsafeTemporaryAllocation(of: SIMD4<Float16>.self, capacity: area) { half in
            var residual = Data(count: tileBytes)
            residual.withUnsafeMutableBytes { raw in
                let correction = raw.bindMemory(to: SIMD4<UInt16>.self)
                for i in 0..<area {
                    let value = guide(pixels[i])
                    half.initializeElement(at: i, to: value)
                    correction[i] = pixels[i] &- estimate(value)
                }
            }
            guard let difference = FileIO.compress(residual, algorithm: COMPRESSION_LZ4, capacity: tileBytes / 8) else { return nil }
            let predicted = HalfTilePredictor.predict(UnsafeRawBufferPointer(half))
            let limit = tileBytes - headerSize - difference.count - 1
            guard let guide = FileIO.compress(predicted, algorithm: COMPRESSION_LZFSE, capacity: limit) else { return nil }
            var payload = Data(capacity: headerSize + guide.count + difference.count)
            payload.appendBE(UInt32(guide.count))
            payload.append(guide)
            payload.append(difference)
            return payload
        }
    }

    static func decode(_ payload: Data) throws -> Tile {
        var input = ByteReader(payload)
        let length = try input.u32()
        guard length > 0, length < input.remaining else { throw IOError.corrupt("invalid Chroma UInt16 guide length") }
        let guide = try FileIO.inflate(input.bytes(length), length: tileBytes + HalfTilePredictor.headerSize, algorithm: COMPRESSION_LZFSE)
        return try withUnsafeTemporaryAllocation(of: SIMD4<UInt16>.self, capacity: area) { half in
            try HalfTilePredictor.decode(guide, into: half)
            var residual = try FileIO.inflate(input.bytes(input.remaining), length: tileBytes, algorithm: COMPRESSION_LZ4)
            return try residual.withUnsafeMutableBytes { raw in
                let words = raw.bindMemory(to: SIMD4<UInt16>.self)
                for i in 0..<area {
                    let sample = unsafeBitCast(half[i], to: SIMD4<Float16>.self)
                    guard sample.w.isFinite, sample.x.isFinite, sample.y.isFinite, sample.z.isFinite else {
                        throw IOError.corrupt("non-finite Chroma UInt16 guide pixel")
                    }
                    words[i] = words[i] &+ estimate(sample)
                }
                return Tile(format: .rgba16u, bytes: UnsafeRawBufferPointer(raw))
            }
        }
    }

    @inline(__always)
    private static func guide(_ words: SIMD4<UInt16>) -> SIMD4<Float16> {
        let straight = simd_float(words) * (1 / 65535)
        return simd_half(straight * SIMD4(straight.w, straight.w, straight.w, 1))
    }

    @inline(__always)
    private static func estimate(_ half: SIMD4<Float16>) -> SIMD4<UInt16> {
        // This quantizer is part of the codec. Keep its rounding independent of later edit policy.
        let color = simd_float(half)
        guard color.w >= 0.5 / 65535 else { return .zero }
        let scale = color.w == 1 ? 65535 : 65535 / color.w
        return simd_ushort_sat(color * SIMD4(scale, scale, scale, 65535) + 0.5)
    }
}
