import ChromaCore
import ChromaTools
import ChromaUI
import CoreGraphics
import Testing

@MainActor
@Suite struct BrushWorkflowTests {
    @Test func immediateUndoAfterWorkerStrokeKeepsRedo() throws {
        let doc = Document(size: IntSize(width: 490, height: 300), background: nil)
        let app = AppModel()
        app.toolOptions.paint.brush.diameter = 320
        app.toolOptions.paint.brush.hardness = 1
        let session = EditorSession(document: doc, name: "Brush Undo", app: app)
        session.selectTool(.brush)
        let brush = session.activeTool
        brush.mouseDown(ToolEvent(location: CGPoint(x: 220, y: 140)), session)
        brush.mouseDragged(ToolEvent(location: CGPoint(x: 225, y: 155)), session)
        brush.mouseUp(ToolEvent(location: CGPoint(x: 275, y: 165)), session)
        let p = IntPoint(x: 225, y: 145)
        session.undo()
        #expect(session.history.entries.count == 2)
        #expect(!brush.hasPendingState)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: p).w == 0)
        session.redo()
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: p).w == 1)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func bucketAndGradientRemainSeparateUndoSteps(_ format: PixelFormat) throws {
        let size = IntSize(width: 360, height: 240)
        let doc = Document(size: size, pixelFormat: format, background: nil)
        let app = AppModel()
        let session = EditorSession(document: doc, name: "Area Paint", app: app)
        let bucket = session.tool(for: .paintBucket)
        let gradient = session.tool(for: .gradient)
        let point = IntPoint(x: 12, y: 16)
        let start = ToolEvent(location: CGPoint(x: 12.5, y: 16.5))
        let end = ToolEvent(location: CGPoint(x: 220.5, y: 16.5))

        session.selectTool(.paintBucket)
        session.foregroundColor = .black
        bucket.mouseDown(start, session)
        session.selectTool(.gradient)
        #expect(session.history.current.name == "Paint Bucket Tool")
        session.foregroundColor = .white
        session.backgroundColor = .black
        app.toolOptions.paint.gradientDither = false
        gradient.mouseDown(start, session)
        gradient.mouseDragged(end, session)
        gradient.mouseUp(end, session)
        gradient.resolvePendingPaint(session, includeInProgress: false)
        #expect(session.history.current.name == "Gradient Tool")
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == RGBA.white.premultiplied)

        session.undo()
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == RGBA.black.premultiplied)
        session.undo()
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == .zero)
        session.redo()
        session.redo()
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: point) == RGBA.white.premultiplied)
    }
}
