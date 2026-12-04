import ChromaCore
import ChromaTools
import Foundation
import Testing

@Suite struct PatternOpsTests {
    private func makeTestPattern() -> Pattern {
        // 2×2 distinct primary colors: (0,0)=Red, (1,0)=Green, (0,1)=Blue, (1,1)=White
        var buf = PixelBuffer(width: 2, height: 2)
        buf.setPixel(0, 0, RGBA(r: 1, g: 0, b: 0, a: 1).premultiplied)
        buf.setPixel(1, 0, RGBA(r: 0, g: 1, b: 0, a: 1).premultiplied)
        buf.setPixel(0, 1, RGBA(r: 0, g: 0, b: 1, a: 1).premultiplied)
        buf.setPixel(1, 1, RGBA(r: 1, g: 1, b: 1, a: 1).premultiplied)
        return Pattern(name: "Quad", buffer: buf)
    }

    @Test(arguments: [PixelFormat.rgba8, PixelFormat.rgba16f])
    func fillTilesWholeCanvasInBothFormats(format: PixelFormat) {
        let canvas = IntSize(width: 16, height: 12)
        var raster = RasterContent(format: format)
        let pattern = makeTestPattern()

        PatternOps.fill(&raster, canvas: canvas, selection: nil, pattern: pattern)

        #expect(raster.surface.format == format)
        for y in 0..<canvas.height {
            for x in 0..<canvas.width {
                let got = RGBA(premultiplied: raster.pixel(atDocument: IntPoint(x: x, y: y)))
                let want = pattern.color(atX: x, y: y)
                #expect(abs(got.r - want.r) < 0.01)
                #expect(abs(got.g - want.g) < 0.01)
                #expect(abs(got.b - want.b) < 0.01)
                #expect(abs(got.a - want.a) < 0.01)
            }
        }
    }

