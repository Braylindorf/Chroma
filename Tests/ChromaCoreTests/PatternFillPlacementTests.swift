import CoreGraphics
import Foundation
import simd
import Testing
@testable import ChromaCore

private func noise(_ width: Int, _ height: Int) -> Pattern {
    var bytes = Data()
    for y in 0..<height {
        for x in 0..<width {
            let code = x * 37 + y * 91 + x * y * 29
            for channel in 0..<3 { bytes.append(UInt8(truncatingIfNeeded: code + channel * 53)) }
            bytes.append(255)
        }
    }
    return Pattern(name: "Noise", width: width, height: height, rgba8: bytes)
}

private func meanChange(_ a: PatternFill, _ b: PatternFill, side: Int = 64) -> Float {
    let a = a.sampler(), b = b.sampler()
    var sum: Float = 0
    for y in 0..<side {
        for x in 0..<side {
            let p = IntPoint(x: x, y: y)
            sum += abs(a.pixel(at: p).x - b.pixel(at: p).x) * 255
        }
    }
    return sum / Float(side * side)
}

/// Rounding in a transform or another file must not choose another quarter turn, tile size or level.
@Test func patternPlacementIgnoresRounding() {
    let tiles = [noise(40, 40), noise(10, 10), noise(7, 9)]
    for tile in tiles {
        for (scale, angle) in [(0.75, 45.0), (1, 45), (0.85, 30), (0.55, 35), (0.65, 35), (0.75, 80), (0.95, 10), (0.57, 30), (0.5, 90), (0.25, 0), (1.5, 90)] {
            let fill = PatternFill(pattern: tile, scale: scale, angle: angle, offset: SIMD2(2.5, -3.5))
            for (s, a, shift) in [(scale.nextDown, angle.nextDown, -1e-11), (scale.nextUp, angle.nextUp, 1e-11), (scale * (1 - 1e-12), angle - 1e-10, 0)] {
                let other = PatternFill(pattern: tile, scale: s, angle: a, offset: fill.offset + SIMD2(shift, -shift))
                #expect(meanChange(fill, other, side: 40) == 0, "\(tile.width) \(scale) \(angle)")
            }
            #expect(meanChange(PatternFill(pattern: tile, scale: scale, angle: 337.4995), PatternFill(pattern: tile, scale: scale, angle: -22.5005), side: 40) == 0)
            // The same angle from a transform of an upright tile about the origin.
            var upright = PatternFill(pattern: tile, scale: scale)
            upright = upright.applying(CGAffineTransform(rotationAngle: -angle * .pi / 180))
            guard angle <= 45 else { continue }
            #expect(meanChange(PatternFill(pattern: tile, scale: scale, angle: angle), upright, side: 40) == 0, "\(tile.width) \(scale) \(angle)")
        }
    }
}

/// Exact canvas edits move the texels that were already chosen, at every step and whatever the origin's fraction.
@Test func wholePixelEditsMovePatternPixels() {
    let side = 48.0
    let left = CGAffineTransform(translationX: -7, y: 12), right = CGAffineTransform(translationX: 1, y: 0)
    let mirror = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: side, ty: 0), upend = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: side)
    let turn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: side, ty: 0), back = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: side)
    let chains = [[right, mirror, right, turn, left], [turn, turn, turn, turn, turn], [mirror, upend, back, mirror, back]]
    func free(_ degrees: Double) -> CGAffineTransform { CGAffineTransform(rotationAngle: -degrees * .pi / 180) }
    // Right at and next to the steps that origins and angles count in, and ordinary fractions.
    let step = 1.0 / 1_048_576
    let offsets = [SIMD2(0.49999, 0.49999), SIMD2(0.5, 0.5), SIMD2(0.5 - step / 2, 0.5 + step / 2),
                   SIMD2((0.5 - step / 2).nextDown, (0.5 - step / 2).nextUp), SIMD2(-0.5, 0), SIMD2(-2.5, 3.1)]
    let frees: [CGAffineTransform?] = [nil, free(44.99949999), free(44.999995), free(45), free(45.000005), free(45.00049999), free(28.6).scaledBy(x: 0.9, y: 0.9)]
    let tile = noise(40, 40)
    for (index, offset) in offsets.enumerated() {
        for (scale, angle) in [(0.75, 30.0), (0.5, 0), (1.5, 0), (1, 45), (0.8, -90), (1, 0), (0.83332999949999, 0)] {
            for transform in index == 0 || scale == 0.75 ? frees : [nil] where scale <= 1 || transform == nil {
                let authored = PatternFill(pattern: tile, scale: scale, angle: angle, offset: offset)
                let first = transform.map(authored.applying) ?? authored
                let before = first.sampler()
                for chain in chains {
                    var fill = first, map = CGAffineTransform.identity
                    for (step, edit) in chain.enumerated() {
                        fill = fill.applying(edit)
                        map = map.concatenating(edit)
                        let after = fill.sampler()
                        var wrong = 0
                        for y in stride(from: 0, to: 48, by: 3) {
                            for x in 0..<48 {
                                let center = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5).applying(map)
                                let moved = IntPoint(x: Int(floor(center.x)), y: Int(floor(center.y)))
                                if simd_reduce_max(simd_abs(before.pixel(at: IntPoint(x: x, y: y)) - after.pixel(at: moved))) > 0.0001 { wrong += 1 }
                            }
                        }
                        #expect(wrong == 0, "\(offset) \(scale) \(angle) \(first.placement.basis) step \(step)")
                    }
                }
            }
        }
    }
}

