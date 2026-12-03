import AppKit
import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// A document's canvas beside the Properties editor of its active layer, with the dialogs as sheets. Events go through
/// `NSApp.sendEvent`, so the app's event monitors, a sheet's block and the views under the pointer all see them.
@MainActor
final class CanvasBesidePanel {
    private struct Root: View {
        @Bindable var session: EditorSession
        var editor: Editor
        var body: some View {
            HStack(spacing: 0) {
                CanvasView(session: session)
                if editor.isShown { ScrollView { KindEditor(model: session.layerRows) }.frame(width: 320) }
            }
            .sheet(item: $session.activeDialog) { request in
                DialogHost(request: request).environment(session).environment(session.app)
            }
            .environment(session).environment(session.app)
        }
    }

    @Observable final class Editor { var isShown = true }

    let session: EditorSession
    let editor = Editor()
    let panel: HostedPanel
    let canvas: CanvasNSView

    init(_ document: ChromaCore.Document, app: AppModel = AppModel()) throws {
        session = EditorSession(document: document, name: "Canvas", app: app)
        panel = HostedPanel(Root(session: session, editor: editor), size: CGSize(width: 900, height: 700))
        let host = panel.host
        func find(_ view: NSView) -> CanvasNSView? { view as? CanvasNSView ?? view.subviews.lazy.compactMap(find).first }
        for _ in 0..<50 where (find(host)?.bounds.width ?? 0) < 100 { panel.settle() }
        canvas = try #require(find(host))
    }

    func close() { panel.close() }

    /// Runs the interface until `done`, which may depend on work off the main thread.
    func wait(until done: () -> Bool) async -> Bool { await eventually(step: panel.settle, done) }

    /// Time for anything that is still on its way to arrive.
    func pause() async {
        for _ in 0..<12 {
            panel.settle()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func windowPoint(_ document: CGPoint) -> CGPoint {
        canvas.convert(session.viewport.documentToView(document, viewSize: canvas.bounds.size), to: nil)
    }

    func send(_ type: NSEvent.EventType, at document: CGPoint, _ modifiers: NSEvent.ModifierFlags = []) {
        NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: windowPoint(document), modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
    }

    /// A click in the middle of a pixel.
    func click(_ x: Int, _ y: Int, _ modifiers: NSEvent.ModifierFlags = []) {
        let point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
        send(.leftMouseDown, at: point, modifiers)
        send(.leftMouseUp, at: point, modifiers)
    }

    /// Whether a click reaches the active tool, which must be the Polygonal Lasso with nothing begun.
    func toolTakesClick(_ x: Int, _ y: Int) -> Bool {
        click(x, y)
        defer { session.activeTool.cancelPending(session) }
        return session.pendingTool(for: .polygonalLasso) != nil
    }

    func pressEscape(in window: NSWindow? = nil) {
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: (window ?? panel.window).windowNumber, context: nil, characters: "\u{1b}",
                                         charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!)
    }

    func openDialog(_ request: DialogRequest) async throws -> HostedPanel {
        session.activeDialog = request
        #expect(await wait { self.panel.window.attachedSheet != nil })
        return HostedPanel(reading: try #require(panel.window.attachedSheet))
    }
}
