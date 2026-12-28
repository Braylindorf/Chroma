// History panel: the document's snapshots when it has any, its undo steps, and the footer.
//
// Observation: the panel body reads nothing that a step changes. The steps read `session.historyRevision`; the snapshots
// and the footer read `session.snapshots`, which only adding, renaming or deleting one writes.
import AppKit
import ChromaCore
import SwiftUI

public struct HistoryPanel: View {
    @State private var selected: HistorySnapshot.ID?
    public init() {}

    public var body: some View {
        let _ = PerfSignpost.panels.emitEvent("HistoryPanel.body")
        VStack(spacing: 0) {
            SnapshotsSection(selected: $selected)
            HistorySteps()
            Rectangle().fill(Theme.line).frame(height: 1)
            HistoryFooter(selected: $selected)
                .padding(.horizontal, Theme.space1)
                .padding(.vertical, Theme.space1)
        }
        .background(Theme.surface)
    }
}

// MARK: - Snapshots

/// The snapshots, pinned above the steps in at most half the space. Clicking one restores it. With the keyboard, ↑ and ↓
/// select, Space restores, Return renames and Delete deletes, so moving through them changes nothing.
private struct SnapshotsSection: View {
    @Binding var selected: HistorySnapshot.ID?
    @Environment(EditorSession.self) private var session
    @State private var renaming: HistorySnapshot.ID?
    @FocusState private var focused: Bool

    var body: some View {
        let rows = session.snapshots.all.map { SnapshotName(id: $0.id, name: $0.name) }
        if !rows.isEmpty {
            Text("Snapshots")
                .font(Theme.textLabel)
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.space2)
                .padding(.top, Theme.space2)
                .accessibilityAddTraits(.isHeader)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            SnapshotRow(snapshot: row, isSelected: row.id == selected, isRenaming: row.id == renaming, session: session,
                                        selected: $selected, renaming: $renaming)
                                .equatable()
                                .id(row.id)
                        }
                    }
                    .padding(.vertical, Theme.space1)
                }
                .modifier(ReturnsKeyboard(session: session, isFocused: focused))
                .frame(maxHeight: CGFloat(rows.count) * Theme.rowHeight + 2 * Theme.space1)
                .onChange(of: selected) { _, id in if let id { proxy.scrollTo(id) } }
            }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .overlay(Rectangle().strokeBorder(Theme.fg, lineWidth: 2).opacity(focused && renaming == nil ? 1 : 0).allowsHitTesting(false))
            .onKeyPress(keys: [.upArrow, .downArrow, .space, .return, .backspace, .deleteForward]) { press in
                guard renaming == nil else { return .ignored }
                key(press.key, in: rows)
                return .handled
            }
            .accessibilityLabel("Snapshots")
            Rectangle().fill(Theme.line).frame(height: 1)
        }
    }

    private func key(_ key: KeyEquivalent, in rows: [SnapshotName]) {
        let i = rows.firstIndex { $0.id == selected }
        switch key {
        case .upArrow: selected = rows[max((i ?? rows.count) - 1, 0)].id
        case .downArrow: selected = rows[min((i ?? -1) + 1, rows.count - 1)].id
        case .space: if let i { session.restoreSnapshot(rows[i].id) }
        case .return: if let i { renaming = rows[i].id }
        default: if let i { session.deleteSnapshot(rows[i].id) }
        }
    }
}

/// A press in a list gives the list the keyboard, whose keys would then act on the list instead of the canvas. The canvas
/// gets it back at once, and again when the press ends. A name being typed keeps it.
private struct ReturnsKeyboard: ViewModifier {
    let session: EditorSession
    /// Whether the list has the keyboard.
    let isFocused: Bool
    @GestureState private var isPressed = false

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(DragGesture(minimumDistance: 0).updating($isPressed) { _, pressed, _ in pressed = true }
                .onEnded { _ in giveBack() })
            // The list takes the keyboard some time after the press begins.
            .onChange(of: isPressed && isFocused) { _, taken in if taken { giveBack() } }
    }

    private func giveBack() {
        guard !TextResponder.isText((session.canvasHost as? CanvasNSView)?.window?.firstResponder) else { return }
        CanvasFocus.restore(in: session)
    }
}

/// What a row shows. The panel never holds a snapshot's document, so a deleted one's pixels go at once.
private struct SnapshotName: Identifiable, Equatable {
    let id: HistorySnapshot.ID
    var name: String
}

private struct SnapshotRow: View, Equatable {
    let snapshot: SnapshotName
    let isSelected: Bool
    let isRenaming: Bool
    let session: EditorSession
    @Binding var selected: HistorySnapshot.ID?
    @Binding var renaming: HistorySnapshot.ID?
    @State private var hovering = false