/// A scale next to a whole level keeps its own repeat across a large canvas.
@Test func nearbyScalesStayApartFarFromTheOrigin() {
    let bars = Pattern(name: "Bars", width: 4, height: 1, rgba8: Data([0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255]))
    let far = IntPoint(x: 125_000, y: 0)
    #expect(PatternFill(pattern: bars, scale: 0.5).sampler().pixel(at: far).x == 0)
    #expect(PatternFill(pattern: bars, scale: 0.499996).sampler().pixel(at: far).x == 1)
}

/// Quarter turns of an unresized tile show every texel, however small the tile is.
@Test func quarterTurnsKeepEveryTexel() {
    for (width, height) in [(1, 1), (2, 2), (2, 1), (3, 5), (16, 9)] {
        let tile = noise(width, height), upright = PatternFill(pattern: tile).sampler()
        for quarters in 1...3 {
            let turned = PatternFill(pattern: tile, angle: Double(quarters) * 90).sampler()
            for y in -6..<20 {
                for x in -6..<20 {
                    let source = [IntPoint(x: x, y: y), IntPoint(x: -1 - y, y: x), IntPoint(x: -1 - x, y: -1 - y), IntPoint(x: y, y: -1 - x)][quarters]
                    #expect(turned.pixel(at: IntPoint(x: x, y: y)) == upright.pixel(at: source), "\(width)×\(height) \(quarters) \(x) \(y)")
                }
            }
        }
    }
    // A resize that leaves a side its length keeps its only stripe, on every turn.
    for length in [15, 16, 17, 40] {
        var bytes = Data(repeating: 0, count: length * 4)
        for x in 0..<length { bytes[4 * x + 3] = 255 }
        for channel in 0..<3 { bytes[4 * (length - 1) + channel] = 255 }
        for (width, height) in [(length, 1), (1, length)] {
            let stripe = Pattern(name: "Stripe", width: width, height: height, rgba8: bytes)
            for scale in [0.99, 1, 1.01] {
                for angle in [90.0, 180, 270] {
                    let sampler = PatternFill(pattern: stripe, scale: scale, angle: angle).sampler()
                    var peak: Float = 0
                    for i in 0..<length { peak = max(peak, sampler.pixel(at: IntPoint(x: i, y: 0)).x, sampler.pixel(at: IntPoint(x: 0, y: i)).x) }
                    #expect(peak > 0.9, "\(width)×\(height) \(scale) \(angle)")
                }
            }
        }
    }
    // Two texels wide after its resize, so losing one would leave a flat color.
    let bars = Pattern(name: "Bars", width: 4, height: 1, rgba8: Data([0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255]))
    let half = PatternFill(pattern: bars, scale: 0.5, angle: 180).sampler()
    #expect((0..<4).map { half.pixel(at: IntPoint(x: $0, y: 0)).x } == [1, 0, 1, 0])
    let reduced = PatternFill(pattern: bars, scale: 0.6, angle: 180).sampler()
    #expect(reduced.pixel(at: IntPoint(x: 0, y: 0)).x > 0.9 && reduced.pixel(at: IntPoint(x: 1, y: 0)).x < 0.1)
}

