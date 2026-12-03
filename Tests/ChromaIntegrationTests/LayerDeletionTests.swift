import AppKit
import ChromaCore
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
    private func pressCanvasDelete(_ s: EditorSession) throws {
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
        _ = canvas.handleKey(key)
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
