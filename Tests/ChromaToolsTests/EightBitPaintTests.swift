import ChromaCore
import ChromaTools
import CoreGraphics
import Testing

@MainActor
@Suite struct EightBitPaintTests {
    @Test func brushAccumulatesCoverageBeforeQuantizingAndEraserClears() throws {
        let ctx = context()
        let brush = try #require(PaintTools.make(.brush))
        ctx.foregroundColor = paintRed
        ctx.options.paint.brush = BrushSettings(diameter: 32, hardness: 1, spacing: 0.05)
        ctx.options.paint.brush.opacity = 0.4
        ctx.options.paint.brush.flow = 0.003
        ctx.options.paint.brush.smoothing = 0
        brush.mouseDown(paintEvent(60.5, 60.5), ctx)
        #expect(ctx.pixel(60, 60).w == 0) // first dab is below half a byte level
        for i in 0..<540 {
            brush.mouseDragged(paintEvent(i.isMultiple(of: 2) ? 65.5 : 60.5, 60.5), ctx)
        }
        brush.mouseUp(paintEvent(60.5, 60.5), ctx)
        let result = ctx.color(60, 60)
        #expect(result.a > 0.39 && result.a <= 0.4 + 1 / 255)
        #expect(abs(result.r - 1) < 0.0001)
        #expect(ctx.actions == ["Brush Tool"])
        let eraser = try #require(PaintTools.make(.eraser))
        click(eraser, paintEvent(60.5, 60.5), ctx)
        #expect(ctx.pixel(60, 60) == .zero)
        expectEightBit(ctx)
    }

    @Test func lockedTransparencyKeepsTheStoredAlphaByte() throws {
        var source = PixelBuffer(width: 64, height: 64)
        source.setPixel(20, 20, RGBA(r: 0, g: 1, b: 0, a: 0.25).premultiplied)
        let ctx = context(source)
        let id = try #require(ctx.document.activeLayerID)
        ctx.document.updateLayer(id) { $0.locks.insert(.transparency) }
        let alpha = ctx.pixel(20, 20).w
        ctx.foregroundColor = paintBlue
        let brush = try #require(PaintTools.make(.brush))
        click(brush, paintEvent(20.5, 20.5), ctx)
        #expect(ctx.pixel(20, 20).w == alpha)
        #expect(ctx.color(20, 20).b == 1)
        #expect(ctx.pixel(21, 20) == .zero)
        expectEightBit(ctx)
    }

    @Test func bucketWritesEightBitThroughASelection() throws {
        let ctx = context()
        ctx.document.selection = Selection(rect: IntRect(x: 4, y: 5, width: 7, height: 10), canvas: ctx.document.size)
        ctx.foregroundColor = paintBlue
        ctx.options.paint.fillOpacity = 0.5
        let bucket = try #require(PaintTools.make(.paintBucket))
        click(bucket, paintEvent(6.5, 6.5), ctx)
        #expect(abs(ctx.pixel(6, 6).w - 0.5) <= 1 / 255)
        #expect(ctx.color(6, 6).b == 1)
        #expect(ctx.pixel(6, 4) == .zero)
        expectEightBit(ctx)
    }

    @Test(arguments: [16, 256])
    func gradientDitherUsesOrderedEightBitLevels(_ height: Int) throws {
        // The larger gradient also exercises the GPU path when Metal is available.
        func draw(dither: Bool) throws -> MockToolContext {
            let size = IntSize(width: 600, height: height)
            let ctx = MockToolContext(Document(size: size, background: nil))
            ctx.options.paint.gradientDither = dither
            ctx.options.paint.gradientPreset = .blackToWhite
            let tool = try #require(PaintTools.make(.gradient))
            tool.mouseDown(paintEvent(0.5, 0.5), ctx)
            tool.mouseUp(paintEvent(510.5, 0.5), ctx)
            expectEightBit(ctx)
            return ctx
        }
        let flat = try draw(dither: false)
        let dithered = try draw(dither: true)
        let x = 151 // Midway between the 75th and 76th byte levels.
        #expect((0..<4).allSatisfy { flat.pixel(x, $0).x == flat.pixel(x, 0).x })
        #expect(Set((0..<4).map { dithered.pixel(x, $0).x }).count == 2)
        for y in 0..<4 {
            #expect(dithered.pixel(x, y) == dithered.pixel(x, y + 4))
            #expect(abs(dithered.pixel(x, y).x - flat.pixel(x, y).x) <= 1.001 / 255)
            #expect(dithered.pixel(x, y).w == 1)
            #expect(dithered.color(0, y) == .black && dithered.color(511, y) == .white)
        }
    }

