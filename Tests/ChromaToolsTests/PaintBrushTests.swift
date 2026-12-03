import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaTools

@MainActor
@Suite struct PaintBrushTests {
    @Test func dabSpacingAcrossEventBatches() {
        var settings = BrushSettings(diameter: 10, hardness: 1, spacing: 0.5)
        settings.smoothing = 0
        let start = BrushSample(paintEvent(10.5, 20.5))
        var path = BrushPath(start: start, settings: settings)
        var dabs = [start]
        for x in [12.5, 16.5, 24.5, 38.5, 43.5] {
            path.append(BrushSample(paintEvent(x, 20.5)), into: &dabs)
        }
        path.finish(at: BrushSample(paintEvent(60.5, 20.5)), into: &dabs)
        #expect(dabs.count == 11)
        for (index, dab) in dabs.enumerated() {
            #expect(abs(dab.position.x - (10.5 + Double(index) * 5)) < 0.0001)
            #expect(dab.position.y == 20.5)
        }

        settings.diameter = 1
        settings.spacing = 0.01
        path = BrushPath(start: start, settings: settings)
        dabs = [start]
        path.finish(at: BrushSample(paintEvent(11.5, 20.5)), into: &dabs)
        #expect(dabs.count == 101)
    }

    @Test func spacedDabsInterpolateStylusSamples() throws {
        var settings = BrushSettings(diameter: 4, hardness: 1, spacing: 0.5)
        settings.pressureControlsSize = false
        let start = BrushSample(ToolEvent(location: .zero, pressure: 0.25, tilt: .zero, timestamp: 3, isTablet: true))
        let end = BrushSample(ToolEvent(location: CGPoint(x: 4, y: 0), pressure: 0.75,
                                        tilt: CGPoint(x: 1, y: -0.5), timestamp: 5, isTablet: true))
        var path = BrushPath(start: start, settings: settings)
        var dabs: [BrushSample] = []
        path.line(to: end, into: &dabs)
        let middle = try #require(dabs.first)
        #expect(middle.position == CGPoint(x: 2, y: 0))
        #expect(middle.pressure == 0.5 && middle.tilt == CGPoint(x: 0.5, y: -0.25))
        #expect(middle.timestamp == 4)
    }

    @Test func curvedPathAndPulledString() {
        var settings = BrushSettings(diameter: 6, hardness: 1, spacing: 0.1)
        settings.smoothing = 0.5
        let start = BrushSample(paintEvent(0, 0))
        var path = BrushPath(start: start, settings: settings)
        var dabs = [start]
        path.append(BrushSample(paintEvent(1, 0)), into: &dabs)
        #expect(path.latest == start)
        path.append(BrushSample(paintEvent(10, 0)), into: &dabs)
        #expect(path.latest.position.x == 8.5)
        path.append(BrushSample(paintEvent(10, 10)), into: &dabs)
        #expect(dabs.contains { $0.position.y < 0 && $0.position.x > 0 })
    }

    @Test func flowBuildsWithinOpacityCap() throws {
        let ctx = MockToolContext()
        ctx.options.paint.brush = BrushSettings(diameter: 20, hardness: 1, spacing: 0.05)
        ctx.options.paint.brush.opacity = 0.5
        ctx.options.paint.brush.flow = 0.5
        ctx.options.paint.brush.smoothing = 0
        let tool = try #require(PaintTools.make(.brush))
        tool.mouseDown(paintEvent(20.5, 20.5), ctx)
        #expect(ctx.pixel(20, 20).w == 0.25)
        tool.mouseDragged(paintEvent(24.5, 20.5), ctx)
        tool.mouseDragged(paintEvent(28.5, 20.5), ctx)
        #expect(abs(ctx.pixel(20, 20).w - 0.484375) < 0.001)
        tool.mouseUp(paintEvent(28.5, 20.5), ctx)
        #expect(ctx.pixel(20, 20).w > 0.49)
        #expect(ctx.pixel(20, 20).w <= 0.5)
        #expect(ctx.actions == ["Brush Tool"])
        #expect(ctx.dirty.count == 3)
        click(tool, paintEvent(20.5, 20.5), ctx)
        #expect(ctx.pixel(20, 20).w > 0.5)
    }

