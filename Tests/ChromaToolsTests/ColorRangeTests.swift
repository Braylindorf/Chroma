import ChromaCore
@testable import ChromaTools
import Foundation
import Testing

/// Color Range against a plain loop over every pixel and every color.
@Suite struct ColorRangeTests {
    enum Depth: CaseIterable { case eight, sixteen, thirtyTwo }
    private static let size = IntSize(width: 301, height: 270)

    /// A ramp with translucent and clear pixels, over more than one tile, with a raster that leaves part of the canvas
    /// empty. At 32 bits some of it is brighter than white.
    private struct Fixture {
        let image: ColorRangeImage
        let codes: [SIMD4<Int>]
        let maximum: Int

        init(_ depth: Depth) {
            let size = ColorRangeTests.size
            func words(_ p: IntPoint) -> SIMD4<UInt16> {
                let alpha: UInt16 = p.x % 11 == 0 ? (p.y % 2 == 0 ? 0 : 40_000) : .max
                return SIMD4(UInt16(p.x * 217), UInt16(p.y * 241), UInt16((p.x * 7919 + p.y * 104_729) % 65_536), alpha)
            }
            func half(_ p: IntPoint) -> SIMD4<Float16> {
                let w = words(p), alpha = Float(w.w) / 65_535
                let gain: Float = depth == .thirtyTwo && p.y > 200 ? 3 : 1
                return SIMD4<Float16>(SIMD4(Float(w.x) / 65_535 * gain, Float(w.y) / 65_535, Float(w.z) / 65_535, 1) * alpha)
            }
            if depth == .sixteen {
                var raster = RasterContent(format: .rgba16u)
                let area = IntRect(x: 3, y: 5, width: size.width - 3, height: size.height - 5)
                raster.editExact16(in: area) { p, _ in words(p) }
                image = ColorRangeImage(raster: raster, canvas: size)
                codes = IntRect(size: size).points.map { p in
                    // Color under alpha 0 doesn't count.
                    raster.exact16Pixel(at: p).flatMap { $0.w == 0 ? nil : SIMD4<Int>(truncatingIfNeeded: $0) } ?? .zero
                }
                maximum = 65_535
            } else {
                var buffer = PixelBuffer(size: size)
                for p in IntRect(size: size).points { buffer.setPixel(p.x, p.y, SIMD4<Float>(half(p))) }
                image = ColorRangeImage(buffer)
                codes = IntRect(size: size).points.map { p in
                    let c = SIMD4<Float>(half(p))
                    func byte(_ v: Float) -> Int { Int(min(max(v, 0), 1) * 255 + 0.5) }
                    guard c.w > 0 else { return SIMD4(byte(c.x), byte(c.y), byte(c.z), 0) }
                    let k = 1 / c.w
                    return SIMD4(byte(c.x * k), byte(c.y * k), byte(c.z * k), byte(c.w))
                }
                maximum = 255
            }
        }

        func color(_ x: Int, _ y: Int) -> RGBA { RGBA(SIMD4<Float>(codes[y * ColorRangeTests.size.width + x]) / Float(maximum)) }

        /// What the documentation of `ColorRangeImage.selection` says, one pixel and one color at a time.
        func reference(_ added: [RGBA], _ removed: [RGBA], fuzziness: Double, inverted: Bool) -> [UInt8] {
            let limit = Int((min(fuzziness * 255 / 200, 255) * Double(maximum / 255)).rounded())
            func codes(_ colors: [RGBA]) -> [SIMD4<Int>] {
                colors.map { SIMD4<Int>((SIMD4<Double>($0.simd) * Double(maximum)).rounded(.toNearestOrAwayFromZero)) }
            }
            let added = codes(added), removed = codes(removed)
            func match(_ pixel: SIMD4<Int>, _ colors: [SIMD4<Int>]) -> Float {
                var best: Float = 0
                for color in colors {
                    let distance = (0..<4).map { abs(pixel[$0] - color[$0]) }.max()!
                    best = max(best, limit == 0 ? (distance == 0 ? 1 : 0) : 1 - Float(distance) / Float(limit + 1))
                }
                return best
            }
            return self.codes.map { pixel in
                let a = match(pixel, added), r = match(pixel, removed)
                let coverage = r == 0 ? a : r == 1 ? 0 : a * (1 - r) / (1 - a * r)
                let byte = UInt8(min(max(coverage, 0), 1) * 255 + 0.5)
                return inverted ? 255 - byte : byte
            }
        }
    }

