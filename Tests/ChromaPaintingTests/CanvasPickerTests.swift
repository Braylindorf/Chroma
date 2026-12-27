import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

/// The reusable picker on its own: what it reports, what it keeps from the tool, and how it ends.
/// The clicks go through the whole app and close any popover another suite has open, so each test runs in a process of
/// its own.
@Suite(.serialized) struct CanvasPickerTests {
    @Test(arguments: [false, true]) func reportsPressesDragsAndModifiersInDocumentPoints(sheet: Bool) async {
        await #expect(processExitsWith: .success) { [sheet = sheet as Bool] in
            try await CanvasPickerChecks().reportsPressesDragsAndModifiersInDocumentPoints(sheet: sheet)
        }
    }

    @Test(arguments: [false, true]) func showsItsCursorAndNoToolOutline(sheet: Bool) async {
        await #expect(processExitsWith: .success) { [sheet = sheet as Bool] in
            try await CanvasPickerChecks().showsItsCursorAndNoToolOutline(sheet: sheet)
        }
    }

    @Test func endsOnEscapeBeforeTheToolSeesTheKey() async {
        await #expect(processExitsWith: .success) {
            try await CanvasPickerChecks().endsOnEscapeBeforeTheToolSeesTheKey()
        }
    }

    @Test func endsWhenWhatItWasStartedForChanges() async {
        await #expect(processExitsWith: .success) {
            try await CanvasPickerChecks().endsWhenWhatItWasStartedForChanges()
        }
    }

    /// A click can arrive before observation reports the change.
    @Test func aClickRightAfterAToolChangeGoesToTheTool() async {
        await #expect(processExitsWith: .success) {
            try await CanvasPickerChecks().aClickRightAfterAToolChangeGoesToTheTool()
        }
    }

    @Test func aSecondPickerReplacesTheFirst() async {
        await #expect(processExitsWith: .success) {
            try await CanvasPickerChecks().aSecondPickerReplacesTheFirst()
        }
    }
}

@MainActor private struct CanvasPickerChecks {
    private func open() throws -> CanvasBesidePanel {
        let layers = [Layer.pixels("One"), Layer.pixels("Two")]
        var document = Document(size: IntSize(width: 40, height: 30), layers: layers)
        document.setActiveLayer(layers[1].id)
        return try CanvasBesidePanel(document)
    }

    private final class Log {
        var events: [CanvasPicker.Event] = []
        var ends = 0
    }

    private func pick(_ view: CanvasBesidePanel) -> (CanvasPicker, Log) {
        let log = Log()
        return (CanvasPicker(on: view.session) { log.events.append($0) } onEnd: { log.ends += 1 }, log)
    }

    func reportsPressesDragsAndModifiersInDocumentPoints(sheet: Bool) async throws {
        let view = try open()
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        // The tool would take this click, which is what makes its silence below mean something.
        view.click(5, 5)
        #expect(session.pendingTool(for: .polygonalLasso) != nil)
        session.activeTool.cancelPending(session)

        if sheet { _ = try await view.openDialog(.canvasSize) }
        let history = session.history.entries.count
        let (picker, log) = pick(view)
        view.send(.leftMouseDown, at: CGPoint(x: 10.5, y: 7.5), .shift)
        view.send(.leftMouseDragged, at: CGPoint(x: 20.5, y: 9.5), [.shift, .option])
        view.send(.leftMouseDragged, at: CGPoint(x: -3.5, y: 9.5))
        view.send(.leftMouseUp, at: CGPoint(x: 21.5, y: 8.5), .command)
        #expect(log.events.map(\.phase) == [.began, .moved, .moved, .ended])
        #expect(log.events.map(\.pixel) == [IntPoint(x: 10, y: 7), IntPoint(x: 20, y: 9), IntPoint(x: -4, y: 9), IntPoint(x: 21, y: 8)])
        #expect(log.events.map(\.modifiers) == [.shift, [.shift, .option], [], .command])
        #expect(session.pendingTool(for: .polygonalLasso) == nil && session.document.selection == nil)
        #expect(session.history.entries.count == history && session.activeToolID == .polygonalLasso)
        #expect(log.ends == 0 && session.canvasPicker === picker, "it stays on")

        picker.end()
        picker.end()
        #expect(log.ends == 1 && session.canvasPicker == nil)
        view.click(12, 12)
        #expect(log.events.count == 4)
        #expect((session.pendingTool(for: .polygonalLasso) != nil) == !sheet, "the tool has the canvas back, except under a sheet")
        if sheet { session.activeDialog = nil; _ = await view.wait { view.panel.window.attachedSheet == nil } }
    }