    @Test func selectionClipsEvenRepeatedDabsOnAnOffsetLayer() throws {
        let size = IntSize(width: 270, height: 32)
        let layer = Layer.pixels("Offset", buffer: PixelBuffer(width: 30, height: 30),
                                 at: IntPoint(x: 3, y: 1))
        var doc = Document(size: size, layers: [layer])
        var mask = GrayBuffer(size: size)
        mask[258, 15] = 128
        mask[259, 15] = 255
        doc.selection = Selection(mask: mask)
        let ctx = MockToolContext(doc)
        let tool = try #require(PaintTools.make(.brush))
        click(tool, paintEvent(258.5, 15.5), ctx)
        #expect(abs(ctx.pixel(258, 15).w - 128 / 255) < 0.001)
        #expect(ctx.pixel(259, 15).w == 1)
        #expect(ctx.pixel(257, 15).w == 0)
        #expect(ctx.dirty.first == IntRect(x: 258, y: 15, width: 2, height: 1))
    }

    @Test func transparencyLockAndBlendUseOriginalColor() throws {
        let ctx = MockToolContext(width: 80, background: RGBA(white: 0.5, a: 0.25))
        let layer = try #require(ctx.document.activeLayerID)
        ctx.document.updateLayer(layer) { $0.locks = .transparency }
        ctx.foregroundColor = RGBA(white: 0.5)
        ctx.options.paint.brush.blendMode = .multiply
        ctx.options.paint.brush.diameter = 20
        let tool = try #require(PaintTools.make(.brush))
        tool.mouseDown(paintEvent(5.5, 10.5), ctx)
        tool.mouseDragged(paintEvent(12.5, 10.5), ctx)
        tool.mouseUp(paintEvent(17.5, 10.5), ctx)
        #expect(ctx.pixel(5, 10).w == 0.25)
        #expect(ctx.color(5, 10).r == 0.25)
    }

    @Test func eraserModesAndTransparencyLock() throws {
        let eraser = try #require(PaintTools.make(.eraser))
        let ctx = MockToolContext(background: .black)
        ctx.options.paint.eraser.diameter = 8
        click(eraser, paintEvent(10.5, 10.5), ctx)
        #expect(ctx.pixel(10, 10).w == 0)
        #expect(ctx.pixel(0, 0).w == 1)
        ctx.options.paint.eraserMode = .pencil
        ctx.options.paint.eraser.diameter = 1
        click(eraser, paintEvent(20.01, 20.99), ctx)
        #expect(ctx.pixel(20, 20).w == 0)
        #expect(ctx.pixel(20, 21).w == 1)
        ctx.options.paint.eraserMode = .block
        ctx.options.paint.eraser.diameter = 7
        click(eraser, paintEvent(30.5, 30.5), ctx)
        #expect(ctx.pixel(33, 33).w == 0)
        let layer = try #require(ctx.document.activeLayerID)
        ctx.document.updateLayer(layer) { $0.locks = .transparency }
        ctx.backgroundColor = paintBlue
        click(eraser, paintEvent(20.5, 20.5), ctx)
        #expect(ctx.pixel(20, 20).w == 0)
        #expect(ctx.color(21, 20) == paintBlue)
    }