    static func == (a: Self, b: Self) -> Bool {
        a.snapshot == b.snapshot && a.isSelected == b.isSelected && a.isRenaming == b.isRenaming && a.session === b.session
    }

    var body: some View {
        HStack(spacing: Theme.space2) {
            Image(systemName: "camera")
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
                .frame(width: 16)
                .accessibilityHidden(true)
            if isRenaming {
                SnapshotNameField(name: snapshot.name) { name in
                    if let name { session.renameSnapshot(snapshot.id, to: name) }
                    if renaming == snapshot.id { renaming = nil }
                }
            } else {
                Text(snapshot.name).font(Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight)
        .background(isSelected ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .modifier(SnapshotActions(isRenaming: isRenaming, isSelected: isSelected, select: select, restore: restore, rename: rename,
                                  newDocument: { session.newDocument(from: .snapshot(snapshot.id)) },
                                  delete: { session.deleteSnapshot(snapshot.id) }))
    }

    /// A click gives the list the keyboard. Delete would then delete the snapshot instead of acting on the canvas.
    private func select() {
        CanvasFocus.restore(in: session)
        selected = snapshot.id
        // Another row's name field that has yet to appear would take the keyboard after this click.
        if renaming != snapshot.id { renaming = nil }
    }
    private func restore() { session.restoreSnapshot(snapshot.id) }
    private func rename() {
        select()
        renaming = snapshot.id
    }
}

/// A click on a row that counts however long the button is down, if it is let go on the row. A tap has a time limit.
private func click(in size: CGSize, _ action: @escaping () -> Void) -> some Gesture {
    DragGesture(minimumDistance: 0).onEnded { if CGRect(origin: .zero, size: size).contains($0.location) { action() } }
}

/// Clicks, the context menu and the same actions for assistive apps. A row being renamed has only its field.
private struct SnapshotActions: ViewModifier {
    var isRenaming: Bool
    var isSelected: Bool
    var select: () -> Void
    var restore: () -> Void
    var rename: () -> Void
    var newDocument: () -> Void
    var delete: () -> Void
    @State private var size = CGSize.zero

    func body(content: Content) -> some View {
        if isRenaming {
            content
        } else {
            content
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                // A double-click renames without restoring first, so a click restores when no second one follows. By then the
                // selection and the keyboard may have moved on, and the restore leaves them alone.
                .gesture(TapGesture(count: 2).onEnded(rename).exclusively(before: click(in: size, restore)))
                // A press gives the list the keyboard, so its end selects and gives it back at once, however long it was and
                // wherever it ends. Placed before the taps, this would keep them from ending.
                .simultaneousGesture(DragGesture(minimumDistance: 0).onEnded { _ in select() })
                .help("Click to restore this snapshot. Double-click to rename it.")
                .contextMenu {
                    Button("Rename", action: rename)
                    Button("New Document from Snapshot", action: newDocument)
                    Divider()
                    Button("Delete", action: delete)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction {
                    select()
                    restore()
                }
                .accessibilityAction(named: "Rename", rename)
                .accessibilityAction(named: "New Document from Snapshot", newDocument)
                .accessibilityAction(named: "Delete", delete)
        }
    }
}

/// A snapshot's name being edited, in the Layers list's rename field. Return or leaving the field keeps it; Escape
/// doesn't. After Return or Escape the keyboard goes back to where it was.
private struct SnapshotNameField: NSViewRepresentable {
    let name: String
    let end: (String?) -> Void

    func makeNSView(context: Context) -> SnapshotNameBox { SnapshotNameBox(name: name, end: end) }
    func updateNSView(_ view: SnapshotNameBox, context: Context) {}
}

private final class SnapshotNameBox: NSView, NSTextFieldDelegate {
    private let box = RenameFieldBox(label: "Snapshot name")
    private var end: ((String?) -> Void)?
    private weak var responderBefore: NSResponder?

    init(name: String, end: @escaping (String?) -> Void) {
        self.end = end
        super.init(frame: .zero)
        box.field.stringValue = name
        box.field.toolTip = "Return keeps the name. Escape cancels."
        box.field.delegate = self
        addSubview(box)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        box.frame = CGRect(x: 0, y: ((bounds.height - 22) / 2).rounded(), width: bounds.width, height: 22)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // Not while SwiftUI is still adding the view.
        RunLoop.main.perform { [weak self] in MainActor.assumeIsolated { self?.takeKeyboard() } }
    }
    private func takeKeyboard() {
        guard let window, end != nil, box.field.currentEditor() == nil else { return }
        responderBefore = window.firstResponder
        window.makeFirstResponder(box.field)
        box.field.currentEditor()?.selectAll(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard [#selector(cancelOperation(_:)), #selector(insertNewline(_:))].contains(selector) else { return false }
        let back = responderBefore
        finish(selector == #selector(insertNewline(_:)) ? box.field.stringValue : nil)
        if let window, let back, back !== window { window.makeFirstResponder(back) }
        return true
    }
    func controlTextDidEndEditing(_ obj: Notification) { finish(box.field.stringValue) }

    private func finish(_ name: String?) {
        let end = end
        self.end = nil
        end?(name)
    }
}

// MARK: - Steps

private struct HistorySteps: View {
    @Environment(EditorSession.self) private var session
    @FocusState private var focused: Bool

    var body: some View {
        let _ = session.historyRevision
        let history = session.history
        let current = history.currentIndex
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(history.entries.enumerated()), id: \.element.id) { i, e in
                        HistoryRow(name: e.name, index: i, isFirst: i == 0, isCurrent: i == current, isFuture: i > current) {
                            session.jumpToHistory(i)
                        } newDocument: { [id = e.id] in
                            session.newDocument(from: .step(id))
                        }
                        // Rows compare by content, so a new step re-renders only the rows whose state changed.
                        .equatable()
                        .id(e.id)
                    }
                }
                .padding(.vertical, Theme.space1)
            }
            .modifier(ReturnsKeyboard(session: session, isFocused: focused))
            .onChange(of: current) { _, i in
                if let e = history.entries[safe: i] { proxy.scrollTo(e.id) }
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .overlay(Rectangle().strokeBorder(Theme.fg, lineWidth: 2).opacity(focused ? 1 : 0).allowsHitTesting(false))
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            let n = clamp(current + (press.key == .upArrow ? -1 : 1), 0, history.entries.count - 1)
            if n != current { session.jumpToHistory(n) }
            return .handled
        }
        .accessibilityLabel("History")
    }
}

private struct HistoryRow: View, Equatable {
    var name: String
    var index: Int
    var isFirst: Bool
    var isCurrent: Bool
    var isFuture: Bool
    var action: () -> Void
    var newDocument: () -> Void
    @State private var hovering = false
    @State private var size = CGSize.zero

    static func == (a: Self, b: Self) -> Bool {
        a.name == b.name && a.index == b.index && a.isFirst == b.isFirst && a.isCurrent == b.isCurrent && a.isFuture == b.isFuture
    }

    var body: some View {
        HStack(spacing: Theme.space2) {
            Image(systemName: isFirst ? "photo" : "circle.fill")
                .font(.system(size: isFirst ? 12 : 5))
                .foregroundStyle(isCurrent ? Theme.accent : Theme.muted)
                .frame(width: 16)
            Text(name)
                .font(Theme.textBody)
                .foregroundStyle(isFuture ? Theme.muted : Theme.fg)
                .italic(isFuture)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight)
        .background(isCurrent ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .gesture(click(in: size, action))
        .contextMenu { Button("New Document from Step", action: newDocument) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(isFuture ? "Undone. Choose to redo up to this step." : "Choose to go back to this step.")
        .accessibilityAction { action() }
        .accessibilityAction(named: "New Document from Step", newDocument)
    }
}

// MARK: - Footer

private struct HistoryFooter: View {
    @Binding var selected: HistorySnapshot.ID?
    @Environment(EditorSession.self) private var session

    var body: some View {
        let snapshot = selected.flatMap { session.snapshots[$0] }
        let deleteReason = session.snapshots.isEmpty ? "There are no snapshots." : snapshot == nil ? "Select a snapshot to delete it." : nil
        HStack(spacing: Theme.space1) {
            Button { selected = session.takeSnapshot() } label: { Image(systemName: "camera") }
                .buttonStyle(ChromaIconButtonStyle())
                .help("New snapshot of the current state")
                .accessibilityLabel("New snapshot")
            Button { session.newDocument(from: .current) } label: { Image(systemName: "doc.badge.plus") }
                .buttonStyle(ChromaIconButtonStyle())
                .help("New document from the current state")
                .accessibilityLabel("New document from current state")
            Spacer()
            Button { if let selected { session.deleteSnapshot(selected) } } label: { Image(systemName: "trash") }
                .buttonStyle(ChromaIconButtonStyle())
                .accessibilityLabel("Delete snapshot")
                .help(snapshot.map { "Delete “\($0.name)”" } ?? "Delete snapshot")
                .disabled(because: deleteReason)
        }
    }
}
