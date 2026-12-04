// The Paths panel's AppKit list (NSTableView), driven by `PathRowsModel` listeners like the Layers list.
//
// Click selects a path (the canvas shows it), a click on empty space deselects, ⌘-click on a thumbnail loads
// the path as a selection (⇧ adds, ⌥ subtracts, ⇧⌥ intersects). Double-click renames inline; on the Work Path
// it saves it under the typed name (Save Path). Saved paths drag to reorder (the Work Path and the active layer's vector
// mask stay after them, and the mask keeps its layer's name). Keys when the list has focus: ↑/↓ select, Return renames, Delete removes, Escape deselects.
import AppKit
import ChromaCore
import SwiftUI

extension NSPasteboard.PasteboardType {
    /// A saved path dragged inside the Paths list (the payload is its id).
    static let chromaPath = NSPasteboard.PasteboardType("com.bsuite.chroma.path-drag")
}

/// Where a dragged path would land, relative to a saved path's row.
struct PathDropTarget: Equatable {
    var row: UUID
    var zone: LayerDropTarget.Zone
}

// MARK: - SwiftUI host

struct PathsList: NSViewRepresentable {
    let session: EditorSession
    /// Lets the panel's SwiftUI menu start an inline rename in the list.
    let bridge: PathsListBridge

    func makeCoordinator() -> PathsListController { PathsListController(session: session) }
    func makeNSView(context: Context) -> PathsListView {
        bridge.controller = context.coordinator
        return context.coordinator.makeView()
    }
    func updateNSView(_ view: PathsListView, context: Context) {}
    static func dismantleNSView(_ view: PathsListView, coordinator: PathsListController) { coordinator.detach() }
}

/// The panel's handle on its list controller (not observed).
@MainActor
final class PathsListBridge {
    weak var controller: PathsListController?
}

// MARK: - Container

/// Scroll view, empty note and the keyboard focus ring.
final class PathsListView: NSView {
    let scroll = NSScrollView()
    let table = PathsTableView()
    private let empty = NSTextField(wrappingLabelWithString: "No paths. Draw one with the Pen tool, or make a work path from a selection.")
    private let ring = CALayer.still()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.contentView.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        addSubview(scroll)
        empty.font = Theme.NS.textLabel
        empty.textColor = Theme.NS.muted
        empty.isHidden = true
        addSubview(empty)
        ring.borderWidth = 2
        ring.isHidden = true
        ring.zPosition = 20
        layer?.addSublayer(ring)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    var showsEmptyNote: Bool {
        get { !empty.isHidden }
        set { empty.isHidden = !newValue }
    }
    var showsFocusRing: Bool {
        get { !ring.isHidden }
        set { ring.isHidden = !newValue }
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        ring.frame = bounds
        let w = max(bounds.width - Theme.space3 * 2, 0)
        let h = empty.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: w, height: .greatestFiniteMagnitude)).height ?? 0
        empty.frame = CGRect(x: Theme.space3, y: Theme.space3, width: w, height: ceil(h))
    }

    override func updateLayer() {
        layer?.backgroundColor = Theme.NS.stage.cgColor
        ring.borderColor = Theme.NS.fg.cgColor
    }
}

/// The table: no system selection drawing; mouse and keys go to the controller; focus only from the keyboard.
final class PathsTableView: NSTableView {
    weak var controller: PathsListController?
    private var tracking: NSTrackingArea?

