import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor @Suite(.serialized)
struct SelectionBrushAndMarqueeTests {
    @Test(arguments: [ToolID.singleRowMarquee, .singleColumnMarquee])
    func stripClickDragModifiersFeatherAndUndo(_ id: ToolID) throws {
        let session = makeSession()
        let size = session.document.size
        let tool = select(id, in: session)
        let row = id == .singleRowMarquee
        func strip(_ position: Int) -> IntRect {
            row ? IntRect(x: 0, y: position, width: size.width, height: 1)
                : IntRect(x: position, y: 0, width: 1, height: size.height)
        }
        let first = event(8.6, 8.6)
        tool.mouseDown(first, session)
        #expect(!tool.overlay(session).isEmpty)
        tool.mouseUp(first, session)
        #expect(session.document.selection?.bounds == strip(8))
        #expect(session.history.entries.count == 2)
        let addition = event(8.6, 8.6, [.shift])
        tool.mouseDown(addition, session)
        tool.mouseUp(event(20.9, 20.9), session)
        let added = try #require(session.document.selection)
        #expect(added.mask[8, 8] == 255 && added.mask[20, 20] == 255 && added.mask[14, 14] == 0)

        let intersect = event(20.9, 20.9, [.shift, .option])
        tool.mouseDown(intersect, session)
        tool.mouseUp(intersect, session)
        #expect(session.document.selection?.bounds == strip(20))
        session.undo()
        #expect(session.document.selection?.mask == added.mask)
        session.redo()
        #expect(session.document.selection?.bounds == strip(20))
        let subtract = event(20.9, 20.9, [.option])
        tool.mouseDown(subtract, session)
        tool.mouseUp(subtract, session)
        #expect(session.document.selection == nil)

        session.options.selection.feather = 8
        tool.mouseDown(first, session)
        tool.mouseUp(first, session)
        let feathered = try #require(session.document.selection)
        #expect(feathered.mask[8, 8] > feathered.mask[13, 13])
        #expect(feathered.mask[8, 8] < 255)
        #expect(feathered.mask[9, 9] > 0)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .bitmap])
    func brushCoverageAndUndoAcrossDepths(_ mode: ColorMode) throws {
        for depth in mode.supportedDepths {
            let session = makeSession(mode: mode, depth: depth)
            let tool = select(.selectionBrush, in: session)
            session.options.selection.selectionBrushDiameter = 8
            session.options.selection.selectionBrushHardness = 0.5
            session.stepBrushSize(up: true)
            #expect(tool.cursor(session) == .brush(diameter: 9))
            session.stepBrushSize(up: false)
            let start = event(8.5, 12.5), end = event(39.5, 12.5)
            tool.mouseDown(start, session)
            #expect(!tool.overlay(session).isEmpty)
            tool.mouseDragged(end, session)
            tool.mouseUp(end, session)
            let added = try #require(session.document.selection)
            #expect(added.mask[22, 12] == 255)
            #expect((1..<255).contains(added.mask[22, 15]))
            #expect(added.mask[22, 18] == 0)
            #expect(session.history.entries.count == 2)
            let subtract = event(22.5, 12.5, [.option])
            tool.mouseDown(subtract, session)
            tool.mouseUp(subtract, session)
            #expect(session.document.selection?.mask[22, 12] == 0)
            #expect(session.document.selection?.mask[8, 12] == 255)
            session.undo()
            #expect(session.document.selection?.mask == added.mask)
            session.redo()
            #expect(session.document.selection?.mask[22, 12] == 0)
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func geometryAndBrushSelectNativeInkWithoutChangingPlates(_ format: CMYKFormat) throws {
        let size = IntSize(width: 64, height: 48)
        let document = Document(size: size, inkFormat: format, profile: try .generic())
        let session = EditorSession(document: document, name: "Ink selection", app: AppModel())
        let version = session.document.activeLayer?.inkRaster?.revision
        for id in [ToolID.singleRowMarquee, .singleColumnMarquee] {
            let tool = select(id, in: session)
            let e = inkEvent(8.5, 11.5, tool: tool, format: format, in: session)
            tool.mouseDown(e, session)
            tool.mouseUp(e, session)
            #expect(session.document.selection?.bounds?.size ==
                    (id == .singleRowMarquee ? IntSize(width: 64, height: 1) : IntSize(width: 1, height: 48)))
        }
        let brush = select(.selectionBrush, in: session)
        let e = inkEvent(30.5, 15.5, tool: brush, format: format, in: session)
        brush.mouseDown(e, session)
        brush.mouseUp(e, session)
        #expect(session.document.selection?.mask[30, 15] == 255)
        #expect(session.document.selection?.mask[8, 31] == 255)
        #expect(session.document.selection?.mask[50, 30] == 0)
        #expect(session.document.activeLayer?.inkRaster?.revision == version)
    }

    @Test func queuedLargeStrokesCommitInInputOrderAndCommandsWaitForThem() async throws {
        let session = EditorSession(document: Document(size: IntSize(width: 650, height: 420), background: nil),
                                    name: "Large selection", app: AppModel())
        let tool = select(.selectionBrush, in: session)
        for point in [event(15.5, 15.5), event(155.5, 155.5)] {
            tool.mouseDown(point, session)
            tool.mouseUp(point, session)
        }
        try await waitForSelectionTool(tool)
        #expect(session.history.entries.count == 3)
        #expect(session.document.selection?.mask[15, 15] == 255)
        #expect(session.document.selection?.mask[155, 155] == 255)
        session.undo()
        #expect(session.document.selection?.mask[15, 15] == 255)
        #expect(session.document.selection?.mask[155, 155] == 0)
        let third = event(250.5, 15.5)
        tool.mouseDown(third, session)
        tool.mouseUp(third, session)
        #expect(tool.hasPendingState)
        // A command waits for the released stroke: it lands as its own step, then the command runs on it.
        session.deselect()
        #expect(!tool.hasPendingState)
        #expect(session.document.selection == nil)
        #expect(session.history.current.name == "Deselect")
        #expect(session.history.entries.map(\.name).suffix(2) == ["Selection Brush", "Deselect"])
        await Task.yield()
        #expect(session.document.selection == nil)
        session.undo()
        #expect(session.document.selection?.mask[250, 15] == 255, "the released stroke was kept")
        #expect(session.document.selection?.mask[15, 15] == 255)

        // Switching tools right after a stroke keeps it too.
        let fourth = event(400.5, 300.5)
        tool.mouseDown(fourth, session)
        tool.mouseUp(fourth, session)
        #expect(tool.hasPendingState)
        session.setActiveTool(.lasso)
        #expect(!tool.hasPendingState)
        #expect(session.document.selection?.mask[400, 300] == 255)
        #expect(session.history.current.name == "Selection Brush")
        await Task.yield()
        #expect(session.document.selection?.mask[400, 300] == 255)

        // Undo while a stroke is still building consumes that stroke only.
        session.setActiveTool(.selectionBrush)
        let fifth = event(500.5, 100.5)
        tool.mouseDown(fifth, session)
        tool.mouseUp(fifth, session)
        #expect(tool.hasPendingState)
        session.undo()
        #expect(!tool.hasPendingState)
        #expect(session.document.selection?.mask[500, 100] == 0)
        #expect(session.document.selection?.mask[400, 300] == 255)
    }

    @Test func queuedLargeStripsCombineInInputOrder() async throws {
        let size = IntSize(width: 650, height: 420)
        let session = EditorSession(document: Document(size: size, background: nil), name: "Large marquee", app: AppModel())
        let tool = select(.singleColumnMarquee, in: session)
        for point in [event(15.5, 15.5), event(155.5, 155.5, [.shift])] {
            tool.mouseDown(point, session)
            tool.mouseUp(point, session)
        }
        try await waitForSelectionTool(tool)
        #expect(session.history.entries.count == 3)
        #expect(session.document.selection?.mask[15, 0] == 255)
        #expect(session.document.selection?.mask[155, size.height - 1] == 255)
        #expect(session.document.selection?.mask[70, 10] == 0)
    }

    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight) -> EditorSession {
        let app = AppModel()
        return app.createDocument(NewDocumentSpec(size: IntSize(width: 64, height: 48), background: .transparent,
                                                  colorMode: mode, bitDepth: depth))
    }

    private func select(_ id: ToolID, in session: EditorSession) -> any Tool {
        session.setActiveTool(id)
        #expect(session.activeToolID == id)
        return session.activeTool
    }

    private func event(_ x: Double, _ y: Double, _ modifiers: ToolModifiers = []) -> ToolEvent {
        ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers)
    }

    private func inkEvent(_ x: Double, _ y: Double, tool: any Tool, format: CMYKFormat,
                          in session: EditorSession) -> ToolEvent {
        var e = event(x, y)
        e.input = CanvasGestureInput(tool: tool.id, format: format, context: session)
        return e
    }
}

@MainActor
func waitForSelectionTool(_ tool: any Tool) async throws {
    let deadline = ContinuousClock.now + .seconds(90)
    while tool.hasPendingState, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!tool.hasPendingState, "Selection work did not complete")
}
