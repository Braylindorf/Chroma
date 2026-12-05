@testable import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Foundation
import simd
import Testing

@Suite struct WarpTests {
    private let size = CGSize(width: 240, height: 110)

    // MARK: Presets

    @Test(arguments: WarpStyle.allCases) func atZeroNothingMovesAtAll(_ style: WarpStyle) {
        let rest = (0..<16).map { SIMD2(Double($0 % 4) / 3, Double($0 / 4) / 3) }
        #expect(style.patch(bend: 0, horizontal: 0, vertical: 0, size: size).points == rest)
        #expect(Warp(style, bend: 0, horizontal: 0, vertical: 0, size: size).patch.isIdentity)
        for (bend, horizontal, vertical) in [(1.0, 0.0, 0.0), (0, -1, 0), (0, 0, 1)] {
            #expect((style.patch(bend: bend, horizontal: horizontal, vertical: vertical, size: size).points != rest) == style.isPreset)
        }
    }

    private func point(_ patch: WarpPatch, _ u: Double, _ v: Double) -> SIMD2<Double> {
        // Middle of the box at zero, in pixels.
        let box = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        return WarpSurface(patch, over: box, through: matrix_identity_double3x3)?.point(SIMD2(u, v)) ?? SIMD2(repeating: .nan)
    }

