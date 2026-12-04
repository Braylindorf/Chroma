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

    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo),
                      (.grayscale, .sixteen), (.lab, .sixteen)])
    func sharedPlacementKeepsRasterStorage(mode: ColorMode, depth: BitDepth) throws {
        let format = mode.pixelFormat(for: depth)
        let layer = Layer.pixels("Pixels", buffer: PixelBuffer(width: 10, height: 10, fill: .black),
                                 at: IntPoint(x: 20, y: 30), format: format)
        var doc = Document(size: size, pixelFormat: format, layers: [layer])
        doc.colorMode = mode
        let s = session(doc)
        s.options.selection.alignTo = .canvas
        #expect(s.activeTool.keyDown(.right, modifiers: [], s))
        #expect(s.document.activeLayer?.raster?.offset == IntPoint(x: 21, y: 30))
        s.alignLayers(.align(.top))
        #expect(s.document.activeLayer?.raster?.offset == IntPoint(x: 21, y: 0))
        #expect(s.document.activeLayer?.raster?.surface.storageRevision == layer.raster?.surface.storageRevision)
        s.undo()
        #expect(s.document.activeLayer?.raster?.offset == IntPoint(x: 21, y: 30))
        s.undo()
        #expect(s.document.activeLayer?.raster?.offset == IntPoint(x: 20, y: 30))
    }

    @Test(arguments: CMYKFormat.allCases, operations)
    func nativeCMYKCommandsTranslateGroupsAndShareEveryPlate(format: CMYKFormat, operation: LayerAlignment.Operation) throws {
        func inks(_ origin: IntPoint, side: Int) -> Layer {
            var raster = CMYKRaster(format: format, at: origin)
            raster.fill(IntRect(x: origin.x, y: origin.y, width: side, height: side),
                        with: CMYKSample(ink: [17, 58, 222, format.maximum], alpha: format.maximum - 1))
            return Layer(name: "Plates", content: .inks(raster))
        }
        var a = inks(IntPoint(x: 15, y: 20), side: 10)
        a.mask = LayerMask(size: size)
        let b = inks(IntPoint(x: 45, y: 50), side: 15)
        let c = inks(IntPoint(x: 81, y: 64), side: 12)
        let group = Layer.group("Inks", children: [a])
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        doc.layers = [group, b, c]
        doc.setActiveLayer(group.id)
        doc.selectedLayerIDs = [group.id, b.id, c.id]
        doc.selection = Selection(rect: IntRect(x: 4, y: 7, width: 129, height: 80), canvas: size)
        let s = session(doc)
        for reference in [AlignReference.canvas, .selection] {
            s.options.selection.alignTo = reference
            #expect(s.layerAlignmentReason(operation) == nil)
            s.alignLayers(operation)
            try #require(s.history.entries.count == 2)
            #expect(s.document.selection == doc.selection)
            #expect(s.document.layer(a.id)?.inkRaster?.offset != a.inkRaster?.offset)
            for original in [a, b, c] {
                let expected = try #require(original.inkRaster)
                let actual = try #require(s.document.layer(original.id)?.inkRaster)
                #expect(actual.revision == expected.revision)
                for (coord, tile) in expected.tiles {
                    #expect(actual.tiles[coord]?.storage === tile.storage)
                }
            }
            let placed = s.document.layer(a.id)?.inkRaster?.offset
            #expect(s.document.layer(a.id)?.mask?.origin == placed.map { $0 - IntPoint(x: 15, y: 20) })
            s.undo()
            #expect(s.document.layer(a.id)?.inkRaster?.offset == a.inkRaster?.offset)
            s.redo()
            #expect(s.document.layer(a.id)?.inkRaster?.offset == placed)
            s.undo()
        }
    }
    @Test(arguments: CMYKFormat.allCases)
    func nativeCMYKAlignmentUsesTheSelectedLayersAlphaUnion(format: CMYKFormat) throws {
        var first = CMYKRaster(format: format, at: IntPoint(x: 60, y: 40))
        first.fill(IntRect(x: 60, y: 40, width: 5, height: 5), with: .paper(format))
        first.edit(IntRect(x: 5, y: 5, width: 1, height: 1)) { _, _ in
            CMYKSample(ink: [5, 11, 17, format.maximum], alpha: 0)
        }
        var second = CMYKRaster(format: format, at: IntPoint(x: 80, y: 50))
        second.fill(IntRect(x: 80, y: 50, width: 10, height: 10), with: .black(format))
        var doc = Document(size: size, inkFormat: format, profile: try .generic())
        let a = Layer(name: "Paper", content: .inks(first))
        let b = Layer(name: "Black", content: .inks(second))
        doc.layers = [a, b]
        doc.setActiveLayer(a.id)
        doc.selectedLayerIDs = [a.id, b.id]
        let s = session(doc)
        s.options.selection.alignTo = .selection
        s.alignLayers(.align(.left))
        #expect(s.document.layer(a.id)?.inkRaster?.offset == first.offset)
        #expect(s.document.layer(b.id)?.inkRaster?.offset == IntPoint(x: 60, y: 50))
        // A layer whose ink is all hidden has no edge to align.
        var hidden = CMYKRaster(format: format)
        hidden.fill(IntRect(x: 4, y: 4, width: 2, height: 2), with: CMYKSample(ink: [1, 1, 1, 1], alpha: 0))
        #expect(s.layerAlignmentReason(.align(.left)) == nil)
        s.perform("Hide the ink") { $0.updateLayer(b.id) { $0.content = .inks(hidden) } }
        #expect(s.layerAlignmentReason(.align(.left)) != nil)
    }

}