    override func mouseDown(with event: NSEvent) { controller?.mouseDown(event) }
    override func mouseDragged(with event: NSEvent) { controller?.mouseDragged(event) }
    override func mouseUp(with event: NSEvent) { controller?.mouseUp(event) }
    override func rightMouseDown(with event: NSEvent) {
        guard let menu = controller?.menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    override func menu(for event: NSEvent) -> NSMenu? { controller?.menu(for: event) }

    override func keyDown(with event: NSEvent) {
        if controller?.keyDown(event) == true { return }
        nextResponder?.keyDown(with: event)
    }

    override var acceptsFirstResponder: Bool { !NSApp.isHandlingMouseEvent }
    override var canBecomeKeyView: Bool { NSApp.isFullKeyboardAccessEnabled }
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { controller?.focusChanged(true) }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { controller?.focusChanged(false) }
        return ok
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseMoved(with event: NSEvent) { controller?.hover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { controller?.hover(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { controller?.hover(at: nil) }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        controller?.setDrop(nil)
    }

    override func drawGrid(inClipRect clipRect: NSRect) {}
}

/// The table's row view: no system selection drawing (rows draw their own tint).
final class PathListRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawBackground(in dirtyRect: NSRect) {}
    override var isEmphasized: Bool { get { false } set {} }
}

// MARK: - Controller

@MainActor
final class PathsListController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSDraggingSource {
    let session: EditorSession
    private var model: PathRowsModel { session.pathRows }
    private(set) var view: PathsListView?
    private var table: PathsTableView? { view?.table }
    private var listener: Int?

    /// Row ids in display order (saved paths, the Work Path, the active layer's vector mask).
    private(set) var items: [UUID] = []
    private(set) var renaming: UUID?
    private var responderBeforeRename: NSResponder?
    private(set) var hovered: UUID?
    private(set) var drop: PathDropTarget?
    private(set) var dragging: UUID?
    private var press: Press?

    private struct Press {
        var id: UUID?
        var onThumbnail: Bool
        var point: NSPoint
        var event: NSEvent
        var dragStarted = false
    }

    init(session: EditorSession) {
        self.session = session
        super.init()
    }

    func makeView() -> PathsListView {
        let v = PathsListView()
        let t = v.table
        t.controller = self
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("paths"))
        column.resizingMask = .autoresizingMask
        t.addTableColumn(column)
        t.headerView = nil
        t.style = .plain
        t.selectionHighlightStyle = .none
        t.allowsEmptySelection = true
        t.allowsMultipleSelection = false
        t.intercellSpacing = .zero
        t.backgroundColor = .clear
        t.usesAutomaticRowHeights = false
        t.rowHeight = LayerRowMetrics.height
        t.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        t.focusRingType = .none
        t.draggingDestinationFeedbackStyle = .none
        t.registerForDraggedTypes([.chromaPath])
        t.setDraggingSourceOperationMask(.move, forLocal: true)
        t.setAccessibilityLabel("Paths")
        t.dataSource = self
        t.delegate = self
        view = v
        listener = model.addListener { [weak self] change in self?.modelChanged(change) }
        items = model.rows.map(\.id)
        t.reloadData()
        selectRow()
        v.showsEmptyNote = items.isEmpty
        return v
    }

    func detach() {
        if let listener { model.removeListener(listener) }
        listener = nil
    }

    // MARK: Model → rows

    private func modelChanged(_ change: PathRowsChange) {
        let signpost = PerfSignpost.panels.beginInterval("pathsList", id: PerfSignpost.panels.makeSignpostID())
        defer { PerfSignpost.panels.endInterval("pathsList", signpost) }
        if let renaming, model.row(renaming) == nil { self.renaming = nil }
        if change.orderChanged { applyItems() }
        if change.activeChanged || change.orderChanged { selectRow() }
        if change.activeChanged || change.canvasChanged { refresh(nil) } else { refresh(change.changed) }
        if change.activeChanged, let id = model.activeID, let row = items.firstIndex(of: id) {
            table?.scrollRowToVisible(row)
        }
    }

    /// Gives the table the active path, for assistive apps. The rows draw it themselves.
    private func selectRow() {
        let row = model.activeID.flatMap { items.firstIndex(of: $0) }
        table?.selectRowIndexes(row.map { [$0] } ?? [], byExtendingSelection: false)
    }

    private func applyItems() {
        guard let table else { return }
        let new = model.rows.map(\.id)
        guard new != items else { return }
        var removed = IndexSet(), inserted = IndexSet()
        for c in new.difference(from: items) {
            switch c {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        items = new
        table.beginUpdates()
        if !removed.isEmpty { table.removeRows(at: removed, withAnimation: []) }
        if !inserted.isEmpty { table.insertRows(at: inserted, withAnimation: []) }
        table.endUpdates()
        view?.showsEmptyNote = items.isEmpty
    }

    /// Reconfigures the instantiated rows of `ids` (all of them when nil).
    private func refresh(_ ids: Set<UUID>?) {
        guard let table else { return }
        if ids?.isEmpty == true { return }
        table.enumerateAvailableRowViews { _, row in
            guard row < items.count else { return }
            if let ids, !ids.contains(items[row]) { return }
            configure(row: row)
        }
    }

    private func refresh(id: UUID?) {
        guard let id, let row = items.firstIndex(of: id) else { return }
        configure(row: row)
    }

    private func configure(row: Int) {
        guard let table, row < items.count, let r = model.row(items[row]) else { return }
        (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? PathRowCell)?
            .configure(r, canvas: model.canvas, decoration(for: r.id), renameText: renameText(r))
    }

    private func decoration(for id: UUID) -> PathRowDecoration {
        PathRowDecoration(isActive: model.activeID == id, isHovered: hovered == id, isRenaming: renaming == id,
                          drop: drop?.row == id ? drop?.zone : nil)
    }

    /// The rename field's starting text: the Work Path suggests the name Save Path gives it.
    private func renameText(_ r: PathRow) -> String { r.isWorkPath ? session.suggestedSavedPathName : r.name }

    // MARK: Data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count, let r = model.row(items[row]) else { return nil }
        let cell = tableView.makeView(withIdentifier: PathRowCell.identifier, owner: nil) as? PathRowCell ?? PathRowCell()
        cell.list = self
        cell.configure(r, canvas: model.canvas, decoration(for: r.id), renameText: renameText(r))
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        PathListRowView()
    }

    func selectionShouldChange(in tableView: NSTableView) -> Bool { false }

    func accessibilityLabel(for id: UUID) -> String? {
        guard let r = model.row(id) else { return nil }
        return r.isWorkPath ? "\(r.name), unsaved" : r.name
    }

    func accessibilityActions(for id: UUID) -> [NSAccessibilityCustomAction] {
        func action(_ name: String, _ body: @escaping @MainActor (PathsListController) -> Void) -> NSAccessibilityCustomAction {
            NSAccessibilityCustomAction(name: name) { [weak self] in
                guard let self else { return false }
                MainActor.assumeIsolated { body(self) }
                return true
            }
        }
        let select = action("Select") { $0.select(id) }
        return model.renameReason(id) == nil ? [select, action("Rename") { $0.beginRename(id) }] : [select]
    }

    // MARK: Selection

    func select(_ id: UUID?) {
        guard renaming == nil else { return }
        session.selectPath(id)
    }

    // MARK: Rename

    func beginRename(_ id: UUID?) {
        guard let id, renaming == nil, let row = items.firstIndex(of: id) else { return }
        if model.activeID != id { session.selectPath(id) }
        if let reason = model.renameReason(id) { session.showMessage(reason); return }
        table?.scrollRowToVisible(row)
        responderBeforeRename = view?.window?.firstResponder
        renaming = id
        refresh(id: id)
    }

    /// Called by the row when editing ends; `name` is nil when cancelled.
    func finishRename(_ id: UUID, _ name: String?) {
        guard renaming == id else { return }
        renaming = nil
        let row = model.row(id)
        refresh(id: id)
        if let raw = name, let row {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if row.isWorkPath {
                if !name.isEmpty { session.savePath(name: name) }
            } else if !name.isEmpty, name != row.name {
                session.renamePath(id, to: name)
            }
        }
        if let r = responderBeforeRename, let w = view?.window, r !== w { w.makeFirstResponder(r) }
        responderBeforeRename = nil
    }

    /// The row being renamed (tests).
    var renameCell: PathRowCell? {
        guard let renaming, let row = items.firstIndex(of: renaming) else { return nil }
        return table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? PathRowCell
    }

    // MARK: Focus and hover

    func focusChanged(_ focused: Bool) { view?.showsFocusRing = focused }

    func hover(at point: NSPoint?) {
        guard let table else { return }
        var id: UUID?
        if let point {
            let row = table.row(at: point)
            if row >= 0, row < items.count { id = items[row] }
        }
        guard id != hovered else { return }
        let old = hovered
        hovered = id
        refresh(id: old)
        refresh(id: id)
    }

    // MARK: Mouse

    func mouseDown(_ e: NSEvent) {
        guard let table else { return }
        if e.modifierFlags.contains(.control) {
            press = nil
            if let menu = menu(for: e) { NSMenu.popUpContextMenu(menu, with: e, for: table) }
            return
        }
        let p = table.convert(e.locationInWindow, from: nil)
        let row = table.row(at: p)
        guard row >= 0, row < items.count else {
            press = Press(id: nil, onThumbnail: false, point: p, event: e)
            return
        }
        var onThumbnail = false
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? PathRowCell {
            onThumbnail = cell.isOnThumbnail(cell.convert(p, from: table))
        }
        press = Press(id: items[row], onThumbnail: onThumbnail, point: p, event: e)
    }

    func mouseDragged(_ e: NSEvent) {
        guard let table, var pr = press, !pr.dragStarted, let id = pr.id else { return }
        let p = table.convert(e.locationInWindow, from: nil)
        guard hypot(p.x - pr.point.x, p.y - pr.point.y) > 3, renaming == nil, model.row(id)?.isSaved == true else { return }
        pr.dragStarted = true
        press = pr
        if let item = prepareDrag(id) { table.beginDraggingSession(with: [item], event: pr.event, source: self) }
    }

    func mouseUp(_ e: NSEvent) {
        guard let pr = press, !pr.dragStarted else { press = nil; return }
        press = nil
        click(pr)
    }

    private func click(_ pr: Press) {
        guard let id = pr.id else {
            // Empty space below the rows deselects (the canvas stops showing the path).
            if renaming == nil { select(nil) }
            return
        }
        let mods = pr.event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if pr.event.clickCount >= 2 {
            beginRename(id)
            return
        }
        select(id)
        if pr.onThumbnail, mods.contains(.command) {
            let mode: SelectionMode = mods.contains(.shift) && mods.contains(.option) ? .intersect
                : mods.contains(.shift) ? .add : mods.contains(.option) ? .subtract : .replace
            session.loadActivePathAsSelection(mode: mode)
        }
    }

    // MARK: Drag and drop

    /// Sets the drag state for saved path `id` and returns its dragging item (id plus a snapshot of the row).
    func prepareDrag(_ id: UUID) -> NSDraggingItem? {
        guard let table, let row = items.firstIndex(of: id), model.row(id)?.isSaved == true else { return nil }
        dragging = id
        let pb = NSPasteboardItem()
        pb.setString(id.uuidString, forType: .chromaPath)
        let item = NSDraggingItem(pasteboardWriter: pb)
        let frame = table.rect(ofRow: row)
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false),
           let rep = cell.bitmapImageRepForCachingDisplay(in: cell.bounds) {
            cell.cacheDisplay(in: cell.bounds, to: rep)
            let image = NSImage(size: cell.bounds.size)
            image.addRepresentation(rep)
            item.setDraggingFrame(frame, contents: image)
        } else {
            item.draggingFrame = frame
        }
        return item
    }

    func endDrag() {
        dragging = nil
        setDrop(nil)
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        MainActor.assumeIsolated { endDrag() }
    }

    /// Where a drop at `point` (table coordinates) would land: above or below a saved path. Rows past the saved
    /// paths (the Work Path, the vector mask, empty space) mean "after the last saved path".
    func dropTarget(at point: NSPoint) -> PathDropTarget? {
        guard let table, let d = dragging else { return nil }
        let saved = model.rows.filter(\.isSaved)
        guard let last = saved.last else { return nil }
        let row = table.row(at: point)
        let target: PathDropTarget
        if row >= 0, row < items.count, let r = model.row(items[row]), r.isSaved {
            let rect = table.rect(ofRow: row)
            target = PathDropTarget(row: r.id, zone: point.y < rect.midY ? .above : .below)
        } else {
            target = PathDropTarget(row: last.id, zone: .below)
        }
        // Dropping next to itself changes nothing.
        guard let from = saved.firstIndex(where: { $0.id == d }), destination(for: target) != from else { return nil }
        return target
    }

    /// The saved-path index a drop on `target` moves the dragged path to.
    func destination(for target: PathDropTarget) -> Int? {
        let saved = model.rows.filter(\.isSaved)
        guard let d = dragging, let from = saved.firstIndex(where: { $0.id == d }),
              let at = saved.firstIndex(where: { $0.id == target.row }) else { return nil }
        var index = target.zone == .below ? at + 1 : at
        if from < index { index -= 1 }
        return index
    }

    func setDrop(_ t: PathDropTarget?) {
        guard t != drop else { return }
        let old = drop?.row
        drop = t
        refresh(id: old)
        if let new = t?.row, new != old { refresh(id: new) }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard dragging != nil else { return [] }
        let t = dropTarget(at: tableView.convert(info.draggingLocation, from: nil))
        setDrop(t)
        tableView.setDropRow(-1, dropOperation: .on)
        return t == nil ? [] : .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        defer { endDrag() }
        return performDrop(at: tableView.convert(info.draggingLocation, from: nil))
    }

    /// Moves the dragged path to the drop position at `point`. Returns false when nothing moves.
    @discardableResult
    func performDrop(at point: NSPoint) -> Bool {
        guard let d = dragging, let t = dropTarget(at: point), let index = destination(for: t) else { return false }
        session.movePath(d, to: index)
        return true
    }

    // MARK: Keyboard

    func keyDown(_ e: NSEvent) -> Bool {
        guard renaming == nil else { return false }
        let i = model.activeID.flatMap { items.firstIndex(of: $0) }
        switch e.specialKey {
        case .upArrow?, .downArrow?:
            guard !items.isEmpty else { return true }
            let next = clamp((i ?? (e.specialKey == .upArrow ? items.count : -1)) + (e.specialKey == .upArrow ? -1 : 1), 0, items.count - 1)
            select(items[next])
            return true
        case .carriageReturn?, .enter?, .newline?:
            beginRename(model.activeID)
            return true
        case .delete?, .deleteForward?:
            session.deleteActivePath()
            return true
        default:
            if e.keyCode == 53 { select(nil); return true }   // Escape
            return false
        }
    }

    // MARK: Context menu

    func menu(for event: NSEvent) -> NSMenu? {
        guard let table else { return nil }
        let p = table.convert(event.locationInWindow, from: nil)
        let row = table.row(at: p)
        guard row >= 0, row < items.count, let r = model.row(items[row]) else { return nil }
        if model.activeID != r.id { session.selectPath(r.id) }
        return PathsMenu.make(session, rename: { [weak self] id in self?.beginRename(id) })
    }
}

/// The Paths panel menu, shared by the row context menu (AppKit) and the panel's menu button (SwiftUI builds
/// the same items from `PathsMenu.items`).
@MainActor
enum PathsMenu {
    struct Item {
        var title: String
        var reason: String?
        var action: @MainActor () -> Void
        var separatorBefore = false
    }