/// The resize of a turned tile runs into the averages at 50% and the unchanged texels at 100%. Rounding doesn't leave a
/// whole angle or scale.
@Test func patternPlacementsMeetAtTheirLimits() {
    let tile = noise(40, 40)
    func change(_ a: (Double, Double), _ b: (Double, Double)) -> Float {
        meanChange(PatternFill(pattern: tile, scale: a.0, angle: a.1), PatternFill(pattern: tile, scale: b.0, angle: b.1))
    }
    #expect(change((0.5, 30), (0.501, 30)) < 1.5)
    #expect(change((0.999, 30), (1, 30)) < 1.5)
    for (scale, angle) in [(0.75, 0.0), (0.75, 30), (0.75, 45), (0.75, 90), (1, 0), (1, 45), (1, 90), (0.5, 0)] {
        #expect(change((scale, angle), (scale, angle + 0.000001)) < 0.01, "\(scale) \(angle)")
        #expect(change((scale, angle), (scale, angle - 0.000001)) < 0.01, "\(scale) \(angle)")
        #expect(change((scale, angle), (scale * 1.0000000001, angle)) < 0.2, "\(scale) \(angle)")
    }
}

/// Zoomed-out cells average the pixels of the full view, also far from the origin.
@Test(arguments: [2, 4, 8, 16])
func reducedPatternsStayInStepWithTheFullView(footprint: Int) {
    func bars(_ count: Int, _ other: Int) -> Pattern {
        var bytes = Data()
        for i in 0..<(count * other) { bytes.append(contentsOf: i % count < count / 2 ? [0, 0, 0, 255] : [255, 255, 255, 255]) }
        return Pattern(name: "Bars", width: count, height: other, rgba8: bytes)
    }
    let edits = [CGAffineTransform.identity, CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1200, ty: 0), CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 1200, ty: 0)]
    for (pattern, scale) in [(bars(31, 1), 0.75), (bars(31, 1), 0.51), (bars(31, 1), 0.25), (bars(2, 1), 0.51), (bars(31, 31), 0.75), (bars(61, 40), 0.31), (bars(33, 1), 0.33), (bars(30, 30), 1), (bars(21, 20), 1.27), (bars(31, 3), 2.2)] {
        for angle in [0.0, 90, 180, -90, 30, 45, 100, 215] {
            for edit in edits {
                let fill = PatternFill(pattern: pattern, scale: scale, angle: angle, offset: SIMD2(3.5, 2)).applying(edit)
                let full = fill.sampler(), reduced = fill.sampler(footprint: footprint)
                var sum: Float = 0
                for y in 0..<16 {
                    for x in 0..<16 {
                        let corner = SIMD2(1040 + x * footprint, 1040 + y * footprint)
                        var average: Float = 0
                        for j in 0..<footprint {
                            for i in 0..<footprint { average += full.pixel(at: IntPoint(x: corner.x + i, y: corner.y + j)).x }
                        }
                        let center = SIMD2<Double>(corner) + Double(footprint) / 2
                        sum += abs(average / Float(footprint * footprint) - reduced.pixel(at: center).x)
                    }
                }
                // A block of more than 8 × 8 pixels counts 64 of them.
                #expect(sum / 256 < (footprint > 8 ? 0.04 : 0.0001), "\(pattern.width)×\(pattern.height) \(scale) \(angle) \(edit)")
            }
        }
    }
}

/// The size of a turned repeat is its scaled length to the nearest pixel, with halves up, whatever the edits before.
@Test func turnedRepeatsHaveTheirExactSize() throws {
    /// `length` × `percents` / 100 each × `to` / `from`, in whole numbers.
    func exact(_ length: Int, _ percents: [Int], _ to: Int, _ from: Int) -> Int {
        var length = length, over = percents.reduce(to, *)
        let under = percents.reduce(from) { result, _ in result * 100 }
        while 2 * over <= under {
            over *= 2
            length = length % 2 == 0 ? length / 2 : length
        }
        return max(1, (2 * length * over + under) / (2 * under))
    }
    func size(_ length: Int, _ percents: [Int], _ sides: [Int]) throws -> Int {
        let tile = Pattern(name: "Bar", width: length, height: 1, rgba8: Data(repeating: 255, count: 4 * length))
        var fill = PatternFill(pattern: tile, scale: Double(percents[0]) / 100, angle: 90)
        for percent in percents.dropFirst() { fill = fill.applying(CGAffineTransform(scaleX: Double(percent) / 100, y: Double(percent) / 100)) }
        for (from, to) in zip(sides, sides.dropFirst()) {
            fill = fill.applying(CGAffineTransform(scaleX: Double(to) / Double(from), y: Double(to) / Double(from)))
        }
        return try #require(PatternFillGrid(fill)).size.width
    }
    #expect(try size(7, [100], [140, 90]) == 5)
    #expect(try size(283, [103, 173], [900, 713]) == 400)
    #expect(try size(512, [100], [1024, 513]) == 257)

    var wrong: [String] = [], halves = 0
    func check(_ length: Int, _ percents: [Int], _ sides: [Int]) throws {
        let to = sides.last ?? 1, from = sides[0], expected = exact(length, percents, to, from)
        if try size(length, percents, sides) != expected { wrong.append("\(length) \(percents) \(sides) \(expected)") }
    }
    for percent in 1...1000 {
        for length in [1, 2, 7, 25, 40, 64, 99, 150, 283, 512, 1250] { try check(length, [percent], [1]) }
    }
    for from in [100, 140, 900, 1000, 1024, 1080, 1920, 3000, 4032, 7001] {
        for to in [15, 90, 333, 513, 713, 901, 1080, 2048, 5000] where 8 * to > from {
            for length in [7, 40, 283, 512, 1000] {
                for percents in [[100], [75], [33], [103, 173]] {
                    try check(length, percents, [from, to])
                    for middle in [77, 700, 3001] { try check(length, percents, [from, middle, to]) }
                }
            }
            // Lengths whose half falls exactly between two pixels.
            for length in 1...600 where (2 * length * to) % from == 0 && (2 * length * to / from) % 2 == 1 {
                halves += 1
                for sides in [[from, to], [from, 77, to], [from, 700, 3001, to]] { try check(length, [100], sides) }
            }
        }
    }
    #expect(halves > 100)
    #expect(wrong.isEmpty, "\(wrong.count): \(wrong.prefix(8))")
}