    /// What each preset is called for: which edges move, which way, and what stays.
    @Test func presetsBendAsTheyAreNamed() {
        let w = size.width / 2, h = size.height / 2
        func at(_ style: WarpStyle, _ bend: Double, _ u: Double, _ v: Double) -> SIMD2<Double> {
            point(style.patch(bend: bend, horizontal: 0, vertical: 0, size: size), u, v)
        }
        func near(_ a: SIMD2<Double>, _ x: Double, _ y: Double, _ tolerance: Double = 1e-9) -> Bool { simd_distance(a, SIMD2(x, y)) < tolerance }
        for bend in [50.0, -50] {
            let d = h * bend / 100
            #expect(near(at(.arcUpper, bend, 0.5, 0), 0, -h - d) && near(at(.arcUpper, bend, 0.5, 1), 0, h))
            #expect(near(at(.arcLower, bend, 0.5, 1), 0, h + d) && near(at(.arcLower, bend, 0.5, 0), 0, -h))
            #expect(near(at(.arch, bend, 0.5, 0), 0, -h - d) && near(at(.arch, bend, 0.5, 1), 0, h - d))
            #expect(near(at(.bulge, bend, 0.5, 0), 0, -h - d) && near(at(.bulge, bend, 0.5, 1), 0, h + d))
            #expect(near(at(.rise, bend, 0, 0.5), -w, d) && near(at(.rise, bend, 1, 0.5), w, -d))
            for style in [WarpStyle.arcUpper, .arcLower, .arch, .bulge, .flag, .wave, .fish, .fisheye, .inflate, .squeeze, .twist] {
                #expect(near(at(style, bend, 0, 0), -w, -h) && near(at(style, bend, 1, 1), w, h), "\(style) keeps its corners")
            }
            // Flag goes up and then down by the bend. Wave leaves the edges, and Fish mirrors them.
            let first = 0.5 - 0.5 / 3.0.squareRoot()
            #expect(abs(at(.flag, bend, first, 0).y + h + d) < 1e-9 && abs(at(.flag, bend, 1 - first, 1).y - h - d) < 1e-9)
            #expect(abs(at(.wave, bend, first, 0).y + h) < 1e-9 && abs(at(.wave, bend, first, 0.5).y + d) < 1e-9)
            #expect(abs(at(.fish, bend, first, 0).y + h + d) < 1e-9 && abs(at(.fish, bend, first, 1).y - h - d) < 1e-9)
            // Inflate swells where Squeeze pinches.
            #expect((at(.inflate, bend, 1, 0.5).x - w) * bend > 0 && (at(.squeeze, bend, 1, 0.5).x - w) * bend < 0)
            // Fisheye keeps the edges and spreads the middle.
            #expect(near(at(.fisheye, bend, 0.5, 0), 0, -h) && (at(.fisheye, bend, 0.7, 0.5).x - 0.4 * w) * bend > 0)
            // Twist turns the middle clockwise for a positive bend.
            #expect(near(at(.twist, bend, 0.5, 0.5), 0, 0) && (at(.twist, bend, 0.7, 0.5).y) * bend > 0)
            // Arc's edges are circles about one center, and its middle row keeps its length.
            let angle = 50.0 / 100 * Double.pi / 2, up = bend > 0 ? 1.0 : -1
            let center = SIMD2(0, up * w / angle)
            for v in [0.0, 0.5, 1] {
                let y = (v - 0.5) * 2 * h, radius = w / angle - up * y
                for u in [0.0, 0.2, 0.5, 0.9, 1] { #expect(abs(simd_distance(at(.arc, bend, u, v), center) - radius) < 0.02 * radius) }
            }
        }
    }

    @Test(arguments: WarpStyle.presets) func distortionTapersOneSide(_ style: WarpStyle) {
        for bend in [0.0, 40] {
            let wide = style.patch(bend: bend, horizontal: 50, vertical: 0, size: size), plain = style.patch(bend: bend, horizontal: 0, vertical: 0, size: size)
            func side(_ patch: WarpPatch, _ u: Double) -> Double { simd_distance(point(patch, u, 0), point(patch, u, 1)) }
            #expect(side(wide, 1) > side(plain, 1) && side(wide, 0) < side(plain, 0))
            let low = style.patch(bend: bend, horizontal: 0, vertical: 50, size: size)
            func row(_ patch: WarpPatch, _ v: Double) -> Double { simd_distance(point(patch, 0, v), point(patch, 1, v)) }
            #expect(row(low, 1) > row(plain, 1) && row(low, 0) < row(plain, 0))
        }
    }

    // MARK: Pixels

    private func raster(_ rect: IntRect, _ format: PixelFormat) -> RasterContent {
        var raster = RasterContent(format: .rgba32f, at: rect.origin)
        let pixels = (0..<rect.area).map { i -> SIMD4<Float> in
            let x = Float(i % rect.width) / Float(rect.width), y = Float(i / rect.width) / Float(rect.height)
            let a: Float = 0.5 + 0.5 * y
            return SIMD4(x * a, y * a, (0.5 + 0.4 * sin(x * 60) * cos(y * 43)) * a, a)
        }
        raster.writeFloatPixels(pixels, in: rect, selection: nil)
        return RasterContent(surface: raster.surface.converted(to: format), offset: raster.offset)
    }

    private func bent(_ rect: IntRect, by travel: SIMD2<Double> = SIMD2(0.2, -0.3)) throws -> WarpSurface {
        var patch = WarpPatch.identity
        patch.moveSurface(at: SIMD2(0.35, 0.6), by: travel)
        return try #require(WarpSurface(patch, over: rect.cgRect, through: matrix_identity_double3x3))
    }

    /// At rest every sample falls on the middle of a pixel, at each depth, across tiles and with each method.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f], Interpolation.allCases)
    func aGridAtRestCopiesTheSamples(_ format: PixelFormat, _ interpolation: Interpolation) throws {
        let rect = IntRect(x: -37, y: 190, width: 330, height: 141), source = raster(rect, format)
        let surface = try #require(WarpSurface(.identity, over: rect.cgRect, through: matrix_identity_double3x3))
        let result = try #require(WarpResampler.raster(source, source: rect, surface: surface, interpolation: interpolation, format: format))
        #expect(result.surface.format == format && result.planeBounds() == rect)
        for p in [(0, 0), (329, 140), (218, 66), (219, 65), (36, 10), (37, 100)].map({ rect.origin + IntPoint(x: $0.0, y: $0.1) }) {
            #expect(simd_abs(result.pixel(atDocument: p) - source.pixel(atDocument: p)).max() <= (format == .rgba16u ? 2.0 / 65535 : 1e-3))
        }
    }

    /// Any pixel is the source's color where the surface has it, whichever tile it is in.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f]) func pixelsAreSampledWhereTheSurfaceHasThem(_ format: PixelFormat) throws {
        let rect = IntRect(x: 210, y: 220, width: 420, height: 330), source = raster(rect, format), surface = try bent(rect)
        let result = try #require(WarpResampler.raster(source, source: rect, surface: surface, interpolation: .bilinear, format: format))
        let exact = raster(rect, .rgba32f)
        for y in stride(from: rect.minY + 12, to: rect.maxY - 12, by: 17) {
            for x in stride(from: rect.minX + 12, to: rect.maxX - 12, by: 19) {
                guard let uv = surface.locate(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) else { continue }
                let p = surface.sourcePoint(uv) - 0.5, corner = IntPoint(x: Int(floor(p.x)), y: Int(floor(p.y)))
                let tx = Float(p.x - floor(p.x)), ty = Float(p.y - floor(p.y))
                guard rect.insetBy(dx: 2, dy: 2).contains(corner) else { continue }
                func pixel(_ dx: Int, _ dy: Int) -> SIMD4<Float> { exact.pixel(atDocument: corner + IntPoint(x: dx, y: dy)) }
                let top = simd_mix(pixel(0, 0), pixel(1, 0), SIMD4(repeating: tx)), low = simd_mix(pixel(0, 1), pixel(1, 1), SIMD4(repeating: tx))
                let expected = simd_mix(top, low, SIMD4(repeating: ty))
                let miss = simd_abs(result.pixel(atDocument: IntPoint(x: x, y: y)) - expected).max()
                #expect(miss < (format == .rgba8 ? 0.008 : 1e-4), "\(x), \(y)")
            }
        }
    }

