import ChromaCore
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

/// A Move click that doesn't move the pointer leaves the layer where it is, even when the layer sits within
/// snapping distance of a target (here the canvas center).
@MainActor
@Suite(.serialized) struct MoveClickTests {
    @Test func clickWithoutMovementNeverSnapsOrRecordsAMove() {
        let app = AppModel()
        app.openWindow = nil
        app.activeToolID = .move
        let layer = Layer.pixels("Square", buffer: PixelBuffer(width: 40, height: 40, fill: RGBA(r: 1, g: 0, b: 0)),
                                 at: IntPoint(x: 78, y: 78))
        var document = Document(size: IntSize(width: 200, height: 200), background: .white)
        document.insert(layer, above: document.layers[0].id)
        document.setActiveLayer(layer.id)
        let s = EditorSession(document: document, name: "Move Click", app: app)
        s.viewport = Viewport(zoom: 1)
        let before = s.document.layer(layer.id)?.raster?.contentBounds()
        let e = ToolEvent(location: CGPoint(x: 98.5, y: 98.5))
        s.activeTool.mouseDown(e, s)
        s.activeTool.mouseUp(e, s)
        #expect(s.document.layer(layer.id)?.raster?.contentBounds() == before)
        #expect(!s.history.canUndo)
    }
}
