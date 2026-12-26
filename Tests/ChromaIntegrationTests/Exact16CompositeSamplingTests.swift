import ChromaCore
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16CompositeSamplingTests {
    @Test func averagesAssociatedCompositeAndRestoresSwatchOnEscape() async throws {
        let size = IntSize(width: 1500, height: 800)
        let point = IntPoint.zero
        let event = ToolEvent(location: CGPoint(x: 0.5, y: 0.5))
        let marker = ColorSampler(at: event.location)
        let lower = SIMD4<UInt16>(63721, 13069, 29779, 32951)
        let upper = SIMD4<UInt16>(27293, 60317, 1339, 3)
        let hidden = SIMD4<UInt16>(60989, 3601, 51111, 0)
        let square = IntRect(x: 0, y: 0, width: 2, height: 2)
        var bottom = RasterContent(format: .rgba16u)
        var top = RasterContent(format: .rgba16u)
        bottom.editExact16(in: square) { _, _ in lower }
        top.editExact16(in: square) { p, _ in p == point ? upper : hidden }
        let under = Layer(name: "Lower", content: .pixels(bottom))
        let over = Layer(name: "Upper", content: .pixels(top))
        var doc = Document(size: size, pixelFormat: .rgba16f, layers: [under, over])
        doc.setActiveLayer(over.id)
        doc.colorSamplers = [marker]
        let session = EditorSession(document: doc, name: "Composite sample", app: AppModel())
        session.options.paint.eyedropperSampleAllLayers = true
        session.options.paint.eyedropperSampleSize = 3
        let oldSwatch = session.foregroundColor
        let tool = session.tool(for: .eyedropper)
        tool.mouseDown(event, session)
        tool.resolvePendingPaint(session, includeInProgress: false)

        func associated(_ words: SIMD4<UInt16>) -> SIMD4<Double> {
            let c = SIMD4<Double>(words) / 65535
            return SIMD4(c.x * c.w, c.y * c.w, c.z * c.w, c.w)
        }
        let a = associated(lower), b = associated(upper)
        let mean = (a * 3 + b + a * (1 - b.w)) / 4
        let expected = SIMD4(mean.x / mean.w, mean.y / mean.w, mean.z / mean.w, mean.w) * 65535
        for channel in 0..<4 {
            #expect(abs(Double(session.foregroundColor.simd[channel]) * 65535 - expected[channel]) < 1)
        }
        #expect(tool.keyDown(.escape, modifiers: [], session))
        #expect(session.foregroundColor == oldSwatch)

        let readings = ColorSamplerReadings.for(session)
        readings.refresh(session)
        await readings.settle()
        let values = try #require(readings.readings[marker.id]?.channels.map(\.value))
        #expect(values == (0..<4).map { "\(Int(expected[$0].rounded()))" })
        session.options.paint.eyedropperSampleAllLayers = false
        readings.refresh(session)
        await readings.settle()
        let straight = (SIMD4<Double>(upper) + SIMD4<Double>(hidden) * 3) / 4
        #expect(readings.readings[marker.id]?.channels.map(\.value) == (0..<4).map { "\(Int(straight[$0].rounded()))" })
        let coord = TileCoord(x: 0, y: 0)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.storage === top.surface.tiles[coord]?.storage)
        #expect(session.document.activeLayer?.raster?.surface.tiles[coord]?.version == top.surface.tiles[coord]?.version)
    }

    @Test func samplesAfterReleasedBrushAndDoesNotAddHistory() throws {
        let size = IntSize(width: 1500, height: 800)
        let layer = Layer.pixels("Exact", format: .rgba16u)
        let doc = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
        let session = EditorSession(document: doc, name: "Released brush", app: AppModel())
        var brush = BrushSettings()
        brush.diameter = 16
        brush.hardness = 1
        brush.flow = 1
        brush.opacity = 1
        brush.pressureControlsOpacity = false
        brush.pressureControlsSize = false
        session.options.paint.brush = brush
        session.options.paint.eyedropperSampleAllLayers = true
        let words = SIMD4<UInt16>(61339, 12551, 38031, 65535)
        session.foregroundColor = RGBA(SIMD4<Float>(words) / 65535)
        session.setActiveTool(.brush)
        let event = ToolEvent(location: CGPoint(x: 19.5, y: 21.5))
        let paint = session.activeTool
        paint.mouseDown(event, session)
        paint.mouseUp(event, session)
        try #require(paint.hasPendingState)
        session.foregroundColor = .black
        let sample = session.tool(for: .eyedropper)
        sample.mouseDown(event, session)
        sample.mouseUp(event, session)
        sample.resolvePendingPaint(session, includeInProgress: false)
        #expect(!paint.hasPendingState)
        #expect(session.history.entries.count == 2)
        for channel in 0..<4 {
            #expect(abs(Double(session.foregroundColor.simd[channel]) * 65535 - Double(words[channel])) < 1)
        }
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: event.pixel) == .zero)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: event.pixel) == words)
    }
}