    /// Blocks that need more of the source than one may read at once are split, and give the same.
    @Test func muchSmallerResultsReadTheSourceInParts() throws {
        let rect = IntRect(x: 0, y: 0, width: 3000, height: 2200)
        var source = RasterContent(format: .rgba8)
        source.surface.fill(premultiplied: SIMD4(0.2, 0.4, 0.6, 1), in: rect)
        source.surface.fill(premultiplied: SIMD4(1, 0, 0, 1), in: IntRect(x: 1500, y: 0, width: 1500, height: 2200))
        let shrink = simd_double3x3(rows: [SIMD3(0.04, 0, 10), SIMD3(0, 0.04, 10), SIMD3(0, 0, 1)])
        var patch = WarpPatch.identity
        patch.points[5] += SIMD2(0.1, 0.1)
        let surface = try #require(WarpSurface(patch, over: rect.cgRect, through: shrink))
        let resampler = try #require(WarpResampler(surface, of: rect, interpolation: .bilinear))
        // Reads can come from several blocks at once.
        let largest = Largest(), full = source
        let block = IntRect(x: 0, y: 0, width: 140, height: 110)
        let pixels = try #require(resampler.samples(in: [block]) { window in
            largest.note(window.area)
            return full.read(documentRect: window).data.withUnsafeBytes { $0.bindMemory(to: SIMD4<Float16>.self).map { SIMD4<Float>($0) } }
        }[0])
        #expect(largest.value > 0 && largest.value <= 600_000)
        #expect(simd_distance(pixels[60 * 140 + 25], SIMD4(0.2, 0.4, 0.6, 1)) < 0.01)
        #expect(simd_distance(pixels[60 * 140 + 120], SIMD4(1, 0, 0, 1)) < 0.01)
        #expect(pixels[5 * 140 + 5] == .zero)
        #expect((15..<90).allSatisfy { y in (15..<125).allSatisfy { pixels[y * 140 + $0].w > 0.999 } })
    }

    private final class Largest: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var value = 0
        func note(_ next: Int) { lock.withLock { value = max(value, next) } }
    }

    @Test func nearestNeighborKeepsItsColorsAndHardEdges() throws {
        let rect = IntRect(x: 20, y: 20, width: 90, height: 70)
        var buffer = PixelBuffer(width: 90, height: 70, fill: RGBA(r: 1, g: 0, b: 0, a: 1))
        for y in 0..<70 { for x in 45..<90 { buffer.setPixel(x, y, SIMD4(0, 0, 1, 1)) } }
        let source = try #require(Layer.pixels("Two", buffer: buffer, at: rect.origin).raster)
        let result = try #require(WarpResampler.raster(source, source: rect, surface: try bent(rect), interpolation: .nearestNeighbor, format: .rgba8))
        let area = try #require(result.planeBounds())
        var seen = Set<[Float]>()
        for y in area.minY..<area.maxY {
            for x in area.minX..<area.maxX {
                let p = result.pixel(atDocument: IntPoint(x: x, y: y))
                seen.insert([p.x, p.y, p.z, p.w])
            }
        }
        #expect(seen == [[1, 0, 0, 1], [0, 0, 1, 1], [0, 0, 0, 0]])
    }

    /// A 16-bit layer keeps its tile grid and what it says it holds.
    @Test func wordsStayOnTheirTiles() throws {
        let rect = IntRect(x: 30, y: 40, width: 200, height: 150)
        var source = raster(rect, .rgba16u)
        source.declaredExtent = rect.insetBy(dx: -4, dy: -3).offset(by: .zero - source.offset)
        let box = rect.insetBy(dx: -4, dy: -3), surface = try bent(box)
        let result = try #require(WarpResampler.raster(source, source: box, surface: surface, interpolation: .bicubic, format: .rgba16u))
        #expect(result.offset == source.offset)
        #expect(result.declaredExtent?.offset(by: result.offset) == surface.bounds)
        #expect(WarpResampler.raster(source, source: box, surface: surface, interpolation: .bicubic, format: .rgba8) == nil)
    }

    @Test(arguments: [false, true]) func masksKeepTheirDefaultOutside(_ words: Bool) throws {
        var mask = LayerMask(size: IntSize(width: 60, height: 40), origin: IntPoint(x: 20, y: 30))
        let data = (0..<2400).map { UInt16(($0 % 60) * 1000) }
        if words { mask.setWordBuffer(GrayMask16(size: IntSize(width: 60, height: 40), data: data)) } else {
            mask.buffer = GrayBuffer(width: 60, height: 40, data: data.map { UInt8($0 >> 8) })
        }
        mask.defaultValue = 200
        mask.adjustments = MaskAdjustments(density: 0.7, feather: 9)
        let surface = try bent(IntRect(x: 10, y: 20, width: 100, height: 80), by: SIMD2(0.05, -0.1))
        let result = WarpResampler.mask(mask, surface: surface, interpolation: .bilinear)
        #expect(result.is16Bit == words && result.defaultValue == 200 && result.revision != mask.revision)
        #expect(result.adjustments == mask.adjustments.scaled(by: surface.featherScale(at: mask.bounds.offset(by: mask.origin))))
        #expect(result.adjustments != mask.adjustments && result.adjustments.density == 0.7)
        for uv in [SIMD2(0.2, 0.3), SIMD2(0.4, 0.5), SIMD2(0.6, 0.45)] {
            let from = surface.sourcePoint(uv), to = surface.point(uv)
            let expected = Float((from.x - 20.5) * 1000 / 65535)
            let found = result.coverage(atDocument: IntPoint(x: Int(to.x.rounded(.down)), y: Int(to.y.rounded(.down))))
            #expect(abs(found - expected) < 0.02)
        }
        let area = result.bounds.offset(by: result.origin)
        #expect(result.coverage(atDocument: IntPoint(x: area.maxX + 5, y: area.maxY)) == 200.0 / 255)
        // One that the box doesn't reach leaves only its default.
        mask.origin = IntPoint(x: 900, y: 900)
        let away = WarpResampler.mask(mask, surface: surface, interpolation: .bilinear)
        #expect(away.coverage(atDocument: IntPoint(x: 910, y: 910)) == 200.0 / 255)
    }
}
