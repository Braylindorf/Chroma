import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor
@Suite struct BrushTailTests {
    private let start = ToolEvent(location: CGPoint(x: 16.5, y: 16.5))
    private let turn = ToolEvent(location: CGPoint(x: 80.5, y: 16.5))
    private let end = ToolEvent(location: CGPoint(x: 80.5, y: 80.5))
    private let region = IntRect(x: 0, y: 0, width: 100, height: 100)

    private func session(_ side: Int) -> EditorSession {
        let app = AppModel()
        app.toolOptions.paint.brush = BrushSettings(diameter: 12, hardness: 0.6)
        app.toolOptions.paint.brush.smoothing = 0
        app.toolOptions.paint.brush.flow = 0.34
        let document = Document(size: IntSize(width: side, height: side), background: nil)
        let session = EditorSession(document: document, name: "Brush tail", app: app)
        session.selectTool(.brush)
        return session
    }

    // A small canvas draws synchronously. The larger one uses the serial brush worker.
    @Test(arguments: [128, 1024])
    func heldDragReachesPointerWithoutChangingTheStroke(_ side: Int) async throws {
        let s = session(side), brush = s.activeTool
        let point = IntPoint(x: 79, y: 16)
        var displayed: RasterContent?
        s.onInvalidate = { [weak s] rect in
            if rect?.contains(point) != false { displayed = s?.canvasDocument.activeLayer?.raster }
        }
        defer { s.onInvalidate = nil }
        brush.mouseDown(start, s)
        brush.mouseDragged(turn, s)
        try #require(await eventually(within: 2) {
            (displayed?.pixel(atDocument: point).w ?? 0) > 0
        })
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: point).w == 0)
        #expect(s.history.entries.count == 1)

        let reference = session(side)
        reference.activeTool.mouseDown(start, reference)
        reference.activeTool.mouseDragged(turn, reference)
        reference.activeTool.mouseUp(turn, reference)
        reference.endPendingToolEdits()
        #expect(displayed?.read(documentRect: region) == reference.document.activeLayer?.raster?.read(documentRect: region))

        let uninterrupted = session(side)
        uninterrupted.activeTool.mouseDown(start, uninterrupted)
        uninterrupted.activeTool.mouseDragged(turn, uninterrupted)
        for current in [s, uninterrupted] {
            current.activeTool.mouseDragged(end, current)
            current.activeTool.mouseUp(end, current)
            current.endPendingToolEdits()
        }
        let expected = uninterrupted.document.activeLayer?.raster?.read(documentRect: region)
        #expect(s.document.activeLayer?.raster?.read(documentRect: region) == expected)
        #expect(displayed?.read(documentRect: region) == expected)
        #expect(s.history.entries.count == 2)
        s.undo()
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: point).w == 0)
        s.redo()
        #expect(s.document.activeLayer?.raster?.read(documentRect: region) == expected)
    }

    @Test(arguments: [128, 1024])
    func pauseWithPressureAndTiltUsesTheSameCoverageAsRelease(_ side: Int) async throws {
        let s = session(side), reference = session(side)
        let first = ToolEvent(location: turn.location, pressure: 0.8, tilt: CGPoint(x: 0.6, y: 0),
                              timestamp: 4, isTablet: true)
        let back = ToolEvent(location: CGPoint(x: 31, y: 19), pressure: 0.55, tilt: CGPoint(x: 0, y: 0.4),
                             timestamp: 5, isTablet: true)
        var preview: RasterContent?
        s.onInvalidate = { [weak s] _ in
            guard let s, s.canvasPaintTimestamp == back.timestamp,
                  s.canvasDocument.activeLayer?.raster?.read(documentRect: region)
                    != s.document.activeLayer?.raster?.read(documentRect: region) else { return }
            preview = s.canvasDocument.activeLayer?.raster
        }
        defer { s.onInvalidate = nil }
        for current in [s, reference] {
            current.options.paint.brush.smoothing = 0.1
            current.options.paint.brush.tiltControlsRoundness = true
            current.activeTool.mouseDown(start, current)
            current.activeTool.mouseDragged(first, current)
            current.activeTool.mouseDragged(back, current)
        }
        reference.activeTool.mouseUp(back, reference)
        reference.endPendingToolEdits()
        try #require(await eventually(within: 2) { preview != nil })
        let expected = reference.document.activeLayer?.raster?.read(documentRect: region)
        #expect(preview?.read(documentRect: region) == expected)
        #expect(s.canvasPaintTimestamp == nil)
        s.activeTool.mouseUp(back, s)
        s.endPendingToolEdits()
        #expect(s.document.activeLayer?.raster?.read(documentRect: region) == expected)
    }

    @Test(arguments: [128, 1024])
    func escapeClearsHeldDrag(_ side: Int) async throws {
        let s = session(side), brush = s.activeTool
        let point = IntPoint(x: 79, y: 16)
        var displayed: Float = 0
        s.onInvalidate = { [weak s] rect in
            if rect?.contains(point) != false {
                displayed = s?.canvasDocument.activeLayer?.raster?.pixel(atDocument: point).w ?? 0
            }
        }
        defer { s.onInvalidate = nil }
        brush.mouseDown(start, s)
        brush.mouseDragged(turn, s)
        try #require(await eventually(within: 2) { displayed > 0 })
        brush.cancelPending(s)
        #expect(displayed == 0)
        #expect(s.history.entries.count == 1)
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: start.pixel).w == 0)
    }
}
