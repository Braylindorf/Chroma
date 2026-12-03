import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The Properties panel for a document with artboards, with the options bar's Artboard controls beside it. Both are
/// hosted offscreen and used through their accessibility elements.
@MainActor
final class ArtboardPanel {
    static let edges = ["Artboard X", "Artboard Y", "Artboard width", "Artboard height"]

    let session: EditorSession
    let prefs = CanvasPreferences(defaults: TestDefaults.make("artboards"))
    let panel: HostedPanel
    let bar: HostedPanel

    init(_ document: ChromaCore.Document, tool: ToolID = .artboard) throws {
        let app = AppModel()
        app.openWindow = nil
        session = EditorSession(document: document, name: "Boards", app: app)
        session.setActiveTool(tool)
        let controller = PropertiesController(session: session, app: app, prefs: prefs)
        panel = HostedPanel(Host(controller: controller), size: CGSize(width: 300, height: 900), hasKeyboard: true)
        bar = HostedPanel(OptionsBar().environment(session).environment(app), size: CGSize(width: 1600, height: OptionMetrics.barHeight),
                          hasKeyboard: true)
        _ = panel.wait { panel.elements.contains { $0.label == "Canvas" } }
        for _ in 0..<5 { panel.settle() }
    }

    private struct Host: NSViewRepresentable {
        let controller: PropertiesController
        func makeNSView(context: Context) -> PropertiesPanelView { controller.makeView() }
        func updateNSView(_ view: PropertiesPanelView, context: Context) {}
    }

    func close() {
        bar.close()
        panel.close()
    }

    /// Fails with the missing control's name rather than waiting for each of its values in turn.
    func requireSection() throws {
        guard panel.field("Artboard X") != nil else { throw Missing(description: "Properties has no field called Artboard X") }
    }
    private struct Missing: Error, CustomStringConvertible { let description: String }

    // MARK: The document

    func board(_ id: LayerID) -> Artboard? { session.document.layer(id)?.artboard }
    /// The steps Undo would go back through.
    var steps: [String] { session.history.entries.prefix(session.history.currentIndex + 1).dropFirst().map(\.name) }

    // MARK: Properties

    func type(_ text: String?, into field: String) -> Bool { panel.type(text, into: field) }

    /// Puts a number in a field and leaves the insertion point there.
    func typeWithoutLeaving(_ text: String, into name: String) -> Bool { typeWithoutLeaving(text, into: name, in: panel) }
    func typeWithoutLeaving(_ text: String, into name: String, in panel: HostedPanel) -> Bool {
        guard let field = (panel.field(name)?.node as? NSCell)?.controlView as? NSTextField,
              panel.wait(until: { field.window != nil }), panel.window.makeFirstResponder(field),
              let editor = field.currentEditor() as? NSTextView else { return false }
        panel.settle()
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        panel.settle()
        return true
    }

    func text(_ field: String) -> String? { panel.field(field).map { $0.value.trimmingCharacters(in: .whitespaces) } }

    func reads(_ field: String, _ text: String) -> Bool { panel.wait { self.text(field) == text } }

    /// The four fields, in whole pixels.
    func reads(_ rect: IntRect) -> Bool {
        panel.wait { Self.edges.map { self.text($0) } == [rect.x, rect.y, rect.width, rect.height].map { "\($0) px" } }
    }

    /// A menu, found by its name or (the options bar's unnamed ones) by its help.
    func menu(_ name: String, in panel: HostedPanel) -> HostedPanel.Element? {
        panel.elements.first { [.popUpButton, .menuButton].contains($0.role) && ($0.label == name || $0.help == name) }
    }

    /// Chooses an item. False when the menu or the item isn't there or can't be used. The menus are built from the same
    /// views without showing them, so running the tests opens nothing on the screen.
    func choose(_ title: String, from name: String, in panel: HostedPanel) -> Bool {
        guard menu(name, in: panel)?.isEnabled == true else { return false }
        let root: NSMenu
        if panel === bar {
            root = NSHostingMenu(rootView: ArtboardControls().environment(session).environment(session.app))
        } else if let layer = session.document.activeLayer {
            root = NSHostingMenu(rootView: PropertiesEditors.content(for: layer).environment(session).environment(session.app).environment(prefs))
        } else { return false }
        root.update()
        guard let item = root.items.first(where: { $0.submenu != nil && ($0.title == name || $0.toolTip == name) }), item.isEnabled,
              let choices = item.submenu else { return false }
        choices.update()
        let index = choices.indexOfItem(withTitle: title)
        guard index >= 0, choices.items[index].isEnabled else { return false }
        choices.performActionForItem(at: index)
        for _ in 0..<3 { panel.settle() }
        return true
    }
    func choose(_ title: String, from name: String) -> Bool { choose(title, from: name, in: panel) }

    /// What the board's color well says its color is.
    func well(in panel: HostedPanel) -> String? { panel.button("Artboard Background Color").map(panel.value(of:)) }

    // MARK: Agreement

    /// Whether the options bar shows the same board as Properties, and what the two say when they don't.
    var agreement: (Bool, String) {
        func facts() -> ([String?], [String?]) {
            let mine = [text("Artboard width"), text("Artboard height"), menu("Size", in: panel)?.value, menu("Orientation", in: panel)?.value,
                        menu("Background", in: panel)?.value, well(in: panel)]
            let theirs = ["W", "H"].map { name in bar.field(name).map { $0.value.replacingOccurrences(of: "px", with: " px").replacingOccurrences(of: "  ", with: " ") } }
                // Its size, orientation and background menus, in that order. Only the first has a name.
                + bar.elements.filter { [.popUpButton, .menuButton].contains($0.role) }.map { $0.value } + [well(in: bar)]
            return (mine, theirs)
        }
        let same = panel.wait { bar.settle(); let (a, b) = facts(); return a == b && !a.contains { $0 == nil } }
        let (a, b) = facts()
        return (same, "Properties \(a) and the options bar \(b)")
    }
}

/// The modes and depths artboards work in.
enum ArtboardModes {
    static let all: [(ColorMode, BitDepth)] = [(.rgb, .eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight), (.grayscale, .sixteen),
                                               (.lab, .eight), (.lab, .sixteen), (.bitmap, .one)]
}