    @Test(arguments: Depth.allCases, [0.0, 1, 40, 200]) func oneColorIsTheLinearFalloffFromIt(_ depth: Depth, _ fuzziness: Double) {
        let fixture = Fixture(depth)
        for color in [fixture.color(150, 120), fixture.color(22, 31), RGBA(r: 0.91, g: 0.12, b: 0.4)] {
            let result = fixture.image.selection(ColorRangeSamples(color), fuzziness: fuzziness)
            #expect(result.mask.data == fixture.reference([color], [], fuzziness: fuzziness, inverted: false))
            #expect(result.bounds == Selection(mask: result.mask).bounds)
        }
    }

    @Test(arguments: Depth.allCases, [0.0, 25, 90]) func severalAddedAndRemovedColorsMatchTheReference(_ depth: Depth, _ fuzziness: Double) {
        let fixture = Fixture(depth)
        let added = [fixture.color(40, 200), fixture.color(150, 120), fixture.color(280, 30)]
        let removed = [fixture.color(160, 110), fixture.color(45, 190)]
        var samples = ColorRangeSamples()
        added.forEach { samples.add($0) }
        for inverted in [false, true] {
            #expect(fixture.image.selection(samples, fuzziness: fuzziness, inverted: inverted).mask.data
                == fixture.reference(added, [], fuzziness: fuzziness, inverted: inverted), "added")
        }
        removed.forEach { samples.remove($0) }
        for inverted in [false, true] {
            let result = fixture.image.selection(samples, fuzziness: fuzziness, inverted: inverted)
            #expect(result.mask.data == fixture.reference(added, removed, fuzziness: fuzziness, inverted: inverted), "removed")
            #expect(result.mask[150, 120] == (inverted ? 0 : 255), "an added color stays fully selected")
            #expect(result.mask[160, 110] == (inverted ? 255 : 0), "a removed color is left out")
        }
    }

    @Test func nothingAddedSelectsNothingAndInvertedEverything() {
        let fixture = Fixture(.eight)
        var samples = ColorRangeSamples()
        #expect(fixture.image.selection(samples, fuzziness: 40).isEmpty)
        samples.remove(fixture.color(10, 10))
        #expect(fixture.image.selection(samples, fuzziness: 40).isEmpty)
        #expect(fixture.image.selection(samples, fuzziness: 40, inverted: true).mask.data.allSatisfy { $0 == 255 })
    }

    @Test func theLatestWordOnAColorCounts() {
        let fixture = Fixture(.eight)
        let color = fixture.color(150, 120)
        var samples = ColorRangeSamples(color)
        samples.remove(color)
        #expect(samples.added.isEmpty && samples.removed == [color])
        samples.add(color)
        #expect(samples.added == [color] && samples.removed.isEmpty)
        // Two averages that are one code of this image.
        samples.remove(RGBA(r: color.r + 0.0005, g: color.g, b: color.b))
        #expect(samples.samples.count == 2)
        #expect(fixture.image.selection(samples, fuzziness: 0).isEmpty)
    }

    @Test func aLongDragKeepsABoundedSetThatStandsForAllOfIt() {
        let fixture = Fixture(.eight)
        var samples = ColorRangeSamples(RGBA(r: 1, g: 0, b: 1))
        samples.remove(RGBA(r: 0, g: 1, b: 1))
        var all: [RGBA] = [RGBA(r: 1, g: 0, b: 1)]
        for step in 0..<400 {
            let color = RGBA(r: Float(step) / 400, g: 0.5, b: 0.5)
            samples.add(color)
            all.append(color)
            #expect(samples.samples.last?.color == color)
        }
        #expect(samples.samples.count == ColorRangeSamples.limit)
        #expect(samples.added.first == RGBA(r: 1, g: 0, b: 1) && samples.removed.count == 1, "colors unlike the rest stay")
        // Thirty colors spread evenly over the drag are 0.034 apart.
        let gap = all.map { color in samples.added.map { max(abs($0.r - color.r), abs($0.b - color.b)) }.min()! }.max()!
        #expect(gap < 0.05, "the farthest any color of the drag is from a kept one")
        #expect(fixture.image.selection(samples, fuzziness: 60).mask.data.count == Self.size.area)
    }

    /// Colors that are nearly one another count once, and what they select stays within four levels.
    @Test(arguments: [Depth.eight, .sixteen]) func nearlyEqualColorsStandForEachOther(_ depth: Depth) {
        let fixture = Fixture(depth)
        let base = fixture.color(150, 120)
        let added = (0..<12).map { RGBA(r: base.r + Float($0) / 510, g: base.g, b: base.b) }
        var samples = ColorRangeSamples()
        added.forEach { samples.add($0) }
        let result = fixture.image.selection(samples, fuzziness: 200).mask.data
        let reference = fixture.reference(added, [], fuzziness: 200, inverted: false)
        #expect(zip(result, reference).allSatisfy { abs(Int($0) - Int($1)) <= 4 })
    }

    // MARK: Sampling

    @Test(arguments: Depth.allCases) func aSampledPixelSelectsItself(_ depth: Depth) throws {
        let fixture = Fixture(depth)
        for p in [IntPoint(x: 150, y: 120), IntPoint(x: 22, y: 31), IntPoint(x: 300, y: 269), IntPoint(x: 100, y: 230)] {
            let color = try #require(fixture.image.color(at: p))
            #expect(color == fixture.color(p.x, p.y))
            #expect(fixture.image.selection(ColorRangeSamples(color), fuzziness: 0).mask[p.x, p.y] == 255)
        }
        #expect(fixture.image.color(at: IntPoint(x: 22, y: 30)) == nil, "a transparent pixel has no color")
        for p in [IntPoint(x: -1, y: 5), IntPoint(x: 301, y: 5), IntPoint(x: 5, y: 270)] { #expect(fixture.image.color(at: p) == nil) }
    }

    @Test(arguments: Depth.allCases) func aSampleAveragesItsSquareByCoverage(_ depth: Depth) throws {
        let fixture = Fixture(depth)
        // Columns 21 to 23 hold a clear and a translucent pixel, and the last case is cut off by the corner.
        for p in [IntPoint(x: 23, y: 31), IntPoint(x: 300, y: 269)] {
            var sum = SIMD4<Double>.zero
            for y in p.y - 1...p.y + 1 { for x in p.x - 1...p.x + 1 where x < Self.size.width && y < Self.size.height {
                let c = SIMD4<Double>(fixture.codes[y * Self.size.width + x]) / Double(fixture.maximum)
                sum += SIMD4(c.x * c.w, c.y * c.w, c.z * c.w, c.w)
            } }
            let color = try #require(fixture.image.color(at: p, sampleSize: 3))
            for (value, expected) in [(color.r, sum.x), (color.g, sum.y), (color.b, sum.z)] {
                #expect(abs(Double(value) - expected / sum.w) < 1e-6)
            }
            #expect(color.a == fixture.color(p.x, p.y).a)
        }
    }
}

private extension IntRect {
    var points: [IntPoint] { (minY..<maxY).flatMap { y in (minX..<maxX).map { IntPoint(x: $0, y: y) } } }
}
