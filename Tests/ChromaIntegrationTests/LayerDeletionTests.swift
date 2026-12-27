import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor
@Suite(.serialized) struct LayerDeletionTests {
    private let size = IntSize(width: 64, height: 64)
    private let reason = "A document needs at least one layer."

    private func session(_ document: Document) -> EditorSession {
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("layer-deletion")), files: [])
        return EditorSession(document: document, name: "Layer deletion", app: app)
    }

    private func document(_ mode: ColorMode) throws -> Document {
        if mode == .cmyk {
            return Document(size: size, inkFormat: .cmyk8, profile: try .generic(), background: .black(.cmyk8))
        }
        return Document(size: size, background: .black)
    }

    private func deleteKey() throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: 0, context: nil, characters: "\u{7F}",
                                     charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51))
    }

    private func deleteItem(_ id: LayerID, in session: EditorSession) throws -> (NSMenu, NSMenuItem) {
        let row = try #require(session.layerRows.row(id))
        let menu = LayerMenus.layer(row, session: session, rename: {})
        return (menu, try #require(menu.item(withTitle: "Delete Layer")))
    }

    private func expectRefusal(_ session: EditorSession, _ action: () throws -> Void) rethrows {
        let roots = session.document.layers.map(\.id)
        let layers = session.document.allLayers.map(\.id)
        let selection = session.document.selectedLayerIDs
        let active = session.document.activeLayerID
        let history = session.history.entries.map(\.id)
        let index = session.history.currentIndex
        try action()
        #expect(session.document.layers.map(\.id) == roots)
        #expect(session.document.allLayers.map(\.id) == layers)
        #expect(session.document.selectedLayerIDs == selection)
        #expect(session.document.activeLayerID == active)
        #expect(session.history.entries.map(\.id) == history)
        #expect(session.history.currentIndex == index)
        #expect(session.statusMessage == reason)
    }

    @Test(arguments: [ColorMode.rgb, .cmyk])
    func trashActionRefusesLastLayer(_ mode: ColorMode) throws {
        let s = session(try document(mode))
        #expect(s.availability.deleteLayer == reason)
        expectRefusal(s) { s.deleteSelectedLayers() }
    }

    @Test(arguments: [ColorMode.rgb, .cmyk])
    func layersListDeleteRefusesLastLayer(_ mode: ColorMode) throws {
        let s = session(try document(mode))
        let list = LayersListController(session: s)
        let key = try deleteKey()
        expectRefusal(s) { #expect(list.keyDown(key)) }
    }

    @Test(arguments: [ColorMode.rgb, .cmyk])
    func contextMenuDisablesDeleteOfLastLayer(_ mode: ColorMode) throws {
        let s = session(try document(mode))
        let id = try #require(s.document.activeLayerID)
        let (menu, item) = try deleteItem(id, in: s)
        #expect(!item.isEnabled)
        #expect(item.toolTip == reason)
        withExtendedLifetime(menu) {
            expectRefusal(s) { _ = (item.target as? NSObject)?.perform(item.action, with: item) }
        }
    }

    @Test(arguments: [ColorMode.rgb, .cmyk])
    func selectingEveryRootDisablesDeleteButContextMenuUsesItsOwnTarget(_ mode: ColorMode) throws {
        let s = session(try document(mode))
        let first = try #require(s.document.activeLayerID)
        s.newLayer()
        let second = try #require(s.document.activeLayerID)
        s.selectLayer(first, extend: true)
        #expect(s.document.selectedLayerIDs == [first, second])
        #expect(s.availability.deleteLayer == reason)
        expectRefusal(s) { s.deleteSelectedLayers() }

        // A right-click on a selected row speaks for the whole selection.
        let row = try #require(s.layerRows.row(second))
        let both = LayerMenus.layer(row, session: s, rename: {})
        let refused = try #require(both.item(withTitle: "Delete 2 Layers"))
        #expect(!refused.isEnabled)
        #expect(refused.toolTip == reason)

        s.selectLayer(first)
        let (menu, item) = try deleteItem(second, in: s)
        #expect(item.isEnabled)
        #expect(item.toolTip == nil)
        let steps = s.history.entries.count
        s.statusMessage = nil
        _ = NSApplication.shared // Menu items send their action through it.
        menu.performActionForItem(at: menu.index(of: item))
        #expect(s.document.layers.map(\.id) == [first])
        #expect(s.history.entries.count == steps + 1)
        #expect(s.statusMessage == nil)
        s.undo()
        #expect(s.document.layers.map(\.id) == [first, second])
        #expect(s.history.currentIndex == steps - 1)
    }

    @Test(arguments: [false, true])
    func groupOrArtboardCanLoseEveryChildButCannotBeDeletedAsLastRoot(_ artboard: Bool) throws {
        let children = [Layer.pixels("One"), Layer.pixels("Two")]
        let group = artboard ? Layer.artboard("Board", Artboard(rect: IntRect(size: size)), children: children)
                            : Layer.group("Group", children: children)
        let s = session(Document(size: size, layers: [group]))
        let childIDs = Set(children.map(\.id))
        let stale = LayerID()
        #expect(s.availability.deleteLayer == reason)
        expectRefusal(s) { s.deleteLayers([group.id]) }
        expectRefusal(s) { s.deleteLayers(childIDs.union([group.id, stale])) }

        s.selectLayer(children[0].id)
        s.selectLayer(children[1].id, extend: true)
        #expect(s.availability.deleteLayer == nil)
        let steps = s.history.entries.count
        s.statusMessage = nil
        s.deleteLayers([stale])
        #expect(s.history.entries.count == steps)
        #expect(s.statusMessage == nil)
        s.deleteLayers(childIDs.union([stale]))
        #expect(s.document.layers.map(\.id) == [group.id])
        #expect(s.document.layer(group.id)?.children?.count == 0)
        #expect(s.history.entries.count == steps + 1)
        #expect(s.statusMessage == nil)
        s.undo()
        #expect(s.document.layer(group.id)?.children?.map(\.id) == children.map(\.id))
    }

    @Test func refusingContextMenuDeleteOfParentKeepsSelectionAndTransform() throws {
        let child = paintedLayer()
        let group = Layer.group("Group", children: [child])
        let s = session(Document(size: size, layers: [group]))
        s.selectLayer(child.id)
        let move = try beginTransform(s)
        #expect(s.availability.deleteLayer == nil)
        let (menu, item) = try deleteItem(group.id, in: s)
        #expect(!item.isEnabled)
        #expect(item.toolTip == reason)
        withExtendedLifetime(menu) {
            expectRefusal(s) { _ = (item.target as? NSObject)?.perform(item.action, with: item) }
        }
        #expect(move.hasPendingState)
        #expect(s.transformPreview != nil)
    }

    private func paintedLayer() -> Layer {
        Layer.pixels("Paint", buffer: PixelBuffer(width: 16, height: 16, fill: .black), at: IntPoint(x: 8, y: 8))
    }

    private func beginTransform(_ s: EditorSession) throws -> any Tool {
        SelectionTools.beginFreeTransform(s)
        let move = s.tool(for: .move)
        try #require(move.hasPendingState)
        move.mouseDown(ToolEvent(location: CGPoint(x: 24, y: 24)), s)
        move.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 40)), s)
        move.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 40)), s)
        try #require(s.transformPreview != nil)
        return move
    }

    /// A released stroke on a large canvas is still becoming a selection when Delete arrives.
    @Test func deleteKeyClearsAReleasedSelectionBrushStrokeOnTheLastLayer() throws {
        let large = IntSize(width: 300, height: 300)
        let s = session(Document(size: large, background: .white))
        s.setActiveTool(.selectionBrush)
        s.options.selection.selectionBrushDiameter = 80
        s.options.selection.selectionBrushHardness = 1
        let brush = s.activeTool
        brush.mouseDown(ToolEvent(location: CGPoint(x: 100, y: 100)), s)
        brush.mouseUp(ToolEvent(location: CGPoint(x: 100, y: 100)), s)
        try #require(brush.hasPendingState && s.document.selection == nil)
        #expect(s.deleteSelectedPixelsIfPossible())
        #expect(s.document.layers.count == 1)
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 100, y: 100)).w == 0)
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 290, y: 290)).w == 1)
        #expect(s.statusMessage == nil)
    }

    #if DEBUG
    @discardableResult
    private func pressCanvasDelete(_ s: EditorSession) throws -> Bool {
        let canvas = CanvasNSView(session: s)
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        let previous = CanvasNSView.selfTestIgnoresKeyWindow
        CanvasNSView.selfTestIgnoresKeyWindow = true
        defer {
            CanvasNSView.selfTestIgnoresKeyWindow = previous
            window.close()
        }
        let key = try deleteKey()
        return canvas.handleKey(key)
    }

    @Test(arguments: [ColorMode.rgb, .cmyk])
    func canvasDeleteRefusesLastLayer(_ mode: ColorMode) throws {
        let s = session(try document(mode))
        try expectRefusal(s) { try pressCanvasDelete(s) }
    }

    @Test func canvasDeleteRefusalKeepsPendingTransform() throws {
        let s = session(Document(size: size, layers: [paintedLayer()]))
        let move = try beginTransform(s)
        try expectRefusal(s) { try pressCanvasDelete(s) }
        #expect(move.hasPendingState)
        #expect(s.transformPreview != nil)
    }

    @Test(arguments: [PaintTarget.pixels, .mask])
    func canvasDeleteKeepsLayerWhenTransformTakesSelectionOffCanvas(_ target: PaintTarget) throws {
        var layer = paintedLayer()
        if target == .mask { layer.mask = LayerMask(size: size, fill: 255) }
        var d = Document(size: size, layers: [.pixels("Under"), layer])
        d.selection = Selection(rect: IntRect(x: 8, y: 8, width: 8, height: 8), canvas: size)
        let s = session(d)
        s.paintTarget = target
        s.beginLayerTransform()
        let readout = try #require(SelectionTools.transformReadout(s)), box = try #require(readout.box)
        SelectionTools.enterTransformNumber(readout.numbers.x + 80, for: .x, box: box, in: s)
        try #require(s.isFreeTransforming && s.document.selection != nil && s.paintTarget == target)

        let handled = try pressCanvasDelete(s)
        #expect(handled)
        #expect(s.history.entries.dropFirst().map(\.name) == ["Free Transform"])
        #expect(!s.isFreeTransforming && s.document.selection == nil)
        #expect(s.document.layers.map(\.id) == d.layers.map(\.id))
        let after = s.document.layer(layer.id)
        #expect(after?.raster?.pixel(atDocument: IntPoint(x: 12, y: 12)).w == 0)
        #expect(after?.raster?.pixel(atDocument: IntPoint(x: 20, y: 20)).w == 1)
        #expect(after?.mask?.buffer == layer.mask?.buffer)
        #expect(s.statusMessage == "No selection is left on the canvas, so nothing was deleted.")
        s.undo()
        #expect(DocPrint(s.document) == DocPrint(d))
        #expect(!s.history.canUndo)
    }

    /// A released subtraction that takes the whole selection away was the last word on it, so Delete means the layer.
    @Test func canvasDeleteAfterAReleasedSubtractionOfTheWholeSelectionDeletesTheLayer() throws {
        let large = IntSize(width: 300, height: 300)
        let layer = Layer.pixels("Paint", buffer: PixelBuffer(width: large.width, height: large.height, fill: .black), at: .zero)
        var d = Document(size: large, layers: [.pixels("Under"), layer])
        d.setActiveLayer(layer.id)
        d.selection = Selection(rect: IntRect(x: 90, y: 90, width: 20, height: 20), canvas: large)
        let s = session(d)
        s.setActiveTool(.selectionBrush)
        s.options.selection.selectionBrushDiameter = 80
        s.options.selection.selectionBrushHardness = 1
        let brush = s.activeTool, press = ToolEvent(location: CGPoint(x: 100, y: 100), modifiers: .option)
        brush.mouseDown(press, s)
        brush.mouseUp(press, s)
        try #require(brush.hasPendingState && s.document.selection != nil)

        let handled = try pressCanvasDelete(s)
        #expect(handled)
        #expect(s.history.entries.dropFirst().map(\.name) == ["Selection Brush", "Delete Layer"])
        #expect(s.document.layer(layer.id) == nil && s.document.selection == nil)
        #expect(s.statusMessage == nil)
    }

    enum PendingMove: CaseIterable { case freeTransform, drag, inkDrag }

    /// What Move holds goes with the layer it was for.
    @Test(arguments: PendingMove.allCases)
    func canvasDeleteDropsWhatMoveHoldsForTheLayer(_ pending: PendingMove) throws {
        var d = try document(pending == .inkDrag ? .cmyk : .rgb)
        let layer: Layer
        if pending == .inkDrag {
            var plates = CMYKRaster(format: .cmyk8, at: IntPoint(x: 8, y: 8))
            plates.fill(IntRect(x: 8, y: 8, width: 16, height: 16), with: .black(.cmyk8))
            layer = Layer(name: "Plates", content: .inks(plates))
        } else { layer = paintedLayer() }
        d.layers.append(layer)
        d.setActiveLayer(layer.id)
        let s = session(d), before = s.document
        s.setActiveTool(.move)
        let move = s.activeTool
        if pending == .freeTransform { _ = try beginTransform(s) } else {
            move.mouseDown(ToolEvent(location: CGPoint(x: 12, y: 12), modifiers: .control), s)
            move.mouseDragged(ToolEvent(location: CGPoint(x: 21, y: 17), modifiers: .control), s)
        }
        try #require(move.hasPendingState)
        try pressCanvasDelete(s)
        #expect(s.history.entries.dropFirst().map(\.name) == ["Delete Layer"])
        #expect(s.document.layers.count == 1 && !move.hasPendingState && s.transformPreview == nil)
        move.mouseUp(ToolEvent(location: CGPoint(x: 21, y: 17), modifiers: .control), s)
        s.undo()
        #expect(DocPrint(s.document) == DocPrint(before), "one Undo brings the layer back as it was")
        #expect(!s.history.canUndo)
    }

    /// A guard for the order in which Delete finishes pending tools, which was already right: a released marquee becomes
    /// the selection before Delete looks for one, also with a Move press under way. The canvas doesn't let the two
    /// overlap, so this drives the tools directly.
    @Test func aReleasedMarqueeStillDecidesWhatDeleteTakes() throws {
        let large = IntSize(width: 640, height: 480)
        let layer = Layer.pixels("Paint", buffer: PixelBuffer(width: large.width, height: large.height, fill: .black), at: .zero)
        let s = session(Document(size: large, layers: [.pixels("Under"), layer]))
        s.selectLayer(layer.id)
        s.setActiveTool(.rectangularMarquee)
        let marquee = s.activeTool, move = s.tool(for: .move)
        marquee.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        marquee.mouseDragged(ToolEvent(location: CGPoint(x: 320, y: 220)), s)
        marquee.mouseUp(ToolEvent(location: CGPoint(x: 320, y: 220)), s)
        move.mouseDown(ToolEvent(location: CGPoint(x: 400, y: 400), modifiers: .control), s)
        try #require(marquee.hasPendingState && move.hasPendingState && s.document.selection == nil)
        #expect(s.deleteSelectedPixelsIfPossible())
        #expect(s.document.layers.count == 2)
        #expect(s.document.layer(layer.id)?.raster?.pixel(atDocument: IntPoint(x: 100, y: 100)).w == 0)
        #expect(s.document.layer(layer.id)?.raster?.pixel(atDocument: IntPoint(x: 500, y: 100)).w == 1)
    }

    @Test(arguments: [ColorMode.rgb, .cmyk])
    func canvasDeleteClearsSelectedPixelsOfLastLayer(_ mode: ColorMode) throws {
        var d = try document(mode)
        d.selection = Selection(rect: IntRect(x: 0, y: 0, width: 8, height: 8), canvas: size)
        let s = session(d)
        let steps = s.history.entries.count
        try pressCanvasDelete(s)
        #expect(s.document.layers.map(\.id) == d.layers.map(\.id))
        let inside = IntPoint(x: 2, y: 2)
        let outside = IntPoint(x: 12, y: 12)
        if mode == .cmyk {
            #expect(s.document.activeLayer?.inkRaster?.sample(at: inside).alpha == 0)
            #expect(s.document.activeLayer?.inkRaster?.sample(at: outside) == .black(.cmyk8))
        } else {
            #expect(s.document.activeLayer?.raster?.pixel(atDocument: inside).w == 0)
            #expect(s.document.activeLayer?.raster?.pixel(atDocument: outside).w == 1)
        }
        #expect(s.history.entries.count == steps + 1)
        #expect(s.statusMessage == nil)
    }
    #endif
}