    /// The panel menu's items for the current state, in display order.
    /// `rename` starts the inline rename of a row (New Path… names the new path there).
    static func items(_ session: EditorSession, rename: @escaping @MainActor (UUID?) -> Void) -> [Item] {
        let a = session.pathAvailability
        let s = a.summary
        var out: [Item] = []
        out.append(Item(title: "New Path…", reason: nil) {
            session.newPath()
            rename(session.pathRows.summary.activeID)
        })
        if s.activeIsWorkPath {
            out.append(Item(title: "Save Path…", reason: nil) { rename(session.pathRows.summary.activeID) })
        } else {
            out.append(Item(title: "Rename Path…", reason: a.rename) {
                rename(session.pathRows.summary.activeID)
            })
            out.append(Item(title: "Duplicate Path", reason: a.duplicate) { session.duplicateActivePath() })
        }
        out.append(Item(title: "Delete Path", reason: a.delete) { session.deleteActivePath() })
        out.append(Item(title: "Make Work Path…", reason: a.makeWorkPath, action: { session.openPathDialog(.makeWorkPath) },
                        separatorBefore: true))
        out.append(Item(title: "Make Selection…", reason: a.makeSelection, action: { session.openPathDialog(.makeSelection) },
                        separatorBefore: true))
        out.append(Item(title: "Fill Path…", reason: a.fill) { session.openPathDialog(.fill) })
        out.append(Item(title: "Stroke Path…", reason: a.strokeDialog) { session.openPathDialog(.stroke) })
        return out
    }

    static func make(_ session: EditorSession, rename: @escaping @MainActor (UUID?) -> Void) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        for item in items(session, rename: rename) {
            if item.separatorBefore { m.addItem(.separator()) }
            let mi = ActionMenuItem(item.title, enabled: item.reason == nil, item.action)
            mi.toolTip = item.reason
            m.addItem(mi)
        }
        return m
    }
}