    @Test func cloneAndHealKeepAnEightBitRaster() throws {
        var source = PixelBuffer(width: 80, height: 64, fill: RGBA(white: 0.58))
        for y in 29...31 { for x in 29...31 { source.setPixel(x, y, RGBA.black.premultiplied) } }
        source.setPixel(8, 8, paintBlue.premultiplied)
        let ctx = context(source)
        let clone = try #require(PaintTools.make(.cloneStamp))
        ctx.options.paint.cloneStamp.diameter = 5
        click(clone, paintEvent(8.5, 8.5, .option), ctx)
        click(clone, paintEvent(55.5, 8.5), ctx)
        #expect(ctx.color(55, 8) == paintBlue)
        let healing = try #require(PaintTools.make(.spotHealing))
        ctx.options.paint.healing.diameter = 15
        click(healing, paintEvent(30.5, 30.5), ctx)
        #expect(abs(ctx.color(30, 30).r - 0.58) < 0.06)
        #expect(ctx.color(55, 8) == paintBlue)
        expectEightBit(ctx)
    }

    @Test func smudgeUsesWorkingPrecisionAcrossEventBatches() throws {
        var source = PixelBuffer(width: 80, height: 64, fill: paintBlue)
        for y in 0..<64 { for x in 0..<20 { source.setPixel(x, y, paintRed.premultiplied) } }
        func drag(batched: Bool) throws -> MockToolContext {
            let ctx = context(source)
            ctx.options.paint.retouch = BrushSettings(diameter: 10, hardness: 0.5, spacing: 0.1)
            ctx.options.paint.retouch.smoothing = 0
            let tool = try #require(PaintTools.make(.smudge))
            tool.mouseDown(paintEvent(15.5, 20.5), ctx)
            if !batched {
                for x in 16...27 { tool.mouseDragged(paintEvent(Double(x) + 0.5, 20.5), ctx) }
            }
            tool.mouseUp(paintEvent(28.5, 20.5), ctx)
            return ctx
        }
        let single = try drag(batched: true)
        let split = try drag(batched: false)
        for x in 15..<30 { #expect(single.pixel(x, 20) == split.pixel(x, 20)) }
        #expect(single.color(22, 20).r > 0)
        expectEightBit(single)
    }

    @Test(arguments: [ToolID.blur, .sharpen, .dodge, .burn, .sponge])
    func retouchWritesEightBit(_ id: ToolID) throws {
        var source = PixelBuffer(width: 80, height: 64, fill: RGBA(r: 0.3, g: 0.5, b: 0.4))
        source.setPixel(30, 30, RGBA(r: 0.7, g: 0.45, b: 0.3).premultiplied)
        let ctx = context(source)
        ctx.options.paint.retouchStrength = 1
        ctx.options.paint.toningExposure = 1
        let before = ctx.pixel(30, 30)
        click(try #require(PaintTools.make(id)), paintEvent(30.5, 30.5), ctx)
        #expect(ctx.pixel(30, 30) != before)
        #expect(ctx.pixel(30, 30).w == before.w)
        expectEightBit(ctx)
    }

    private func context(_ source: PixelBuffer? = nil) -> MockToolContext {
        if let source {
            return MockToolContext(Document(size: source.size, layers: [.pixels("Paint", buffer: source, format: .rgba8)]))
        }
        return MockToolContext(Document(size: IntSize(width: 128, height: 128), background: nil))
    }

    private func expectEightBit(_ ctx: MockToolContext) {
        let surface = ctx.document.activeLayer?.raster?.surface
        #expect(surface?.format == .rgba8)
        #expect(surface?.tiles.values.allSatisfy { $0.format == .rgba8 } == true)
    }
}
