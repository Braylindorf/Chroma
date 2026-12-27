import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct PendingSelectionShapeTests {
    private let size = IntSize(width: 720, height: 480)
    private let points = [CGPoint(x: 20, y: 20), CGPoint(x: 320, y: 20), CGPoint(x: 320, y: 220), CGPoint(x: 20, y: 220)]

    private func session(_ tool: ToolID, document: Document? = nil) -> EditorSession {
        let defaults = TestDefaults.make("pending-selection-shape")
        let s = EditorSession(document: document ?? Document(size: size), name: "Selection", app: AppModel(swatchDefaults: defaults),
                              viewDefaults: defaults)
        s.setActiveTool(tool)
        return s
    }

    private func outline(_ s: EditorSession) -> CGRect? {
        switch s.activeTool.overlay(s).first {
        case .rect(let rect, _): rect
        case .path(let path, _): path.boundingBoxOfPath
        default: nil
        }
    }

    private func draw(_ s: EditorSession) {
        let tool = s.activeTool
        let start = ToolEvent(location: points[0])
        tool.mouseDown(start, s)
        switch tool.id {
        case .polygonalLasso:
            for point in points.dropFirst() { tool.mouseDown(ToolEvent(location: point), s) }
            tool.mouseDown(start, s)
        case .lasso:
            for point in points.dropFirst() { tool.mouseDragged(ToolEvent(location: point), s) }
            tool.mouseUp(ToolEvent(location: points[3]), s)
        default:
            tool.mouseUp(ToolEvent(location: points[2]), s)
        }
    }

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee, .lasso, .polygonalLasso])
    func largeReleaseQueuesCoverage(_ tool: ToolID) async throws {
        let s = session(tool)
        let (updates, signal) = AsyncStream<Void>.makeStream()
        s.onInvalidate = { _ in signal.yield() }
        draw(s)
        try #require(s.document.selection?.bounds == nil, "Release built the full mask inside the input event")
        #expect(s.releasedSelectionTool?.hasLiveSelection == false)
        #expect(s.history.entries.count == 1)
        let rect = CGRect(x: 20, y: 20, width: 300, height: 200)
        #expect(outline(s) == rect)
        for await _ in updates { break }
        #expect(s.activeTool.overlay(s).isEmpty)
        let expected = tool == .ellipticalMarquee ? SelectionOps.ellipse(rect, canvas: size)
            : SelectionOps.rectangle(rect, canvas: size)
        #expect(s.document.selection?.bounds == expected.bounds)
        #expect(s.document.selection?.mask == expected.mask)
        #expect(s.history.entries.count == 2)
        #expect(!s.activeTool.hasPendingState)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee, .lasso, .polygonalLasso], SelectionMode.allCases)
    func featheredCoverageMatchesSynchronousCombination(tool: ToolID, mode: SelectionMode) {
        let s = session(tool)
        var expected = SelectionOps.ellipse(CGRect(x: 90.25, y: 50.5, width: 360, height: 270), canvas: size, feather: 3)
        s.setSelection(expected, name: "Base")
        s.options.selection.mode = mode
        s.options.selection.feather = 5
        draw(s)
        s.endPendingToolEdits()
        let rect = CGRect(x: 20, y: 20, width: 300, height: 200)
        let incoming: Selection = switch tool {
        case .rectangularMarquee: SelectionOps.rectangle(rect, canvas: size, feather: 5)
        case .ellipticalMarquee: SelectionOps.ellipse(rect, canvas: size, feather: 5)
        default: SelectionOps.polygon(points, canvas: size, feather: 5)
        }
        expected.combine(incoming, mode: mode)
        #expect(s.document.selection?.mask == expected.mask)
        #expect(s.document.selection?.bounds == expected.bounds)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .lasso], ["undo", "redo", "save", "delete", "escape", "switch", "disclosure"])
    func commandDuringRelease(tool: ToolID, command: String) throws {
        let s = session(tool)
        let original = try #require(s.document.activeLayerID)
        s.newGroup()
        let group = try #require(s.document.activeLayerID)
        s.selectLayer(original)
        if command == "redo" { s.newLayer(); s.undo() }
        draw(s)
        try #require(s.releasedSelectionTool != nil)
        let expected = Selection(rect: IntRect(x: 20, y: 20, width: 300, height: 200), canvas: size)
        switch command {
        case "undo":
            s.undo()
            #expect(s.document.selection == nil)
            s.redo()
        case "redo": s.redo()
        case "save": #expect(try savedPendingDocument(s).selection?.mask == expected.mask)
        case "delete":
            #expect(s.deleteSelectedPixelsIfPossible())
            #expect(s.document.layer(original)?.raster?.pixel(atDocument: .init(x: 100, y: 100)).w == 0)
            #expect(s.document.layer(original)?.raster?.pixel(atDocument: .init(x: 500, y: 100)).w == 1)
            s.undo()
        case "escape":
            #expect(s.activeTool.keyDown(.escape, modifiers: [], s))
            #expect(s.document.selection == nil)
            #expect(!s.activeTool.hasPendingState && s.history.current.name == "New Group")
            return
        case "switch": s.setActiveTool(.brush)
        default: s.setGroupDisclosure(group, expanded: false)
        }
        #expect(!s.tool(for: tool).hasPendingState)
        #expect(s.history.entries.filter { $0.name == tool.displayName }.count == 1)
        #expect(s.committedDocument.selection?.mask == expected.mask)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .lasso])
    func staleMaskCannotReplaceANewerSelection(_ tool: ToolID) async throws {
        let s = session(tool)
        draw(s)
        try #require(s.releasedSelectionTool != nil)
        let replacement = Selection(rect: IntRect(x: 10, y: 10, width: 5, height: 5), canvas: size)
        s.document.selection = replacement
        let (updates, signal) = AsyncStream<Void>.makeStream()
        s.onOverlayInvalidate = { signal.yield() }
        for await _ in updates where !s.activeTool.hasPendingState { break }
        #expect(s.document.selection?.revision == replacement.revision)
        #expect(s.history.entries.count == 1)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .lasso])
    func repeatedCoverageAndEmptyResultsStayInOrder(_ tool: ToolID) async throws {
        let s = session(tool)
        let (updates, signal) = AsyncStream<Void>.makeStream()
        s.onOverlayInvalidate = { signal.yield() }
        draw(s)
        draw(s) // Identical replacement.
        s.options.selection.mode = .subtract
        draw(s)
        draw(s) // Already empty.
        try #require(s.releasedSelectionTool != nil)
        for await _ in updates where !s.activeTool.hasPendingState { break }
        #expect(s.history.entries.count == 3)
        #expect(s.document.selection == nil)
        s.undo()
        #expect(s.document.selection?.bounds == IntRect(x: 20, y: 20, width: 300, height: 200))
        s.undo()
        #expect(s.document.selection == nil)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .lasso], [false, true])
    func escapeKeepsEarlierReleases(tool: ToolID, whilePressed: Bool) throws {
        let s = session(tool)
        draw(s)
        let click = ToolEvent(location: CGPoint(x: 500, y: 300))
        s.activeTool.mouseDown(click, s)
        if !whilePressed {
            s.activeTool.mouseUp(click, s)
            #expect(outline(s) == nil)
        }
        try #require(s.activeTool.keyDown(.escape, modifiers: [], s))
        #expect(outline(s) == CGRect(x: 20, y: 20, width: 300, height: 200))
        #expect(s.releasedSelectionTool?.hasLiveSelection == false)
        s.endPendingToolEdits()
        #expect(s.document.selection?.bounds == IntRect(x: 20, y: 20, width: 300, height: 200))
        #expect(s.history.entries.count == 2)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .lasso], [16.0, 17.0])
    func featherBoundary(tool: ToolID, feather: Double) {
        let s = session(tool, document: Document(size: .init(width: 512, height: 512)))
        s.options.selection.feather = feather
        draw(s)
        #expect(s.activeTool.hasPendingState == (feather > 16))
        #expect((s.document.selection == nil) == (feather > 16))
        s.endPendingToolEdits()
        #expect(s.history.entries.count == 2)
    }

    @Test(arguments: [ToolModifiers.shift, .option])
    func queuedDeselectShapesTheNextOutline(_ keys: ToolModifiers) throws {
        let s = session(.rectangularMarquee)
        let tool = s.activeTool
        draw(s)
        let click = ToolEvent(location: CGPoint(x: 500, y: 300))
        tool.mouseDown(click, s)
        tool.mouseUp(click, s)
        tool.mouseDown(ToolEvent(location: CGPoint(x: 400, y: 100), modifiers: keys), s)
        let end = ToolEvent(location: CGPoint(x: 480, y: 140), modifiers: keys)
        tool.mouseDragged(end, s)
        let expected = keys == .shift ? CGRect(x: 400, y: 100, width: 80, height: 80)
            : CGRect(x: 320, y: 60, width: 160, height: 80)
        #expect(outline(s) == expected)
        guard case .label(let label, _) = tool.overlay(s).last else { Issue.record("Missing dimensions"); return }
        #expect(label == "W: \(Int(expected.width)) px  H: 80 px")
        tool.mouseUp(end, s)
        #expect(outline(s) == expected)
        s.endPendingToolEdits()
        #expect(s.document.selection?.bounds?.cgRect == expected)
    }

    @Test func queuedShiftRepressMatchesSynchronousMarquee() async throws {
        func gesture(in s: EditorSession) {
            draw(s)
            let tool = s.activeTool
            tool.mouseDown(ToolEvent(location: CGPoint(x: 400, y: 20), modifiers: .shift), s)
            let end = ToolEvent(location: CGPoint(x: 480, y: 60), modifiers: .shift)
            tool.mouseDragged(end, s)
            tool.modifiersChanged([], s)
            tool.modifiersChanged(.shift, s)
            tool.mouseUp(end, s)
        }
        let small = session(.rectangularMarquee, document: Document(size: .init(width: 512, height: 480)))
        gesture(in: small)
        try #require(!small.activeTool.hasPendingState)
        let expected = try #require(small.document.selection)
        let s = session(.rectangularMarquee)
        let (updates, signal) = AsyncStream<Void>.makeStream()
        s.onInvalidate = { _ in signal.yield() }
        gesture(in: s)
        try #require(s.releasedSelectionTool != nil && s.document.selection == nil)
        for await _ in updates where !s.activeTool.hasPendingState { break }
        #expect(s.history.entries.count == 3)
        #expect(s.document.selection?.bounds == expected.bounds)
        #expect(s.document.selection?.mask.coverage(in: small.document.bounds) == expected.mask)
    }

    @Test(arguments: [false, true])
    func queuedShiftDragAndClickUseThePrecedingResult(native: Bool) throws {
        let doc = native ? Document(size: size, inkFormat: .cmyk16, profile: try .generic()) : Document(size: size)
        let s = session(.rectangularMarquee, document: doc)
        let tool = s.activeTool
        func press(_ x: CGFloat, _ y: CGFloat, _ modifiers: ToolModifiers = []) {
            var e = ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers)
            if native { e.input = CanvasGestureInput(tool: tool.id, format: .cmyk16, context: s) }
            tool.mouseDown(e, s)
        }
        let before = s.history.entries.count
        draw(s)
        press(400, 20, .shift)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 480, y: 60), modifiers: .shift), s)
        press(600, 20)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 600, y: 20)), s)
        press(400, 20, .shift)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 480, y: 60), modifiers: .shift), s)
        try #require(s.document.selection == nil && s.history.entries.count == before)
        s.endPendingToolEdits()
        #expect(s.history.entries.count == before + 4)
        #expect(s.document.selection?.bounds == IntRect(x: 400, y: 20, width: 80, height: 80))
        s.undo()
        #expect(s.document.selection == nil)
        s.undo()
        #expect(s.document.selection?.mask[40, 40] == 255)
        #expect(s.document.selection?.mask[420, 40] == 255)
        #expect(s.document.selection?.mask[420, 80] == 0)
        s.undo()
        #expect(s.document.selection?.bounds == IntRect(x: 20, y: 20, width: 300, height: 200))
    }
}
