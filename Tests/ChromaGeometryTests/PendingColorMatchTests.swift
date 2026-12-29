import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Magic Wand clicks, Grow and Similar are matched after the event or command returns. What the person does next comes
/// after them, as it did when they finished inside it.
@MainActor @Suite(.serialized) struct PendingColorMatchTests {
    private let size = IntSize(width: 1200, height: 800)

    /// Red on the left 500 columns, blue on the rest, and a small selection in the red.
    private func session() -> EditorSession {
        var image = PixelBuffer(width: size.width, height: size.height, fill: RGBA(r: 0, g: 0, b: 1))
        image.paste(PixelBuffer(width: 500, height: size.height, fill: RGBA(r: 1, g: 0, b: 0)), at: .zero)
        let layer = Layer.pixels("Halves", buffer: image, format: .rgba8)
        var document = Document(size: size, layers: [layer])
        document.setActiveLayer(layer.id)
        let defaults = TestDefaults.make("pending-color-match")
        let session = EditorSession(document: document, name: "Halves", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
        session.setSelection(Selection(rect: IntRect(x: 10, y: 10, width: 5, height: 5), canvas: size), name: "Select")
        session.options.selection.antiAlias = false
        session.options.paint.brush.diameter = 20
        session.options.paint.brush.hardness = 1
        return session
    }

    private func canvas(_ session: EditorSession) -> (NSWindow, CanvasNSView) {
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let canvas = CanvasNSView(session: session)
        window.contentView = canvas
        canvas.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        canvas.layout()
        session.setViewport(Viewport(zoom: 0.5, center: CGPoint(x: 600, y: 400)), animated: false)
        return (window, canvas)
    }

    private func click(_ p: CGPoint, in canvas: CanvasNSView, _ session: EditorSession) throws {
        let place = canvas.convert(session.viewport.documentToView(p, viewSize: canvas.bounds.size), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: place, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: canvas.window?.windowNumber ?? 0, context: nil,
                                                        eventNumber: 1, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
        }
    }

    @Test(arguments: [ToolID.directSelection, .pathSelection, .sliceSelect], [false, true])
    func pathAndSliceKeysRespectSelectionHistory(tool: ToolID, wait: Bool) throws {
        let canvas = IntSize(width: 600, height: 500)
        let start = CGPoint(x: 20, y: 20)
        let corners = [start, CGPoint(x: 60, y: 20), CGPoint(x: 60, y: 50), CGPoint(x: 20, y: 50)]
        var document = Document(size: canvas, pixelFormat: .rgba8, background: .white)
        document.editPath(VectorPath(name: "Work Path", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)]))
        document.slices = [Slice(rect: IntRect(x: 10, y: 10, width: 80, height: 80), name: "Tile")]
        document.selection = Selection(rect: IntRect(x: 0, y: 0, width: 5, height: 5), canvas: canvas)
        let press = ToolEvent(location: tool == .sliceSelect ? CGPoint(x: 50, y: 50) : start)
        for key in [ToolKey.right, .left, .up, .down, .delete] {
            let similar = key == .left || key == .down || tool == .sliceSelect
            let session = EditorSession(document: document, name: "Select", app: AppModel())
            session.setActiveTool(tool)
            session.activeTool.mouseDown(press, session)
            session.activeTool.mouseUp(press, session)
            let initial = session.history.entries.count
            session.growSelection(similar: similar)
            try #require(session.tool(for: .magicWand).hasPendingState)
            if wait { session.endPendingToolEdits() }
            let modifiers: ToolModifiers = key == .up || key == .left ? .shift : []
            try #require(session.activeTool.keyDown(key, modifiers: modifiers, session))
            session.endPendingToolEdits()
            try #require(session.history.entries.count == initial + 2)
            #expect(session.history.entries[initial].name == (similar ? "Similar" : "Grow"))
            #expect(session.document.selection?.bounds == document.bounds)
            #expect(session.document.workPath != document.workPath || session.document.slices != document.slices)
            session.undo()
            #expect(session.document.workPath == document.workPath && session.document.slices == document.slices)
            #expect(session.document.selection?.bounds == document.bounds)
            session.undo()
            #expect(session.document.selection?.mask == document.selection?.mask)
        }
    }

    @Test(arguments: [false, true])
    func aStrokeAfterGrowPaintsInTheGrownSelection(similar: Bool) async throws {
        let session = session()
        session.setActiveTool(.brush)
        let (window, canvas) = canvas(session)
        defer { window.close() }
        session.growSelection(similar: similar)
        try #require(session.tool(for: .magicWand).hasPendingState, "the match ran inside the command")
        try click(CGPoint(x: 300, y: 400), in: canvas, session)
        await session.waitForPendingToolEdits()
        #expect(session.document.selection?.bounds == IntRect(x: 0, y: 0, width: 500, height: 800))
        #expect(session.history.entries.map(\.name) == ["Open", "Select", similar ? "Similar" : "Grow", "Brush Tool"])
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 300, y: 400)) != SIMD4(1, 0, 0, 1))
    }

    @Test(arguments: [false, true])
    func aNudgeMovesTheMatchedPixelsAndUndoesSeparately(similar: Bool) throws {
        let session = session()
        session.setActiveTool(.move)
        session.growSelection(similar: similar)
        try #require(session.tool(for: .magicWand).hasPendingState)
        #expect(session.activeTool.keyDown(.right, modifiers: [], session))
        #expect(!session.tool(for: .magicWand).hasPendingState)
        #expect(session.document.selection?.bounds == IntRect(x: 1, y: 0, width: 500, height: 800))
        #expect(session.history.entries.map(\.name) == ["Open", "Select", similar ? "Similar" : "Grow", "Move"])
        let edge = IntPoint(x: 500, y: 400)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: edge) == SIMD4(1, 0, 0, 1))
        session.undo()
        #expect(session.document.selection?.bounds == red)
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: edge) == SIMD4(0, 0, 1, 1))
        session.undo()
        #expect(session.document.selection?.bounds == IntRect(x: 10, y: 10, width: 5, height: 5))
    }

    @Test(arguments: [false, true])
    func freeTransformKeepsTheMatchedBox(similar: Bool) async throws {
        let session = session()
        session.setActiveTool(.move)
        session.growSelection(similar: similar)
        try #require(session.tool(for: .magicWand).hasPendingState)
        session.beginLayerTransform()
        let readout = try #require(SelectionTools.transformReadout(session))
        #expect(readout.numbers.x == 250 && readout.numbers.y == 400)
        await settle(session)
        _ = session.activeTool.overlay(session)
        let box = try #require(readout.box)
        SelectionTools.enterTransformNumber(251, for: .x, box: box, in: session)
        session.activeTool.commitPending(session)
        #expect(session.document.selection?.bounds == IntRect(x: 1, y: 0, width: 500, height: 800))
        #expect(session.history.entries.map(\.name) == ["Open", "Select", similar ? "Similar" : "Grow", "Free Transform"])
        session.undo()
        #expect(session.document.selection?.bounds == red)
        session.undo()
        #expect(session.document.selection?.bounds == IntRect(x: 10, y: 10, width: 5, height: 5))
    }

    @Test(arguments: [false, true])
    func addLayerMaskUsesTheFirstWandClick(contextMenu: Bool) throws {
        let session = session()
        session.deselect()
        session.setActiveTool(.magicWand)
        let id = try #require(session.document.activeLayerID)
        let panel = HostedPanel(LayersPanel().environment(session).environment(session.app), size: CGSize(width: 340, height: 420))
        defer { panel.close() }
        let row = try #require(session.layerRows.row(id))
        let menu = LayerMenus.layer(row, session: session, rename: {})
        click(300, in: session)
        try #require(session.activeTool.hasPendingState)
        if contextMenu {
            let item = try #require(menu.item(withTitle: "Add Layer Mask"))
            menu.performActionForItem(at: menu.index(of: item))
        } else {
            try #require(panel.press("Add layer mask"))
        }
        let mask = try #require(session.document.layer(id)?.mask)
        #expect(mask.buffer[300, 400] == 255)
        #expect(mask.buffer[900, 400] == 0)
        session.undo()
        #expect(session.document.layer(id)?.mask == nil)
        #expect(session.document.selection?.bounds == red)
        session.undo()
        #expect(session.document.selection == nil)
    }

    @Test(arguments: ["Reveal Selection", "Hide Selection", "Select and Mask", "Modify"])
    func emptyWandResultRefusesSelectionCommands(_ command: String) throws {
        let session = session()
        let id = try #require(session.document.activeLayerID)
        session.setActiveTool(.magicWand)
        let steps = session.history.entries.count
        click(300, .option, in: session)
        try #require(session.activeTool.hasPendingState)
        switch command {
        case "Reveal Selection": session.addMask(id, .revealSelection)
        case "Hide Selection": session.addMask(id, .hideSelection)
        case "Select and Mask": session.activeDialog = .selectAndMask
        default: session.activeDialog = .modifySelection(.expand)
        }
        #expect(!session.activeTool.hasPendingState)
        #expect(session.statusMessage == "Make a selection first.")
        #expect(session.activeDialog == nil)
        #expect(session.document.selection == nil && session.document.activeLayer?.mask == nil)
        #expect(session.history.entries.count == steps + 1)
        #expect(session.history.current.name == "Magic Wand")
    }

    @Test func addLayerMaskFallsBackToRevealAllAndHonorsExplicitChoices() throws {
        let session = session()
        let id = try #require(session.document.activeLayerID)
        session.deselect()
        let row = try #require(session.layerRows.row(id))
        let menu = LayerMenus.layer(row, session: session, rename: {})
        let item = try #require(menu.item(withTitle: "Add Layer Mask"))
        menu.performActionForItem(at: menu.index(of: item))
        #expect(session.document.layer(id)?.mask?.buffer[900, 400] == 255)
        session.undo()
        session.setActiveTool(.magicWand)
        click(300, in: session)
        try #require(session.activeTool.hasPendingState)
        session.addMask(id, .revealAll)
        #expect(session.document.selection?.bounds == red)
        #expect(session.document.layer(id)?.mask?.buffer[900, 400] == 255)
    }

    @Test(arguments: [false, true])
    func expandModifiesTheMatchedSelection(similar: Bool) throws {
        let session = session()
        let request = DialogRequest.modifySelection(.expand)
        // Host before the match so drawing the sheet cannot give the worker time to publish.
        let panel = HostedPanel(DialogHost(request: request).environment(session).environment(session.app),
                                size: CGSize(width: 340, height: 240))
        defer { panel.close() }
        session.growSelection(similar: similar)
        try #require(session.tool(for: .magicWand).hasPendingState)
        session.activeDialog = request
        try #require(panel.press("OK"))
        #expect(session.document.selection?.bounds == IntRect(x: 0, y: 0, width: 502, height: 800))
        #expect(session.history.entries.map(\.name) == ["Open", "Select", similar ? "Similar" : "Grow", "Expand Selection"])
        session.undo()
        #expect(session.document.selection?.bounds == red)
        session.undo()
        #expect(session.document.selection?.bounds == IntRect(x: 10, y: 10, width: 5, height: 5))
    }

    private func click(_ x: Double, _ modifiers: ToolModifiers = [], in session: EditorSession) {
        session.activeTool.mouseDown(ToolEvent(location: CGPoint(x: x, y: 400), modifiers: modifiers), session)
    }

    private func settle(_ session: EditorSession) async {
        #expect(await eventually { !session.tool(for: .magicWand).hasPendingState })
    }

    private let red = IntRect(x: 0, y: 0, width: 500, height: 800)

    @Test(arguments: [false, true], [false, true])
    func reselectUsesTheSubtractedSelection(resize: Bool, waits: Bool) async throws {
        let session = session()
        session.setActiveTool(.magicWand)
        session.deselect()
        if resize {
            session.resizeCanvas(to: IntSize(width: 1201, height: 800), anchor: .center, interfaceFill: .white)
        }
        click(300, in: session)
        await settle(session)
        let previous = try #require(session.document.selection)
        try #require(previous.bounds == red)
        click(300, .option, in: session)
        try #require(session.activeTool.hasPendingState)
        if waits { await settle(session) }
        session.reselect()
        #expect(!session.activeTool.hasPendingState)
        try #require(session.document.selection?.revision == previous.revision)
        #expect(session.history.entries.suffix(2).map(\.name) == ["Magic Wand", "Reselect"])

        // The additive click requires both masks to have the current canvas dimensions.
        click(900, .shift, in: session)
        await settle(session)
        #expect(session.document.selection?.bounds == IntRect(size: size))
        session.undo()
        #expect(session.document.selection?.revision == previous.revision)
        session.undo()
        #expect(session.document.selection == nil)
        session.undo()
        #expect(session.document.selection?.revision == previous.revision)
    }

    @Test func reselectDiscardsIncompatibleMasksAcrossHistory() throws {
        let session = session()
        session.deselect()
        try #require(session.availability.reselect == nil)
        session.resizeCanvas(to: IntSize(width: 1201, height: 800), anchor: .center, interfaceFill: .white)
        try #require(session.document.size.width == 1201)
        #expect(session.availability.reselect != nil)
        session.selectAll()
        session.deselect()
        try #require(session.lastSelection?.size == session.document.size)
        session.jumpToHistory(0)
        #expect(session.availability.reselect != nil)
        session.reselect()
        #expect(session.document.selection == nil && session.history.currentIndex == 0 && session.history.canRedo)
    }

    @Test(arguments: [false, true])
    func escapeKeepsTheFirstWandClick(waits: Bool) async throws {
        let session = session()
        session.setActiveTool(.magicWand)
        session.undo()
        try #require(session.document.selection == nil)
        click(300, in: session)
        if waits { await settle(session) }
        click(900, .shift, in: session)
        try #require(SelectionTools.cancelMatch(in: session))
        #expect(session.activeTool.hasPendingState == !waits)
        await settle(session)
        #expect(session.document.selection?.bounds == red)
        // Pass through the worker again. Adding red is a no-op and blue must never appear.
        click(300, .shift, in: session)
        await settle(session)
        #expect(session.document.selection?.bounds == red)
        #expect(session.history.entries.map(\.name) == ["Open", "Magic Wand"])
        session.undo()
        #expect(session.document.selection == nil)
        session.redo()
        #expect(session.document.selection?.bounds == red)
    }

    /// What Undo and Redo do right after two clicks is what they do once both are done.
    @Test(arguments: [900.0, 300]) func undoTakesBackTheNewestOfTwoClicks(second: Double) async throws {
        func run(waits: Bool) async -> EditorSession {
            let session = session()
            session.setActiveTool(.magicWand)
            click(300, in: session)
            if waits { await settle(session) }
            click(second, .shift, in: session)
            if waits { await settle(session) }
            session.undo()
            return session
        }
        let slow = await run(waits: true), fast = await run(waits: false)
        // The second click on the red changes nothing, so Undo takes back the first.
        #expect(slow.document.selection?.bounds == (second == 900 ? red : IntRect(x: 10, y: 10, width: 5, height: 5)))
        for _ in 0..<2 {
            #expect(fast.document.selection?.bounds == slow.document.selection?.bounds)
            #expect(fast.history.entries.map(\.name) == slow.history.entries.map(\.name) && fast.history.canRedo == slow.history.canRedo)
            #expect(!fast.tool(for: .magicWand).hasPendingState)
            fast.redo()
            slow.redo()
        }
    }

    private func brush(_ x: Double, _ modifiers: ToolModifiers = [], releases: Bool = true, in session: EditorSession) {
        click(x, modifiers, in: session)
        if releases { session.activeTool.mouseUp(ToolEvent(location: CGPoint(x: x, y: 400), modifiers: modifiers), session) }
    }

    private func brushed() -> EditorSession {
        let session = session()
        session.setActiveTool(.quickSelection)
        session.options.selection.quickSelectionSampleAllLayers = true
        return session
    }

    /// Quick Selection strokes queue the same way: Undo and Redo right after them do what they do once both are done.
    @Test(arguments: [900.0, 300]) func undoTakesBackTheNewestOfTwoStrokes(second: Double) async {
        func run(waits: Bool) async -> EditorSession {
            let session = brushed()
            for x in [300, second] {
                brush(x, in: session)
                if waits { #expect(await eventually { !session.tool(for: .quickSelection).hasPendingState }) }
            }
            if !waits { #expect(session.history.entries.count == 2, "the second press finished the first stroke") }
            session.undo()
            return session
        }
        let slow = await run(waits: true), fast = await run(waits: false)
        #expect(slow.document.selection?.bounds == (second == 900 ? red : IntRect(x: 10, y: 10, width: 5, height: 5)))
        for _ in 0..<2 {
            #expect(fast.document.selection?.mask == slow.document.selection?.mask)
            #expect(fast.history.entries.map(\.name) == slow.history.entries.map(\.name) && fast.history.canRedo == slow.history.canRedo)
            #expect(!fast.tool(for: .quickSelection).hasPendingState)
            fast.redo()
            slow.redo()
        }
    }

    @Test func undoDropsASingleStrokeWhole() {
        let session = brushed()
        brush(300, in: session)
        session.undo()
        #expect(!session.activeTool.hasPendingState && session.document.selection?.bounds?.width == 5)
        #expect(session.history.entries.map(\.name) == ["Open", "Select"])
    }

    /// The stroke under the pointer is cancelled. The released one before it is a step.
    @Test(arguments: ["Undo", "Redo", "History"]) func historyDuringASecondStrokeKeepsTheFirst(command: String) {
        let session = brushed()
        brush(300, in: session)
        brush(900, releases: false, in: session)
        switch command {
        case "Undo": session.undo()
        case "Redo": session.redo()
        default: session.jumpToHistory(1)
        }
        #expect(!session.activeTool.hasPendingState)
        #expect(session.history.entries.map(\.name) == ["Open", "Select", "Quick Selection"])
        #expect(session.document.selection?.bounds == (command == "History" ? IntRect(x: 10, y: 10, width: 5, height: 5) : red))
        session.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 900, y: 400)), session)
        #expect(!session.activeTool.hasPendingState && session.history.entries.count == 3)
    }

    @Test func eachQueuedStrokeIsAStepAndACommandOrToolSwitchComesAfterThem() async {
        let session = brushed()
        for x in [300.0, 900] { brush(x, in: session) }
        #expect(await eventually { !session.activeTool.hasPendingState })
        #expect(session.history.entries.map(\.name) == ["Open", "Select", "Quick Selection", "Quick Selection"])
        session.undo()
        #expect(session.document.selection?.bounds == red)
        session.undo()
        #expect(session.document.selection?.bounds?.width == 5)

        for x in [300.0, 900] { brush(x, in: session) }
        session.deselect()
        #expect(session.history.entries.map(\.name) == ["Open", "Select", "Quick Selection", "Quick Selection", "Deselect"])
        #expect(session.document.selection == nil)

        for x in [300.0, 900] { brush(x, in: session) }
        session.setActiveTool(.move)
        #expect(!session.tool(for: .quickSelection).hasPendingState)
        #expect(session.document.selection?.bounds == session.document.bounds && session.history.entries.count == 7)
    }

    @Test func undoDropsASingleClickWhole() {
        let session = session()
        session.setActiveTool(.magicWand)
        click(300, in: session)
        session.undo()
        #expect(!session.tool(for: .magicWand).hasPendingState && session.document.selection?.bounds?.width == 5)
        #expect(session.history.entries.map(\.name) == ["Open", "Select"])
    }

    /// A click or a released stroke is a step, like one that was done at once. What was undone before it can't come back.
    @Test(arguments: [ToolID.magicWand, .quickSelection], [true, false])
    func redoAndHistoryKeepAReleasedClick(tool: ToolID, redoes: Bool) throws {
        let session = session()
        session.setActiveTool(tool)
        session.undo()
        try #require(session.history.canRedo && session.document.selection == nil)
        click(300, in: session)
        session.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 300, y: 400), modifiers: []), session)
        try #require(session.tool(for: tool).hasPendingState)
        if redoes { session.redo() } else { session.jumpToHistory(0) }
        #expect(!session.tool(for: tool).hasPendingState)
        #expect(session.document.selection?.bounds == (redoes ? red : nil))
        #expect(session.history.entries.map(\.name) == ["Open", tool.displayName])
    }

    @Test(arguments: [ToolID.singleRowMarquee, .singleColumnMarquee, .selectionBrush, .magneticLasso])
    func groupDisclosureKeepsTheReleasedMaskBeforeInvert(tool: ToolID) throws {
        let session = session()
        session.deselect()
        let id = try #require(session.document.activeLayerID)
        session.newGroup()
        let group = try #require(session.document.layers.last { $0.children != nil }?.id)
        session.selectLayer(id)
        session.setActiveTool(tool)
        let points = tool == .magneticLasso
            ? [CGPoint(x: 250, y: 350), CGPoint(x: 350, y: 350), CGPoint(x: 350, y: 450),
               CGPoint(x: 250, y: 450), CGPoint(x: 250, y: 350)]
            : [CGPoint(x: 300, y: 400)]
        for point in points {
            let event = ToolEvent(location: point)
            session.activeTool.mouseDown(event, session)
            session.activeTool.mouseUp(event, session)
        }
        try #require(session.releasedSelectionTool != nil && session.document.selection == nil)
        session.setGroupDisclosure(group, expanded: false)
        session.runAdjustment(.invert)
        let image = try #require(session.document.layer(id)?.raster)
        #expect(image.pixel(atDocument: .init(x: 300, y: 400)).x == 0)
        #expect(image.pixel(atDocument: .init(x: 100, y: 100)).x == 1)
        session.undo()
        #expect(session.document.selection != nil)
        session.undo()
        #expect(session.document.selection == nil)
    }

    @Test func openingAGroupKeepsAClick() async throws {
        let session = session()
        session.newGroup()
        let group = try #require(session.document.layers.last { $0.children != nil }?.id)
        session.selectLayer(session.document.layers[0].id)
        session.setActiveTool(.magicWand)
        click(300, in: session)
        session.setGroupDisclosure(group, expanded: false)
        await settle(session)
        #expect(session.document.selection?.bounds == red)
    }

    #if DEBUG
    @Test(arguments: [ToolID.brush, .rectangularMarquee, .magicWand, .directSelection, .pathSelection, .sliceSelect])
    func escapeDropsGrowWithAnyTool(tool: ToolID) async throws {
        let view = try CanvasBesidePanel(session().document)
        defer { view.close() }
        let session = view.session
        session.setActiveTool(tool)
        view.panel.window.makeFirstResponder(view.canvas)
        session.growSelection(similar: false)
        try #require(session.tool(for: .magicWand).hasPendingState)
        let ignored = CanvasNSView.selfTestIgnoresKeyWindow
        CanvasNSView.selfTestIgnoresKeyWindow = true
        defer { CanvasNSView.selfTestIgnoresKeyWindow = ignored }
        view.pressEscape()
        #expect(!session.tool(for: .magicWand).hasPendingState && session.document.selection?.bounds?.width == 5)
    }
    #endif
}
