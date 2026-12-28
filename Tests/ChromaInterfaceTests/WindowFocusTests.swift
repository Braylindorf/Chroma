import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

/// Keyboard focus in a document window, and presses outside the canvas while the Type tool's inline editor is
/// open. Hosts the real `WorkspaceView` (options bar, palette, canvas, dock, status bar) in an offscreen window
/// and sends mouse events through `NSApp.sendEvent`, so the canvas's event monitor and the views under the
/// press both see them.
@MainActor
@Suite(.serialized) struct WindowFocusTests {
    private func spin() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }

    /// At least a few turns of the run loop: beside the other suites one turn can outlast `seconds`.
    private func pump(_ seconds: Double) async {
        let end = Date().addingTimeInterval(min(seconds, 0.05))
        var turns = 0
        while Date() < end || turns < 6 {
            turns += 1
            spin()
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func pump(until done: () -> Bool, timeout: Double = 5) async {
        _ = await eventually(within: timeout, step: spin, done)
    }

    @MainActor private final class Workspace {
        let app: AppModel
        let session: EditorSession
        let window: NSWindow
        let canvas: CanvasNSView
        init(app: AppModel, session: EditorSession, window: NSWindow, canvas: CanvasNSView) {
            self.app = app; self.session = session; self.window = window; self.canvas = canvas
        }
    }

    /// Keeps its size on any screen. AppKit shrinks a titled window to fit a small one, which moves the panels, and a
    /// press meant for a layer row can then open a menu that waits forever to be closed.
    private final class FixedSizeWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private static func find<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        (v as? T).map { [$0] } ?? v.subviews.flatMap { find(type, in: $0) }
    }

    /// A document window with the default dock (Color panel first, as in the report) and two layers.
    private func openWorkspace(_ body: @MainActor (Workspace) async throws -> Void) async throws {
        _ = NSApplication.shared
        let layout = WorkspaceLayout.shared
        let saved = (layout.groups, layout.hiddenPanels, layout.dockWidth)
        defer { (layout.groups, layout.hiddenPanels, layout.dockWidth) = saved }
        layout.reset()
        layout.show(.color)
        layout.show(.layers)

        let app = AppModel()
        app.openWindow = nil
        app.foregroundColor = .black
        app.toolOptions.vector.fontSize = 40
        var d = ChromaCore.Document(size: IntSize(width: 600, height: 400), background: .white)
        d.layers.append(Layer.pixels("Paint"))
        d.setActiveLayer(d.layers[1].id)
        let session = EditorSession(document: d, name: "Focus", app: app)
        let window = FixedSizeWindow(contentRect: NSRect(x: -6000, y: 0, width: 1440, height: 900),
                                     styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WorkspaceView().environment(session).environment(app))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        var canvas: CanvasNSView?
        await pump(until: {
            canvas = window.contentView.flatMap { Self.find(CanvasNSView.self, in: $0).first }
            return canvas != nil && Self.find(LayersTableView.self, in: window.contentView!).first?.numberOfRows ?? 0 > 0
        })
        await pump(0.2)
        try #require(window.contentLayoutRect.height == 900, "the window was resized")
        try await body(Workspace(app: app, session: session, window: window, canvas: try #require(canvas)))
    }

    private func press(_ type: NSEvent.EventType, at p: NSPoint, in w: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// A full click at a window point, through the application's event dispatch (so the canvas's event monitor
    /// sees it first, as in the app).
    private func click(at p: NSPoint, in w: NSWindow) async {
        let down = press(.leftMouseDown, at: p, in: w), up = press(.leftMouseUp, at: p, in: w)
        NSApp.sendEvent(down)
        if !w.isKeyWindow, let hit = w.contentView?.superview?.hitTest(p), !hit.acceptsFirstMouse(for: down) {
            // A test process is never the active app, so its window takes the press as the click that activates it.
            // Deliver it the way the key window of the active app would.
            hit.mouseDown(with: down)
            hit.mouseUp(with: up)
        } else {
            NSApp.sendEvent(up)
        }
        await pump(0.1)
    }

    /// A press on a text field and its release. Until the release, AppKit keeps every `mouseDown` in the process from its view,
    /// which other suites' windows would be missing.
    private func clickField(at p: NSPoint, in w: NSWindow) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { NSApp.sendEvent(press(type, at: p, in: w)) }
    }

    /// The window a click at `p` opens.
    private func open(at p: NSPoint, in w: NSWindow) async throws -> NSWindow {
        await click(at: p, in: w)
        await pump(until: { w.childWindows?.isEmpty == false })
        return try #require(w.childWindows?.first)
    }

    /// The text view of an open picker, which asks for the keyboard as it appears.
    private func searchField(of picker: NSWindow) async -> NSTextView? {
        await pump(until: { picker.firstResponder is NSTextView })
        return picker.firstResponder as? NSTextView
    }

    /// Opens a new point-text layer with the Type tool, as a click on the canvas does, and types `string`.
    private func startTyping(_ ws: Workspace, _ string: String) async throws -> LayerID {
        ws.session.selectTool(.text)
        let tool = ws.session.tool(for: .text)
        let p = CGPoint(x: 60, y: 120)
        tool.mouseDown(ToolEvent(location: p, viewLocation: p), ws.session)
        tool.mouseUp(ToolEvent(location: p, viewLocation: p), ws.session)
        await pump(until: { ws.canvas.textEditor != nil })
        let editor = try #require(ws.canvas.textEditor)
        for ch in string { editor.insert(String(ch)) }
        #expect(ws.window.firstResponder === editor.view)
        return editor.layerID
    }

    private func text(_ doc: ChromaCore.Document, _ id: LayerID) -> TextContent? {
        if case .text(let t, _)? = doc.layer(id)?.content { return t }
        return nil
    }

    // MARK: Focus

    private func documentWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 300, height: 200),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func emptySession() -> EditorSession {
        EditorSession(document: Document(size: IntSize(width: 4, height: 4)), name: "Empty", app: AppModel())
    }

    @Test func closingADocumentForgetsItsWindow() {
        let registry = SessionWindows.shared
        // Holding every pair keeps the registry's weak references alive, so only its own cleanup can empty it.
        let documents = (0..<20).map { _ in (session: emptySession(), window: documentWindow()) }
        for (session, window) in documents {
            registry.register(window, for: session)
            registry.register(window, for: session) // A tab that moves registers again.
            #expect(registry.window(for: session) === window)
            window.close()
        }
        #expect(documents.filter { registry.window(for: $0.session) != nil }.isEmpty)
    }

    @Test func aLateCloseKeepsTheReplacementWindow() {
        let registry = SessionWindows.shared
        let session = emptySession(), first = documentWindow(), second = documentWindow()
        registry.register(first, for: session)
        registry.register(second, for: session)
        first.close()
        #expect(registry.window(for: session) === second)
        second.close()
        #expect(registry.window(for: session) == nil)
    }

    /// Bug: a new document window opened with the Color panel's saturation/brightness square focused (its ring
    /// drawn, Return / Escape / arrows taken from the tools): AppKit gave focus to the first view in the key-view
    /// loop before the canvas joined the window, and the canvas only claimed focus when nobody held it.
    @Test func documentWindowOpensWithTheCanvasFocused() async throws {
        try await openWorkspace { ws in
            #expect(ws.window.firstResponder === ws.canvas, "first responder: \(String(describing: ws.window.firstResponder))")
            #expect(ws.window.initialFirstResponder === ws.canvas)

            // Focus falling to the window (the view holding it left) returns to the canvas.
            ws.window.makeFirstResponder(nil)
            await pump(until: { ws.window.firstResponder === ws.canvas })
            #expect(ws.window.firstResponder === ws.canvas)

            // A sheet opening and closing, hiding and showing the panels and switching a dock tab leave it there.
            ws.session.activeDialog = .imageSize
            await pump(until: { ws.window.attachedSheet != nil })
            ws.session.activeDialog = nil
            await pump(until: { ws.window.attachedSheet == nil })
            await pump(0.2)
            #expect(ws.window.firstResponder === ws.canvas)
            ws.session.panelsHidden = true
            await pump(0.2)
            ws.session.panelsHidden = false
            await pump(0.2)
            #expect(ws.window.firstResponder === ws.canvas)
            let layout = WorkspaceLayout.shared
            if let g = layout.groups.first(where: { $0.panels.contains(PanelKind.color.rawValue) }),
               let other = layout.visiblePanels(g).first(where: { $0 != .color }) {
                layout.select(other, in: g.id)
                await pump(0.2)
                layout.select(.color, in: g.id)
                await pump(0.2)
            }
            #expect(ws.window.firstResponder === ws.canvas)
        }
    }

    // MARK: The font picker
    // A press in any window of the app closes an open picker, and the other suites press in theirs. So each of these tests
    // runs in a process of its own.

    @Test func fontPickerKeepsEditingAndAppliesTheChosenFamily() async {
        await #expect(processExitsWith: .success) { try await WindowFocusTests().chooseInTheOptionsBar() }
    }

    @Test func propertiesFontPickerChangesTheTextBeingEdited() async {
        await #expect(processExitsWith: .success) { try await WindowFocusTests().chooseInProperties() }
    }

    /// Return right after the last letter, before the picker has the fonts, chooses once they are in.
    @Test func returnBeforeTheFontsAreInChoosesTheTypedFamily() async {
        await #expect(processExitsWith: .success) { try await WindowFocusTests().chooseBeforeTheFontsAreIn() }
    }

    private func chooseBeforeTheFontsAreIn() async throws {
        @MainActor final class Font { var name = "Helvetica" }
        let font = Font()
        let panel = HostedPanel(FontFamilyPicker(fontName: Binding { font.name } set: { font.name = $0 }), size: CGSize(width: 240, height: 80),
                                hasKeyboard: true)
        defer { panel.close() }
        // The fonts come in on the main actor, so they can't before the first `await`.
        #expect(panel.press("Font family"))
        let picker = try #require(panel.popover()).window
        #expect(panel.wait { picker.firstResponder is NSTextView })
        let search = try #require(picker.firstResponder as? NSTextView)
        search.insertText("Baskerville", replacementRange: search.selectedRange())
        search.keyDown(with: try key(36, "\r", in: picker))
        try #require(!FontCatalog.shared.isReady && font.name == "Helvetica")
        #expect(await eventually(step: panel.settle) { panel.window.childWindows?.isEmpty != false })
        #expect(font.name == "Baskerville")
    }

    private func chooseInTheOptionsBar() async throws {
        try await openWorkspace { ws in
            let id = try await startTyping(ws, "Type")
            ws.canvas.textEditor?.setSelection(anchor: 3, head: 1)
            let bar = try #require(Self.find(KeepsTextEditingView.self, in: ws.window.contentView!).first)
            let frame = bar.convert(bar.bounds, to: nil)
            let picker = try await open(at: CGPoint(x: frame.minX + 125, y: frame.midY), in: ws.window)
            #expect((320...400).contains(picker.frame.height))
            #expect(picker.alphaValue == 1)
            #expect(ws.session.textEditingLayerID == id)

            let search = try #require(await searchField(of: picker))
            search.insertText("Baskerville", replacementRange: NSRange(location: NSNotFound, length: 0))
            await pump(until: { FontCatalog.shared.isReady })
            try #require(FontCatalog.shared.isReady)
            await pump(0.1)
            let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: picker.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            // The offscreen test window is inactive, so deliver Return to its field editor.
            search.keyDown(with: enter)
            await pump(until: { ws.window.childWindows?.isEmpty != false })
            try #require(ws.window.childWindows?.isEmpty != false)
            #expect(ws.session.textEditingLayerID == id)
            // Only the selected letters, which stay selected.
            #expect(text(ws.session.document, id)?.runs == [TextRun(range: NSRange(location: 1, length: 2), style: .init(fontName: "Baskerville"))])
            #expect(ws.canvas.textEditor?.anchor == 3 && ws.canvas.textEditor?.head == 1)
            #expect(ws.window.firstResponder === ws.canvas.textEditor?.view)

            let reopened = try await open(at: CGPoint(x: frame.minX + 125, y: frame.midY), in: ws.window)
            let content = try #require(reopened.contentView)
            let input = try #require(Self.find(FontPickerInput.InputView.self, in: content).first)
            #expect(!input.showsKeyboardFocus)
            let tab = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: reopened.windowNumber,
                context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            NSApp.sendEvent(tab)
            #expect(input.showsKeyboardFocus)
            await click(at: CGPoint(x: 90, y: content.bounds.height - 58), in: reopened)
            #expect(!input.showsKeyboardFocus)
            #expect(ws.session.textEditingLayerID == id)
        }
    }

    // MARK: Presses while editing type

    /// Bug: a press in the dock left the inline editor open (only Return or a canvas click ended it). A press on
    /// a layer row now commits the text as one step and then selects that row's layer; nothing is written back.
    @Test func pressOnALayerRowCommitsTheTextThenSelectsTheLayer() async throws {
        try await openWorkspace { ws in
            let s = ws.session
            let background = s.document.layers[0].id
            let id = try await startTyping(ws, "Hello")
            let table = try #require(Self.find(LayersTableView.self, in: ws.window.contentView!).first)
            await pump(0.2)
            let controller = try #require(table.controller)
            // The row the user sees under the pointer while still typing.
            let row = try #require(controller.items.firstIndex(of: .layer(background)))
            let r = table.rect(ofRow: row)
            let p = table.convert(NSPoint(x: r.midX, y: r.midY), to: nil)

            await click(at: p, in: ws.window)

            #expect(s.textEditingLayerID == nil)
            #expect(ws.canvas.textEditor == nil)
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
            #expect(text(s.committedDocument, id)?.string == "Hello")
            #expect(s.document.activeLayerID == background)
            #expect(s.committedDocument.activeLayerID == background)
            #expect(text(s.document, id) == text(s.committedDocument, id))
            // Focus went back to the canvas, not to a panel control.
            #expect(ws.window.firstResponder === ws.canvas)

            s.undo()
            #expect(s.document.layer(id) == nil)
        }
    }

    /// The dock's empty space, the tool palette and the status bar end editing too; the options bar, the
    /// canvas and the title bar don't.
    @Test func whichPressesEndTextEditing() async throws {
        try await openWorkspace { ws in
            let w = ws.window
            let canvasArea = try #require(ws.canvas.container)
            let canvasFrame = canvasArea.convert(canvasArea.bounds, to: nil)
            let optionsBar = try #require(Self.find(KeepsTextEditingView.self, in: w.contentView!).first)
            let barFrame = optionsBar.convert(optionsBar.bounds, to: nil)
            let content = w.contentLayoutRect
            @MainActor func ends(_ p: CGPoint) -> Bool { TextEditingClicks.endsEditing(at: p, in: w, canvasArea: canvasArea) }

            #expect(!ends(CGPoint(x: canvasFrame.midX, y: canvasFrame.midY)), "canvas")
            #expect(!ends(CGPoint(x: barFrame.midX, y: barFrame.midY)), "options bar")
            #expect(!ends(CGPoint(x: content.midX, y: content.maxY + 4)), "title bar")
            #expect(ends(CGPoint(x: canvasFrame.maxX + 40, y: content.midY)), "dock")
            #expect(ends(CGPoint(x: canvasFrame.minX - 10, y: content.midY)), "tool palette")
            #expect(ends(CGPoint(x: canvasFrame.midX, y: content.minY + 4)), "status bar")

            // Through the real event path: a press on the options bar keeps typing going.
            let id = try await startTyping(ws, "Hi")
            await click(at: CGPoint(x: barFrame.minX + 12, y: barFrame.midY), in: w)
            #expect(ws.session.textEditingLayerID == id)
            #expect(ws.canvas.textEditor != nil)

            // A press in the dock's tab strip / empty space ends it with one step.
            await click(at: CGPoint(x: canvasFrame.maxX + 40, y: content.minY + 40), in: w)
            #expect(ws.session.textEditingLayerID == nil)
            #expect(ws.session.history.entries.map(\.name) == ["Open", "Type Layer"])
            #expect(text(ws.session.committedDocument, id)?.string == "Hi")
        }
    }

    /// Bug: a layer rename stayed open after a press in the Layers list's empty space or elsewhere in the dock;
    /// only Return or a canvas click ended it, because those presses don't take keyboard focus from the field.
    @Test func pressOutsideARenameFieldCommitsIt() async throws {
        try await openWorkspace { ws in
            let s = ws.session, w = ws.window
            let table = try #require(Self.find(LayersTableView.self, in: w.contentView!).first)
            let controller = try #require(table.controller)
            let paint = try #require(s.document.activeLayerID)

            @MainActor func rename(to name: String) async throws -> NSTextField {
                controller.beginRename(paint)
                await pump(until: { Self.find(RenameFieldBox.self, in: w.contentView!).first != nil })
                let field = try #require(Self.find(RenameFieldBox.self, in: w.contentView!).first?.field)
                let editor = try #require(field.currentEditor())
                #expect(w.firstResponder === editor)
                editor.string = name
                return field
            }

            // A press inside the field keeps editing.
            let field = try await rename(to: "Sky")
            let inside = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
            // (Only the canvas's press hook: the field editor's own mouseDown would track until a real mouseUp.)
            ws.canvas.pressInWindow(press(.leftMouseDown, at: inside, in: w))
            await pump(0.1)
            #expect(Self.find(RenameFieldBox.self, in: w.contentView!).first != nil)

            // The empty space under the rows, as in the report, commits it.
            let below = table.convert(NSPoint(x: table.bounds.midX, y: table.rect(ofRow: table.numberOfRows - 1).maxY + 40), to: nil)
            await click(at: below, in: w)
            #expect(Self.find(RenameFieldBox.self, in: w.contentView!).first == nil)
            #expect(s.document.layer(paint)?.name == "Sky")
            #expect(s.history.entries.map(\.name) == ["Open", "Rename Layer"])
            // Focus left the field. (In the app it returns to the canvas; this harness delivers the press outside
            // AppKit's mouse dispatch, so the list's no-focus-on-click guard doesn't apply here.)
            #expect(!(w.firstResponder is NSText))

            // So does a press on the tool palette.
            _ = try await rename(to: "Ground")
            let canvasFrame = try #require(ws.canvas.container).convert(ws.canvas.container!.bounds, to: nil)
            await click(at: CGPoint(x: canvasFrame.minX - 10, y: w.contentLayoutRect.midY), in: w)
            #expect(Self.find(RenameFieldBox.self, in: w.contentView!).first == nil)
            #expect(s.document.layer(paint)?.name == "Ground")
        }
    }

    /// The options bar's Type settings changed while editing apply to the selected text, keep the editor
    /// open, and are recorded with the typing in a single step.
    @Test func optionsBarTypeSettingsApplyToTheTextBeingEdited() async throws {
        try await openWorkspace { ws in
            let s = ws.session
            let id = try await startTyping(ws, "Type")
            ws.canvas.textEditor?.selectAll()
            let before = try #require(text(s.document, id))
            s.options.vector.fontName = "Helvetica-Bold"
            s.options.vector.fontSize = 72
            s.options.vector.textAlignment = .center
            ws.app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
            await pump(until: { text(s.document, id)?.color == RGBA(r: 1, g: 0, b: 0) })

            #expect(s.textEditingLayerID == id)
            #expect(ws.canvas.textEditor?.layerID == id)
            let live = try #require(text(s.document, id))
            #expect(live.string == before.string)
            #expect(live.fontName == "Helvetica-Bold")
            #expect(live.fontSize == 72)
            #expect(live.alignment == ChromaCore.TextAlignment.center)
            #expect(live.color == RGBA(r: 1, g: 0, b: 0))
            #expect(s.history.entries.map(\.name) == ["Open"])

            // Typing continues in the new style.
            ws.canvas.textEditor?.move(.documentEnd, extend: false)
            ws.canvas.textEditor?.insert("!")
            #expect(text(s.document, id)?.string == "Type!")
            #expect(text(s.document, id)?.fontName == "Helvetica-Bold")

            s.endTextEditing(commit: true)
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
            #expect(text(s.committedDocument, id)?.fontName == "Helvetica-Bold")
            #expect(text(s.committedDocument, id)?.string == "Type!")
        }
    }

    /// Opening an existing layer set in another font doesn't restyle it: only settings changed while editing apply.
    @Test func openingALayerKeepsItsOwnStyle() async throws {
        try await openWorkspace { ws in
            let s = ws.session
            let id = try await startTyping(ws, "Keep")
            s.endTextEditing(commit: true)
            await pump(0.1)
            s.options.vector.fontName = "Courier"
            await pump(0.1)
            #expect(text(s.document, id)?.fontName != "Courier")
            s.beginTextEditing(layerID: id)
            await pump(until: { ws.canvas.textEditor != nil })
            ws.canvas.textEditor?.insert("s")
            #expect(text(s.document, id)?.fontName != "Courier")
            s.options.vector.textAlignment = .right
            await pump(until: { text(s.document, id)?.alignment == .right })
            #expect(text(s.document, id)?.alignment == .right)
            #expect(text(s.document, id)?.fontName != "Courier")
            s.endTextEditing(commit: true)
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer", "Edit Type Layer"])
        }
    }

    // MARK: The Properties panel while editing type

    /// The panel's Size field (its text is the size), scrolled into view. The panel replaces its fields when an edit
    /// opens, so only one that is still there after a wait counts.
    private func sizeField(_ ws: Workspace, showing size: String) async throws -> NSTextField {
        let panel = try #require(Self.find(PropertiesContentView.self, in: ws.window.contentView!).first)
        @MainActor func current() -> NSTextField? {
            Self.find(NSTextField.self, in: panel).first { $0.isEditable && $0.stringValue == size }
        }
        var settled: NSTextField?
        for _ in 0..<20 where settled == nil {
            await pump(until: { current() != nil })
            guard let field = current() else { break }
            field.scrollToVisible(field.bounds.insetBy(dx: 0, dy: -60))
            await pump(0.1)
            if current() === field { settled = field }
        }
        return try #require(settled, "no Type field reads \(size)")
    }

    private func center(_ v: NSView) -> CGPoint { v.convert(CGPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil) }

    /// Presses the panel's Size field, which takes the keyboard, and types a size.
    private func type(_ size: String, into field: NSTextField, _ ws: Workspace) async throws -> NSTextView {
        clickField(at: center(field), in: ws.window)
        await pump(0.1)
        // An inactive test app's window keeps the press for itself. On a busy machine it can land after the field has the
        // keyboard and take it away again.
        for _ in 0..<20 where field.currentEditor() == nil {
            ws.window.makeFirstResponder(field)
            await pump(0.1)
        }
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        for digit in size { editor.insertText(String(digit), replacementRange: NSRange(location: NSNotFound, length: 0)) }
        await pump(0.1)
        return editor
    }

    private func key(_ code: UInt16, _ characters: String, in w: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: w.windowNumber, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    enum Ending: CaseIterable { case commit, escape, undo }

    /// Bug: pressing a Type control in Properties committed and closed the edit, so its change was a step of its own.
    @Test(arguments: Ending.allCases) func propertiesNumberFieldChangesTheTextBeingEdited(_ ending: Ending) async throws {
        try await openWorkspace { ws in
            let s = ws.session
            WorkspaceLayout.shared.show(.properties)
            let id = try await startTyping(ws, "Type")
            ws.canvas.textEditor?.selectAll()
            let field = try await sizeField(ws, showing: "40")
            let editor = try await type("72", into: field, ws)
            #expect(s.textEditingLayerID == id, "the press kept the editor open")
            #expect(text(s.document, id)?.fontSize == 72, "the change shows at once")
            #expect(text(s.document, id)?.string == "Type", "and keeps what was typed")
            #expect(s.history.entries.map(\.name) == ["Open"])
            editor.keyDown(with: try key(36, "\r", in: ws.window))
            await pump(0.1)
            #expect(s.history.entries.map(\.name) == ["Open"], "Return finishes the number, not the edit")
            let view = try #require(ws.canvas.textEditor?.view, "the edit ended")
            #expect(ws.window.firstResponder === view, "and gives the keyboard back to the text")

            switch ending {
            case .commit:
                ws.canvas.textEditor?.move(.documentEnd, extend: false)
                ws.canvas.textEditor?.insert("!")
                s.endTextEditing(commit: true)
                await pump(0.1)
                #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
                #expect(text(s.committedDocument, id)?.string == "Type!" && text(s.committedDocument, id)?.fontSize == 72)
            case .escape:
                view.keyDown(with: try key(53, "\u{1b}", in: ws.window))
                await pump(0.1)
                #expect(s.document.layer(id) == nil && s.committedDocument.layer(id) == nil)
                #expect(s.history.entries.map(\.name) == ["Open"])
            case .undo:
                view.undo(nil)
                #expect(text(s.document, id)?.fontSize == 40 && text(s.document, id)?.string == "Type")
                await pump(0.1)
                #expect(field.stringValue == "40", "the panel shows the size undo brought back")
                view.undo(nil)
                #expect(text(s.document, id)?.string == "")
            }
        }
    }

    /// The Type controls' area in the panel, with its bottom (or its top) scrolled into view.
    private func typeArea(_ ws: Workspace, top: Bool) async throws -> CGRect {
        let panel = try #require(Self.find(PropertiesContentView.self, in: ws.window.contentView!).first)
        await pump(until: { Self.find(KeepsTextEditingView.self, in: panel).first?.bounds.height ?? 0 > 100 })
        let area = try #require(Self.find(KeepsTextEditingView.self, in: panel).first, "the panel has no area that keeps editing open")
        area.scrollToVisible(CGRect(x: 0, y: top == area.isFlipped ? 0 : area.bounds.maxY - 120, width: 10, height: 120))
        await pump(0.1)
        return area.convert(area.bounds, to: nil)
    }

    /// Clicked controls take the keyboard, and the text gets it back.
    @Test func propertiesControlsLeaveTheKeyboardWithTheText() async throws {
        try await openWorkspace { ws in
            let s = ws.session, w = ws.window
            WorkspaceLayout.shared.show(.properties)
            let id = try await startTyping(ws, "Type")
            s.endTextEditing(commit: true)
            await pump(0.1)
            s.beginTextEditing(layerID: id)
            await pump(until: { ws.canvas.textEditor != nil })
            let editor = try #require(ws.canvas.textEditor)
            editor.insert("!")
            editor.selectAll()
            /// `click(at:)`, with the release seen by the event monitors as well.
            @MainActor func click(_ p: CGPoint) async throws {
                let down = press(.leftMouseDown, at: p, in: w), up = press(.leftMouseUp, at: p, in: w)
                NSApp.sendEvent(down)
                let hit = try #require(w.contentView?.superview?.hitTest(p))
                hit.mouseDown(with: down)
                #expect(w.firstResponder !== editor.view, "the control took the keyboard")
                NSApp.sendEvent(up)
                hit.mouseUp(with: up)
                await pump(0.1)
            }

            // Underline is the first checkbox, in the row above Smooth edges.
            let area = try await typeArea(ws, top: false)
            try await click(CGPoint(x: area.minX + 8, y: area.minY + 46))
            #expect(s.textEditingLayerID == id)
            #expect(text(s.document, id)?.isUnderlined == true && text(s.document, id)?.string == "Type!")
            #expect(w.firstResponder === editor.view)

            // A click on the Size slider, whose track is under the field's row.
            let row = try await sizeField(ws, showing: "40")
            let r = row.convert(row.bounds, to: nil)
            try await click(CGPoint(x: r.minX - 40, y: r.midY - 23))
            #expect(s.textEditingLayerID == id && w.firstResponder === editor.view)

            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
            s.endTextEditing(commit: true)
            #expect(text(s.committedDocument, id)?.isUnderlined == true)
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer", "Edit Type Layer"])
        }
    }

    private func chooseInProperties() async throws {
        try await openWorkspace { ws in
            let s = ws.session
            WorkspaceLayout.shared.show(.properties)
            let id = try await startTyping(ws, "Type")
            ws.canvas.textEditor?.selectAll()
            let area = try await typeArea(ws, top: true)
            // The Font row is the first under the Character title.
            let picker = try await open(at: CGPoint(x: area.maxX - 60, y: area.maxY - 36), in: ws.window)
            await pump(until: { FontCatalog.shared.isReady })
            let search = try #require(await searchField(of: picker))
            search.insertText("Baskerville", replacementRange: NSRange(location: NSNotFound, length: 0))
            await pump(0.1)
            search.keyDown(with: try key(36, "\r", in: picker))
            await pump(until: { ws.window.childWindows?.isEmpty != false })
            #expect(s.textEditingLayerID == id)
            #expect(text(s.document, id)?.fontName == "Baskerville" && text(s.document, id)?.string == "Type")
            #expect(ws.window.firstResponder === ws.canvas.textEditor?.view)
            ws.canvas.textEditor?.view.undo(nil)
            #expect(text(s.document, id)?.fontName != "Baskerville" && text(s.document, id)?.string == "Type")
            #expect(s.history.entries.map(\.name) == ["Open"])
        }
    }

    /// The options bar and Properties show and change the same text: a change in one isn't lost to the other.
    @Test func propertiesKeepsWhatTheOptionsBarChanged() async throws {
        try await openWorkspace { ws in
            let s = ws.session
            WorkspaceLayout.shared.show(.properties)
            let id = try await startTyping(ws, "Type")
            ws.canvas.textEditor?.selectAll()
            s.options.vector.textAlignment = .right
            s.options.vector.fontSize = 60
            await pump(until: { text(s.document, id)?.fontSize == 60 })
            let field = try await sizeField(ws, showing: "60")
            _ = try await type("72", into: field, ws)
            #expect(text(s.document, id)?.alignment == ChromaCore.TextAlignment.right)
            #expect(text(s.document, id)?.fontSize == 72)
            #expect(s.textEditingLayerID == id)
        }
    }

    /// Only the Type controls keep the editor open, and only where they show.
    @Test func restOfThePropertiesPanelStillCommits() async throws {
        try await openWorkspace { ws in
            let s = ws.session, w = ws.window
            WorkspaceLayout.shared.show(.properties)
            let id = try await startTyping(ws, "Type")
            let field = try await sizeField(ws, showing: "40")
            let panel = try #require(Self.find(PropertiesContentView.self, in: w.contentView!).first)
            let clip = try #require(panel.enclosingScrollView?.contentView)
            let area = try #require(ws.canvas.container)
            @MainActor func ends(_ p: CGPoint) -> Bool { TextEditingClicks.endsEditing(at: p, in: w, canvasArea: area) }
            #expect(!ends(center(field)), "a Type control")

            // Scrolled away, the Type controls lie behind the panel above or below; presses there are for that panel.
            let shown = clip.convert(clip.bounds, to: nil)
            for end in [0, panel.bounds.maxY - clip.bounds.height] {
                clip.scroll(to: CGPoint(x: 0, y: max(end, 0)))
                await pump(0.05)
                #expect(ends(CGPoint(x: shown.midX, y: shown.maxY + 20)), "above the panel")
                #expect(ends(CGPoint(x: shown.midX, y: shown.minY - 20)), "below the panel")
            }

            panel.widthField.scrollToVisible(panel.widthField.bounds)
            await pump(0.1)
            #expect(s.textEditingLayerID == id)
            clickField(at: center(panel.widthField), in: w)
            await pump(0.1)
            #expect(s.textEditingLayerID == nil, "the Canvas section isn't part of the Type editor")
            #expect(s.history.entries.map(\.name) == ["Open", "Type Layer"])
        }
    }
}