    /// A 32-bit layer gets the pattern's own colors, which can be brighter than white or outside the gamut.
    @Test(arguments: [BlendMode.normal, .linearDodge])
    func fillKeepsFloatColorsAtEveryScale(mode: BlendMode) throws {
        let canvas = IntSize(width: 12, height: 8)
        let values: [SIMD4<Float>] = [SIMD4(4096.25, 0.1234567, -0.25, 1), SIMD4(0.5, 2.5, 0.0009765625, 0.75),
                                      SIMD4(0, 0, 0, 1), SIMD4(16, 8, 4, 1)]
        var captured = RasterContent(format: .rgba32f)
        values.withUnsafeBufferPointer { captured.writeFloatPixels($0, stride: 2, in: IntRect(x: 0, y: 0, width: 2, height: 2)) }
        let pattern = try #require(PatternOps.defineFloat32Pattern(name: "Light", from: captured, canvas: IntRect(size: canvas),
                                                                   selection: nil))
        func filled(_ scale: Double) -> RasterContent {
            var raster = RasterContent(format: .rgba32f)
            PatternOps.fill(&raster, canvas: canvas, selection: nil, pattern: pattern, scale: scale, blendMode: mode)
            return raster
        }
        func pixel(_ raster: RasterContent, _ x: Int, _ y: Int) -> SIMD4<Float> {
            raster.readFloatPixels(in: IntRect(x: x, y: y, width: 1, height: 1))[0]
        }
        func same(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Bool { (0..<4).allSatisfy { abs(a[$0] - b[$0]) <= max(1, abs(b[$0])) * 1e-6 } }
        let plain = filled(100), half = filled(50), double = filled(200)
        let average = values.reduce(.zero, +) / 4
        for y in 0..<canvas.height {
            for x in 0..<canvas.width {
                #expect(pixel(plain, x, y) == values[y % 2 * 2 + x % 2])
                #expect(same(pixel(half, x, y), average))
            }
        }
        // Between the centers of the four pixels, weighted by distance.
        let mixed = (values[0] * 9 + values[1] * 3 + values[2] * 3 + values[3]) / 16
        #expect(same(pixel(double, 1, 1), mixed))
        // Other depths read the pattern in their own range.
        var bytes = RasterContent(format: .rgba8)
        PatternOps.fill(&bytes, canvas: canvas, selection: nil, pattern: pattern)
        let clamped = bytes.pixel(atDocument: .zero)
        #expect(clamped.x == 1 && abs(clamped.y - 0.1234567) < 0.01 && clamped.z == 0)
    }

    @Test(arguments: [PixelFormat.rgba8, PixelFormat.rgba16f])
    func fillRespectsSelectionAndLayerAndPatternOffsets(format: PixelFormat) {
        let canvas = IntSize(width: 32, height: 32)
        // Raster shifted to a non-zero (negative) offset
        var raster = RasterContent(format: format, at: IntPoint(x: -7, y: 5))
        let selRect = IntRect(x: 6, y: 8, width: 10, height: 10)
        let selection = Selection(rect: selRect, canvas: canvas)
        let pattern = makeTestPattern()
        let origin = IntPoint(x: 3, y: -1)

        PatternOps.fill(&raster, canvas: canvas, selection: selection, pattern: pattern, origin: origin)

        // Outside selection stays transparent
        #expect(raster.pixel(atDocument: IntPoint(x: 5, y: 8)).w == 0)
        #expect(raster.pixel(atDocument: IntPoint(x: 16, y: 8)).w == 0)
        #expect(raster.pixel(atDocument: IntPoint(x: 6, y: 18)).w == 0)

        // Inside selection matches shifted pattern coordinates
        for y in selRect.minY..<selRect.maxY {
            for x in selRect.minX..<selRect.maxX {
                let got = RGBA(premultiplied: raster.pixel(atDocument: IntPoint(x: x, y: y)))
                let want = pattern.color(atX: x - origin.x, y: y - origin.y)
                #expect(abs(got.r - want.r) < 0.01)
                #expect(abs(got.g - want.g) < 0.01)
                #expect(abs(got.b - want.b) < 0.01)
            }
        }
    }

    @Test func fillSupportsPreserveTransparencyAndOpacity() {
        let canvas = IntSize(width: 8, height: 8)
        var base = PixelBuffer(width: 4, height: 4, fill: RGBA(r: 0, g: 0, b: 0, a: 1))
        var raster = RasterContent(buffer: base, at: IntPoint(x: 2, y: 2), format: .rgba8)
        base.fill(.white)
        let white = Pattern(name: "White", buffer: base)

        PatternOps.fill(&raster, canvas: canvas, selection: nil, pattern: white, opacity: 0.5, preserveTransparency: true)

        // Untouched transparent area stays transparent
        #expect(raster.pixel(atDocument: IntPoint(x: 0, y: 0)).w == 0)
        // Opaque area blended 50% white over black
        let mid = RGBA(premultiplied: raster.pixel(atDocument: IntPoint(x: 3, y: 3)))
        #expect(abs(mid.r - 0.5) < 0.02)
        #expect(abs(mid.g - 0.5) < 0.02)
        #expect(abs(mid.b - 0.5) < 0.02)
        #expect(abs(mid.a - 1) < 0.01)
    }

    @Test func definePatternFromSelectionAndLayer() throws {
        let canvas = IntSize(width: 20, height: 20)
        var buf = PixelBuffer(width: 20, height: 20, fill: RGBA(r: 0, g: 0, b: 1, a: 1))
        for y in 4..<10 {
            for x in 5..<11 {
                buf.setPixel(x, y, RGBA(r: 1, g: 0.5, b: 0, a: 1).premultiplied)
            }
        }
        let raster = RasterContent(buffer: buf, at: .zero, format: .rgba8)

        let sel = Selection(rect: IntRect(x: 5, y: 4, width: 6, height: 6), canvas: canvas)
        let fromSel = try #require(PatternOps.definePattern(name: "Orange", from: raster, canvas: canvas, selection: sel))
        #expect(fromSel.name == "Orange")
        #expect(fromSel.size == IntSize(width: 6, height: 6))
        let c = fromSel.color(atX: 0, y: 0)
        #expect(abs(c.r - 1) < 0.01 && abs(c.g - 0.5) < 0.01 && abs(c.b - 0) < 0.01)

        let fromLayer = try #require(PatternOps.definePattern(name: "Whole", from: raster, canvas: canvas, selection: nil))
        #expect(fromLayer.size == canvas)
        #expect(abs(fromLayer.color(atX: 0, y: 0).b - 1) < 0.01)
    }
}
