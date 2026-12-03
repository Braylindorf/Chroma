import ChromaCore
import Compression
import Foundation
import Testing
@testable import ChromaIO

/// Compares lossless predictors on the same word arrays before whole-document timing.
@Suite(.serialized) struct Exact16CodecBenchmark {
    private static let enabled = ProcessInfo.processInfo.environment["CHROMA_BENCH_EXACT16_CODEC"] == "1"
    private enum Predictor: String, CaseIterable {
        case leftDecorrelated, aboveDecorrelated, shuffle, leftIndependent
    }

    @Test(.enabled(if: enabled))
    func sameTileCompression() throws {
        for kind in Sample.allCases {
            let words = Self.words(kind)
            let tile = words.withUnsafeBytes { Tile(format: .rgba16u, bytes: $0) }
            let original = words.withUnsafeBytes { Data($0) }
            if kind == .entropy {
                let (codec, bytes) = NativeTileCodec.encode(tile)
                #expect(codec == .raw && bytes == original)
            }
            for predictor in Predictor.allCases {
                let start = ContinuousClock.now
                let predicted = predictor == .leftDecorrelated
                    ? words.withUnsafeBytes(UInt16TilePredictor.predict)
                    : Self.prepare(words, predictor: predictor)
                let packed = FileIO.compress(predicted, algorithm: COMPRESSION_LZFSE, capacity: predicted.count - 1)
                let save = start.duration(to: .now)
                var reopen: Duration = .zero
                if let packed {
                    let reopenStart = ContinuousClock.now
                    let inflated = try FileIO.inflate(packed, length: predicted.count, algorithm: COMPRESSION_LZFSE)
                    if predictor == .leftDecorrelated {
                        let decoded = UInt16TilePredictor.restore(inflated)
                        reopen = reopenStart.duration(to: .now)
                        #expect(decoded.withUnsafeBytes { $0.elementsEqual(original) })
                    } else {
                        let decoded = Self.restore(inflated, predictor: predictor)
                        reopen = reopenStart.duration(to: .now)
                        #expect(decoded == words)
                    }
                }
                print("CODEC \(kind.rawValue) \(predictor.rawValue) \(packed?.count ?? original.count) \(save) \(reopen)")
            }
            let start = ContinuousClock.now
            let guided = words.withUnsafeBufferPointer { words in
                UInt16HalfGuide.matches(words) ? UInt16HalfGuide.encode(words) : nil
            }
            let save = start.duration(to: .now)
            if let guided {
                let reopen = ContinuousClock.now
                let decoded = try UInt16HalfGuide.decode(guided)
                let duration = reopen.duration(to: .now)
                #expect(decoded.withUnsafeBytes { $0.elementsEqual(original) })
                print("CODEC \(kind.rawValue) guided \(guided.count) \(save) \(duration)")
            } else {
                print("CODEC \(kind.rawValue) guided ineligible")
            }
            let (_, legacy) = NativeTileCodec.encode(tile.converted(to: .rgba16f))
            print("CODEC \(kind.rawValue) half \(legacy.count)")
        }
    }

    private enum Sample: String, CaseIterable {
        case photographicGradient, sparsePaint, translucentEdge, hiddenGray, halfDerivedPaint, entropy
    }

    private static func words(_ kind: Sample) -> [SIMD4<UInt16>] {
        if kind == .halfDerivedPaint { return halfDerivedWords() }
        var state: UInt64 = 1234
        func random() -> UInt16 {
            state = state &* 2_862_933_555_777_941_757 &+ 3_037_000_493
            return UInt16(truncatingIfNeeded: state >> 32)
        }
        return (0..<(Tile.size * Tile.size)).map { index in
            let x = index % Tile.size, y = index / Tile.size
            switch kind {
            case .photographicGradient:
                let fx = Double(x) / 255, fy = Double(y) / 255
                let texture = sin(fx * 62 + cos(fy * 17)) * 1200 + sin(fy * 53 + sin(fx * 19)) * 500
                let light = UInt16(17000 + 27000 * fx + 6000 * fy + texture) &+ (random() & 15)
                return SIMD4(light &+ UInt16(x * 7), light, light &+ UInt16(y * 31), .max)
            case .sparsePaint, .translucentEdge:
                let distance = abs(x - 128) + abs(y - 128)
                if kind == .sparsePaint, distance > 40 { return .zero }
                let coverage = UInt16(clamping: 65535 - distance * (kind == .sparsePaint ? 1800 : 310))
                return SIMD4(59991, 9017, 412, coverage)
            case .hiddenGray:
                let code = UInt16(index)
                return SIMD4(code, code, code, 0)
            case .halfDerivedPaint: preconditionFailure("Generated above")
            case .entropy:
                return SIMD4(random(), random(), random(), random())
            }
        }
    }

    static func halfDerivedWords() -> [SIMD4<UInt16>] {
        let half = (0..<(Tile.size * Tile.size)).map { index in
            let coverage = Float(0.1 + Double(index % 1800) / 2000)
            return SIMD4(Float16(0.9 * coverage), Float16(0.31 * coverage), Float16(0.19 * coverage), Float16(coverage))
        }
        let tile = half.withUnsafeBytes { Tile(format: .rgba16f, bytes: $0) }.converted(to: .rgba16u)
        var words = tile.withUnsafeBytes { Array($0.bindMemory(to: SIMD4<UInt16>.self)) }
        words[0] = SIMD4(63122, 3821, 133, 0)
        words[1] = SIMD4(65432, 3821, 444, 1)
        return words
    }

    private static func prepare(_ words: [SIMD4<UInt16>], predictor: Predictor) -> Data {
        let area = words.count
        var result = Data(count: area * 8)
        result.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in words.indices {
                let current = words[index]
                let delta: SIMD4<UInt16>
                switch predictor {
                case .aboveDecorrelated:
                    let above = index >= Tile.size ? words[index - Tile.size] : .zero
                    let diff = current &- above
                    delta = diff &- SIMD4(diff.y, 0, diff.y, 0)
                case .leftIndependent:
                    delta = current &- (index.isMultiple(of: Tile.size) ? .zero : words[index - 1])
                default:
                    delta = current
                }
                for channel in 0..<4 {
                    bytes[channel * 2 * area + index] = UInt8(delta[channel] >> 8)
                    bytes[(channel * 2 + 1) * area + index] = UInt8(truncatingIfNeeded: delta[channel])
                }
            }
        }
        return result
    }

    private static func restore(_ planes: Data, predictor: Predictor) -> [SIMD4<UInt16>] {
        let area = planes.count / 8
        var words = Array(repeating: SIMD4<UInt16>.zero, count: area)
        planes.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in words.indices {
                var delta = SIMD4<UInt16>.zero
                for channel in 0..<4 {
                    delta[channel] = UInt16(bytes[channel * 2 * area + index]) << 8
                        | UInt16(bytes[(channel * 2 + 1) * area + index])
                }
                switch predictor {
                case .aboveDecorrelated:
                    let above = index >= Tile.size ? words[index - Tile.size] : .zero
                    words[index] = above &+ delta &+ SIMD4(delta.y, 0, delta.y, 0)
                case .leftIndependent:
                    words[index] = (index.isMultiple(of: Tile.size) ? .zero : words[index - 1]) &+ delta
                default:
                    words[index] = delta
                }
            }
        }
        return words
    }
}