/// Resizing in bands gives every bit that resizing all rows and then all columns does.
@Test(arguments: [PatternFillBounds.float, .unit, .codes])
func resizedRepeatsMatchTwoWholePasses(bounds: PatternFillBounds) {
    func level(_ width: Int, _ height: Int) -> PatternFillLevel {
        var state: UInt32 = 5
        return PatternFillLevel(size: IntSize(width: width, height: height), pixels: (0..<(width * height)).map { _ in
            var color = SIMD4<Float>(0, 0, 0, 1)
            for channel in 0..<(bounds == .codes ? 3 : 4) {
                state = state &* 1664525 &+ 1013904223
                color[channel] = bounds == .codes ? Float(state >> 24) / 255 : Float(state >> 8) / 0x1p24 * (bounds == .float ? 3 : 1)
            }
            return color
        })
    }
    func reference(_ level: PatternFillLevel, _ size: IntSize, _ scale: Double) -> [SIMD4<Float>] {
        func pass(_ count: Int, _ lines: Int, to length: Int, _ read: (Int, Int) -> SIMD4<Float>) -> [[SIMD4<Float>]] {
            let taps = PatternFillResize.taps(from: count, to: length, scale: scale)
            return (0..<lines).map { line in
                (0..<length).map { i in
                    bounds.apply((0..<taps.span).reduce(.zero) {
                        $0 + read(clamp(taps.starts[i] + $1, 0, count - 1), line) * taps.weights[i * taps.span + $1]
                    })
                }
            }
        }
        let across = pass(level.size.width, level.size.height, to: size.width) { level.pixels[$1 * level.size.width + $0] }
        let down = pass(level.size.height, size.width, to: size.height) { across[$0][$1] }
        return (0..<size.height).flatMap { y in (0..<size.width).map { down[$0][y] } }
    }
    for (width, height, scale) in [(40, 700, 0.51), (211, 1300, 0.74), (90, 260, 0.78), (130, 420, 0.97), (3, 2, 0.6), (1, 900, 0.83), (17, 140, 2.6)] {
        let source = level(width, height)
        let size = IntSize(width: max(1, Int(Double(width) * scale + 0.5)), height: max(1, Int(Double(height) * scale + 0.5)))
        let resized = PatternFillResize.resized(source, to: size, scale: scale, bounds: bounds)
        #expect(resized.size == size && resized.pixels == reference(source, size, scale), "\(width) × \(height) at \(scale)")
    }
}

@Test func parallelPatternThumbnailKeepsEverySample() {
    let size = IntSize(width: 61, height: 49), step = SIMD2(31.2, 31.7)
    for (scale, angle) in [(0.75, 30.0), (6, 90), (1, 0)] {
        let sampler = PatternFill(pattern: noise(13, 10), scale: scale, angle: angle).sampler(footprint: 32)
        let samples = sampler.thumbnailSamples(size: size, step: step)
        let expected = (0..<size.area).map { i in
            sampler.pixel(at: SIMD2(Double(i % size.width) + 0.5, Double(i / size.width) + 0.5) * step)
        }
        #expect(samples == expected)
    }
}