    @Test func pencilAndShiftLine() throws {
        let ctx = MockToolContext()
        let tool = try #require(PaintTools.make(.pencil))
        click(tool, paintEvent(4.1, 6.9), ctx)
        click(tool, paintEvent(30.9, 6.95, .shift), ctx)
        for x in 4...30 { #expect(ctx.pixel(x, 6).w == 1) }
        #expect(ctx.pixel(4, 7).w == 0)
        #expect(ctx.pixel(31, 6).w == 0)
        #expect(ctx.actions == ["Pencil Tool", "Pencil Tool"])
    }

    @Test func maskLumaRevisionOriginAndPixelFallback() throws {
        let size = IntSize(width: 32, height: 32)
        var layer = Layer.pixels("Masked")
        let mask = LayerMask(size: size, origin: IntPoint(x: 2, y: 2))
        layer.mask = mask
        let ctx = MockToolContext(Document(size: size, layers: [layer]))
        ctx.paintTarget = .mask
        ctx.foregroundColor = paintRed
        let pencil = try #require(PaintTools.make(.pencil))
        click(pencil, paintEvent(0.5, 0.5), ctx)
        let painted = try #require(ctx.document.activeLayer?.mask)
        #expect(painted.value(atDocument: IntPoint(x: 0, y: 0)) == 76)
        #expect(painted.value(atDocument: IntPoint(x: 5, y: 5)) == 255)
        #expect(painted.revision > mask.revision)
        #expect(ctx.pixel(0, 0).w == 0)
        ctx.document.updateLayer(layer.id) { $0.mask = nil }
        click(pencil, paintEvent(0.5, 0.5), ctx)
        #expect(ctx.color(0, 0) == paintRed)
    }

    @Test func hiddenAndLockedLayersRefuseAndEscapeReverts() throws {
        let ctx = MockToolContext()
        let tool = try #require(PaintTools.make(.brush))
        let index = try #require(ctx.document.activeLayerID)
        ctx.document.updateLayer(index) { $0.locks = .pixels }
        click(tool, paintEvent(12.5, 12.5), ctx)
        ctx.document.updateLayer(index) { $0.locks = []; $0.isVisible = false }
        click(tool, paintEvent(12.5, 12.5), ctx)
        ctx.document.updateLayer(index) { $0.isVisible = true; $0.content = .solidColor(.white) }
        click(tool, paintEvent(12.5, 12.5), ctx)
        ctx.document = ctx.committedDocument
        tool.mouseDown(paintEvent(12.5, 12.5), ctx)
        #expect(ctx.pixel(12, 12).w == 1)
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        tool.mouseUp(paintEvent(12.5, 12.5), ctx)
        #expect(ctx.pixel(12, 12).w == 0)
        #expect(ctx.actions.isEmpty)
        #expect(ctx.messages.count == 3)
        #expect(ctx.dirty.allSatisfy { $0 != nil })
        #expect(!tool.hasPendingState)
    }

    @Test func pressureEllipseAndBrushOutline() throws {
        let ctx = MockToolContext()
        ctx.options.paint.brush = BrushSettings(diameter: 20, hardness: 1)
        ctx.options.paint.brush.angle = 90
        ctx.options.paint.brush.roundness = 0.25
        ctx.options.paint.brush.pressureControlsOpacity = true
        let tool = try #require(PaintTools.make(.brush))
        let event = paintEvent(24.5, 24.5, pressure: 0.5, tablet: true)
        tool.mouseMoved(event, ctx)
        #expect(tool.cursor(ctx) == .brush(diameter: 20))
        let item = try #require(tool.overlay(ctx).first)
        if case .brushOutline(let center, let diameter) = item {
            #expect(center == event.location)
            #expect(diameter == 10)
        } else { Issue.record("Expected brush outline") }
        click(tool, event, ctx)
        #expect(ctx.pixel(24, 24).w == 0.5)
        #expect(ctx.pixel(24, 27).w > 0)
        #expect(ctx.pixel(27, 24).w == 0)
        #expect(ctx.pixel(24, 30).w == 0)
        click(tool, paintEvent(48.5, 24.5, pressure: 0.3), ctx)
        #expect(ctx.pixel(48, 24).w == 1)
    }

    @Test func onePixelBrushAntialiasesFractionalPosition() throws {
        let ctx = MockToolContext()
        ctx.options.paint.brush = BrushSettings(diameter: 1, hardness: 1)
        let brush = try #require(PaintTools.make(.brush))
        click(brush, paintEvent(10, 10.5), ctx)
        #expect(ctx.pixel(9, 10).w == ctx.pixel(10, 10).w)
        #expect(ctx.pixel(10, 10).w > 0.25 && ctx.pixel(10, 10).w < 0.5)
        #expect(ctx.pixel(11, 10).w == 0)
    }

    @Test func brushThroughput300PixelSoftTip() {
        let ctx = MockToolContext(width: 4000, height: 3000, background: .white)
        ctx.mirrorsRenderer = true
        ctx.foregroundColor = paintBlue
        ctx.options.paint.brush = BrushSettings(diameter: 300, hardness: 0, spacing: 0.1)
        ctx.options.paint.brush.flow = 0.2
        ctx.options.paint.brush.smoothing = 0
        // This loop exercises rasterization against a retained render snapshot per dab.
        let tool = BrushTool(id: .brush, rasterization: .synchronous)
        let clock = ContinuousClock()
        var samples: [Double] = []
        let dabs = 101
        for y in [400.5, 800.5, 1200.5] {
            let started = clock.now
            tool.mouseDown(paintEvent(300.5, y, tablet: true), ctx)
            for i in 1..<dabs {
                tool.mouseDragged(paintEvent(300.5 + Double(i * 30), y, tablet: true), ctx)
            }
            tool.mouseUp(paintEvent(3300.5, y, tablet: true), ctx)
            let parts = started.duration(to: clock.now).components
            let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            samples.append(Double(dabs) / seconds)
        }
        let rates = samples.map { Int($0.rounded()) }
        print("300 px soft brush on 4000×3000, 101 dabs × 3: \(rates) dabs/s, median \(rates.sorted()[1]) dabs/s")
        #expect(ctx.actions.count == 3)
        #expect(ctx.dirty.count == dabs * 3)
        #expect(ctx.color(2000, 1200).r < 0.65)
        #expect(ctx.color(2000, 2000) == .white)
    }
}
