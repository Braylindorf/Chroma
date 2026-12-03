import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor
@Suite struct LayerAlignmentWorkflowTests {
    private let size = IntSize(width: 140, height: 100)

    private func session(_ document: Document) -> EditorSession {
        let app = AppModel()
        app.openWindow = nil
        let session = EditorSession(document: document, name: "Alignment", app: app)
        session.setActiveTool(.move)
        return session
    }

    private func pixels(at origin: IntPoint, side: Int = 10) -> Layer {
        Layer.pixels("Pixels", buffer: PixelBuffer(width: side, height: side, fill: .black), at: origin)
    }

    nonisolated static let operations = LayerAlignment.Anchor.allCases.flatMap { anchor in
        [LayerAlignment.Operation.align(anchor), .distribute(anchor)]
    } + [.spacing(.horizontal), .spacing(.vertical)]

    @Test(arguments: operations)
    func eachCommandRecordsOneStepAndUndoRestoresEveryLayer(_ operation: LayerAlignment.Operation) {
        var a = pixels(at: IntPoint(x: 15, y: 20))
        a.mask = LayerMask(size: size)
        var b = pixels(at: IntPoint(x: 45, y: 50), side: 15)
        b.mask = LayerMask(size: size)
        b.mask?.isLinked = false
        let c = pixels(at: IntPoint(x: 81, y: 64), side: 12)
        let unchanged = pixels(at: IntPoint(x: 118, y: 90), side: 3)
        var doc = Document(size: size, layers: [a, b, c, unchanged])
        doc.selectedLayerIDs = [a.id, b.id, c.id]
        doc.selection = Selection(rect: IntRect(x: 30, y: 19, width: 41, height: 42), canvas: size)

        let s = session(doc)
        s.options.selection.alignTo = .canvas
        let before = s.history.entries.count
        #expect(s.layerAlignmentReason(operation) == nil)
        s.alignLayers(operation)
        #expect(s.history.entries.count == before + 1)
        #expect(s.history.current.name == operation.title)
        #expect(s.document.selection == doc.selection)
        let newOrigin = s.document.layer(a.id)?.raster?.offset
        #expect(newOrigin != a.raster?.offset)
        #expect(s.document.layer(a.id)?.mask?.origin == newOrigin.map { $0 - IntPoint(x: 15, y: 20) })
        #expect(s.document.layer(b.id)?.mask?.origin == b.mask?.origin)
        #expect(s.document.layer(unchanged.id)?.raster?.offset == unchanged.raster?.offset)
        s.undo()
        for layer in doc.layers {
            #expect(s.document.layer(layer.id)?.raster?.offset == layer.raster?.offset)
            #expect(s.document.layer(layer.id)?.raster?.surface.storageRevision == layer.raster?.surface.storageRevision)
            #expect(s.document.layer(layer.id)?.mask?.origin == layer.mask?.origin)
        }
        #expect(s.document.selection == doc.selection)
    }

    @Test func pendingMoveCommitsBeforeAlignmentMeasuresBounds() {
        let layer = pixels(at: IntPoint(x: 20, y: 30))
        let s = session(Document(size: size, layers: [layer]))
        s.options.selection.alignTo = .canvas
        let tool = s.activeTool
        tool.mouseDown(ToolEvent(location: CGPoint(x: 25, y: 35)), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 34, y: 38), modifiers: .control), s)
        #expect(tool.hasPendingState)
        #expect(s.history.entries.count == 1)
        s.alignLayers(.align(.left))
        #expect(!tool.hasPendingState)
        #expect(s.history.entries.count == 3)
        #expect(s.history.current.name == "Align Left Edges")
        #expect(s.document.layer(layer.id)?.raster?.offset == IntPoint(x: 0, y: 33))
        s.undo()
        #expect(s.document.layer(layer.id)?.raster?.offset == IntPoint(x: 29, y: 33))
        s.undo()
        #expect(s.document.layer(layer.id)?.raster?.offset == layer.raster?.offset)
    }

    @Test func groupMovesEditableGeometryWithinItsArtboardAndUndoRestoresIt() throws {
        let shape = ShapeContent(kind: .rectangle(cornerRadius: 0),
                                 rect: CGRect(x: 35, y: 32, width: 15, height: 10), stroke: .black, strokeWidth: 4)
        let text = TextContent(string: "Type", fontSize: 13, origin: CGPoint(x: 55, y: 30))
        let space = Document(size: size).colorSpace
        let shapeLayer = Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space)))
        let textLayer = Layer(name: "Text", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space)))
        let group = Layer.group("Geometry", children: [shapeLayer, textLayer])
        let board = Layer.artboard("Board", Artboard(rect: IntRect(x: 10, y: 9, width: 120, height: 80)), children: [group])
        var doc = Document(size: size, layers: [board])
        doc.setActiveLayer(group.id)
        let s = session(doc)
        s.options.selection.alignTo = .canvas
        s.alignLayers(.align(.left))
        let moved = try #require(s.document.layer(group.id)?.children)
        guard case .shape(let movedShape, _) = moved[0].content, case .text(let movedText, _) = moved[1].content else {
            Issue.record("The translated group lost editable vector content.")
            return
        }
        #expect(ShapeRenderer.inkBounds(of: movedShape)?.minX == 10)
        #expect(movedText.origin == CGPoint(x: 32, y: 30))
        #expect(s.document.layer(board.id)?.artboard == board.artboard)
        #expect(s.history.entries.count == 2)
        s.undo()
        let restored = try #require(s.document.layer(group.id)?.children)
        guard case .shape(let restoredShape, _) = restored[0].content, case .text(let restoredText, _) = restored[1].content else {
            Issue.record("Undo lost editable vector content.")
            return
        }
        #expect(restoredShape == shape)
        #expect(restoredText == text)
    }

    @Test func disabledAndNoOpDispatchDoNotCommit() {
        var layer = pixels(at: .zero)
        layer.locks = .position
        let s = session(Document(size: size, layers: [layer]))
        s.options.selection.alignTo = .canvas
        let align = LayerAlignment.Operation.align(.left)
        #expect(s.layerAlignmentReason(align)?.contains("locked") == true)
        s.alignLayers(align)
        #expect(s.statusMessage == s.layerAlignmentReason(align))
        #expect(s.history.entries.count == 1)

        s.perform("Unlock") { doc in doc.updateLayer(layer.id) { $0.locks = [] } }
        #expect(s.layerAlignmentReason(align) == nil)
        s.alignLayers(align)
        #expect(s.statusMessage == "No unlocked layers need to move.")
        #expect(s.history.entries.count == 2)
        #expect(s.layerAlignmentReason(.spacing(.horizontal)) != nil)
    }

    @Test func nativeCMYKRefusesAlignmentInAvailabilityAndDispatch() throws {
        let layer = pixels(at: IntPoint(x: 20, y: 20))
        let rgb = Document(size: size, layers: [layer])
        let inks = try rgb.convertedInks(profile: CMYKProfile.generic(), format: .cmyk8)
        let s = session(inks)
        s.options.selection.alignTo = .canvas
        let operation = LayerAlignment.Operation.align(.left)
        let reason = s.layerAlignmentReason(operation)
        #expect(reason?.contains("native CMYK") == true)
        s.alignLayers(operation)
        #expect(s.statusMessage == reason)
        #expect(s.history.entries.count == 1)
        #expect(s.document.activeLayer?.inkRaster?.offset == inks.activeLayer?.inkRaster?.offset)
    }
}