    func showsItsCursorAndNoToolOutline(sheet: Bool) async throws {
        let view = try open()
        defer { view.close() }
        view.session.selectTool(.brush)
        if sheet { _ = try await view.openDialog(.canvasSize) }
        let (picker, _) = pick(view)
        let inside = CGPoint(x: 10.5, y: 10.5)
        if sheet {
            view.send(.mouseMoved, at: inside)
        } else {
            view.canvas.pointerHovered(at: view.canvas.convert(view.windowPoint(inside), from: nil))
            view.canvas.updateCursor()
        }
        #expect(NSCursor.current === CanvasCursors.eyedropper)
        view.canvas.refreshOverlay()
        #expect(view.canvas.overlay.content.brush == nil)
        picker.end()
        #expect(NSCursor.current !== CanvasCursors.eyedropper)
        if !sheet { #expect(view.canvas.overlay.content.brush != nil, "the brush outline returns") }
        if sheet { view.session.activeDialog = nil; _ = await view.wait { view.panel.window.attachedSheet == nil } }
    }

    func endsOnEscapeBeforeTheToolSeesTheKey() async throws {
        let view = try open()
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        view.click(5, 5)
        let (_, log) = pick(view)
        view.pressEscape()
        #expect(log.ends == 1 && session.canvasPicker == nil)
        #expect(session.pendingTool(for: .polygonalLasso) != nil, "Escape went to the picker")

        // With a sheet, the first Escape ends the picker and the dialog stays.
        session.activeTool.cancelPending(session)
        let dialog = try await view.openDialog(.canvasSize)
        let (_, second) = pick(view)
        view.pressEscape(in: dialog.window)
        await view.pause()
        #expect(second.ends == 1 && session.activeDialog != nil)
        session.activeDialog = nil
        _ = await view.wait { view.panel.window.attachedSheet == nil }
    }

    func endsWhenWhatItWasStartedForChanges() async throws {
        let view = try open()
        let session = view.session
        let changes: [(String, () -> Void)] = [
            ("tool", { session.selectTool(.brush) }),
            ("layer", { session.selectLayer(session.document.layers[0].id) }),
            ("document", { session.app.activeSession = EditorSession(document: Document(size: IntSize(width: 4, height: 4)), name: "Other", app: session.app) }),
            ("dialog", { session.activeDialog = .canvasSize }),
            ("dialog closed", { session.activeDialog = nil }),
            ("window", { view.close() }),
        ]
        session.selectTool(.polygonalLasso)
        for (name, change) in changes {
            session.app.activeSession = session
            let (_, log) = pick(view)
            change()
            #expect(await view.wait { log.ends == 1 }, "\(name)")
            #expect(session.canvasPicker == nil && log.events.isEmpty, "\(name)")
        }
    }

    func aClickRightAfterAToolChangeGoesToTheTool() throws {
        let view = try open()
        defer { view.close() }
        let (_, log) = pick(view)
        view.session.selectTool(.polygonalLasso)
        view.click(8, 8)
        #expect(log.events.isEmpty && log.ends == 1)
        #expect(view.session.pendingTool(for: .polygonalLasso) != nil)
    }

    func aSecondPickerReplacesTheFirst() throws {
        let view = try open()
        defer { view.close() }
        let (_, first) = pick(view)
        let (second, log) = pick(view)
        #expect(first.ends == 1 && view.session.canvasPicker === second)
        view.click(3, 3)
        #expect(first.events.isEmpty && log.events.count == 2)
        second.end()
    }
}
