// The Layers panel's AppKit list (NSTableView).
//
// A synchronous LayerRowsModel listener updates affected rows and thumbnails. A diff of the item list
// drives insertions, removals and moves without invalidating the SwiftUI wrapper.
//
// Click selects, ⇧-click selects a range and ⌘-click toggles membership. Double-click on the name
// renames inline (Return commits, Escape cancels, focus loss commits); double-click elsewhere opens Blending
// Options; eye (⌥ solos); group disclosure; thumbnails pick the paint target (⌘ selects pixels, ⇧ toggles
// a mask, the vector one included, which takes no paint); fx badge and effect rows (fold, per-effect eyes,
// double-click edits, drag moves, ⌥ copies);
// ⌥-click a boundary to clip the upper layer; drag-and-drop reorder; context menus; keyboard (↑/↓, ⇧, ⌘,
// ←/→, Space, Delete, Return); scroll-to-active only when the row isn't fully visible; hover tint; "No layers".
import AppKit
import ChromaCore
import SwiftUI

/// One row of the list: a layer, its style's "Effects" row, or one effect.
enum LayerListItem: Hashable {
    case layer(LayerID)
    case effects(LayerID)
    case effect(LayerID, LayerEffectKind)

    var layerID: LayerID {
        switch self { case .layer(let id), .effects(let id), .effect(let id, _): id }
    }
    var isLayer: Bool { if case .layer = self { true } else { false } }
}

extension NSPasteboard.PasteboardType {
    /// A layer or a layer style dragged inside the Layers list (the payload is the source layer id).
    static let chromaLayer = NSPasteboard.PasteboardType("com.bsuite.chroma.layer-drag")
}

// MARK: - SwiftUI host

/// The list, hosted in the SwiftUI Layers panel. The panel's body doesn't observe the rows.
struct LayersList: NSViewRepresentable {
    let session: EditorSession

    func makeCoordinator() -> LayersListController { LayersListController(session: session) }
    func makeNSView(context: Context) -> LayersListView { context.coordinator.makeView() }
    func updateNSView(_ view: LayersListView, context: Context) {}
    static func dismantleNSView(_ view: LayersListView, coordinator: LayersListController) { coordinator.detach() }
}

// MARK: - Container

/// Scroll view, empty note and the keyboard focus ring (2 pt in the text color, as Aurora asks).
final class LayersListView: NSView {
    let scroll = NSScrollView()
    let table = LayersTableView()
    private let empty = NSTextField(labelWithString: "No layers")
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
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: Theme.space5, right: 0)
        addSubview(scroll)
        empty.font = Theme.NS.textBody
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
        let s = empty.intrinsicContentSize
        empty.frame = CGRect(x: Theme.space3, y: Theme.space3, width: max(bounds.width - Theme.space3 * 2, 0), height: ceil(s.height))
    }

    override func updateLayer() {
        layer?.backgroundColor = Theme.NS.stage.cgColor
        ring.borderColor = Theme.NS.fg.cgColor
    }
}

/// The table: no system selection or drop drawing, mouse and keys routed to the controller, one tracking
/// area for hover (rows and their buttons), keyboard focus only from the keyboard (a click on a row doesn't
/// pull Return/Escape away from the canvas).
final class LayersTableView: NSTableView {
    weak var controller: LayersListController?
    private var tracking: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let view = super.hitTest(point) else { return nil }
        // Give the boundary precedence over a thumbnail or eye that extends to the edge of its row.
        let p = convert(point, from: superview)
        if controller?.clippingLayer(at: p, modifiers: NSEvent.modifierFlags) != nil { return self }
        return view
    }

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

// MARK: - Controller

@MainActor
final class LayersListController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSDraggingSource {
    let session: EditorSession
    private var model: LayerRowsModel { session.layerRows }
    private(set) var view: LayersListView?
    private var table: LayersTableView? { view?.table }
    private var listener: Int?
    private var modifierMonitor: Any?
    private var showsClipCursor = false

    /// Rows in display order.
    private(set) var items: [LayerListItem] = []
    /// Layers whose effect rows are folded away (rows show by default).
    private(set) var collapsedEffects: Set<LayerID> = []
    /// The layers whose rows the table has as selected.
    private var shownSelection: Set<LayerID> = []
    private(set) var renaming: LayerID?
    private var responderBeforeRename: NSResponder?
    private(set) var drop: LayerDropTarget?
    private var dragging: LayerID?
    private var styleDrag: StyleDragItem?
    private var hovered: LayerListItem?
    private var hoveredButton: IconButton?
    private var activeID: LayerID?
    private var press: Press?

    private struct Press {
        var item: LayerListItem
        var part: LayerRowPart
        var point: NSPoint
        var event: NSEvent
        var dragStarted = false
    }

    init(session: EditorSession) {
        self.session = session
        super.init()
    }

    isolated deinit {
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
    }

    func makeView() -> LayersListView {
        let v = LayersListView()
        let t = v.table
        t.controller = self
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("layers"))
        column.resizingMask = .autoresizingMask
        t.addTableColumn(column)
        t.headerView = nil
        t.style = .plain
        t.selectionHighlightStyle = .none
        t.allowsEmptySelection = true
        t.allowsMultipleSelection = true
        t.intercellSpacing = .zero
        t.backgroundColor = .clear
        t.usesAutomaticRowHeights = false
        t.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        t.focusRingType = .none
        t.draggingDestinationFeedbackStyle = .none
        t.registerForDraggedTypes([.chromaLayer])
        t.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        t.setAccessibilityLabel("Layers")
        t.dataSource = self
        t.delegate = self
        view = v
        listener = model.addListener { [weak self] change in self?.modelChanged(change) }
        activeID = model.active?.id
        items = makeItems()
        t.reloadData()
        selectRows()
        v.showsEmptyNote = items.isEmpty
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: v.scroll.contentView)
        v.scroll.contentView.postsBoundsChangedNotifications = true
        modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            if let self, event.window === table?.window {
                updateClipCursor(at: hoverPoint(), modifiers: event.modifierFlags)
            }
            return event
        }
        return v
    }

    func detach() {
        showCanvasBounds(of: nil)
        if let listener { model.removeListener(listener) }
        listener = nil
        if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
        modifierMonitor = nil
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Model → rows

    private func makeItems() -> [LayerListItem] {
        var out: [LayerListItem] = []
        out.reserveCapacity(model.rows.count + 4)
        for r in model.rows {
            out.append(.layer(r.id))
            if let style = r.state.style, !collapsedEffects.contains(r.id) {
                out.append(.effects(r.id))
                for k in LayerEffectKind.present(in: style) { out.append(.effect(r.id, k)) }
            }
        }
        return out
    }

    private func modelChanged(_ change: LayerRowsChange) {
        let signpost = PerfSignpost.panels.beginInterval("layersList", id: PerfSignpost.panels.makeSignpostID())
        defer { PerfSignpost.panels.endInterval("layersList", signpost) }
        // A style gained or lost effects, or rows moved: the item list changes.
        let structural = change.orderChanged || change.changed.contains { id in
            model.row(id).map { effectItemCount(for: $0) != currentEffectItemCount(for: id) } ?? false
        }
        if structural { applyItems(animated: false) }
        refresh(change.changed)
        if structural || selectedIDs != shownSelection { selectRows() }
        if let renaming, model.row(renaming) == nil { self.renaming = nil }
        let active = model.active?.id
        if active != activeID {
            activeID = active
            if let active { scrollToVisible(active) }
        }
    }

    private var selectedIDs: Set<LayerID> {
        let doc = session.document
        return doc.activeLayerID.map { doc.selectedLayerIDs.union([$0]) } ?? doc.selectedLayerIDs
    }

    /// Gives the table the document's selection, for assistive apps. The rows draw it themselves.
    private func selectRows() {
        shownSelection = selectedIDs
        let rows = items.indices.filter { items[$0].isLayer && shownSelection.contains(items[$0].layerID) }
        table?.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
    }

    private func effectItemCount(for row: LayerRowModel) -> Int {
        guard let style = row.state.style, !collapsedEffects.contains(row.id) else { return 0 }
        return 1 + LayerEffectKind.present(in: style).count
    }

    private func currentEffectItemCount(for id: LayerID) -> Int {
        guard let i = items.firstIndex(of: .layer(id)) else { return 0 }
        var n = 0
        var j = i + 1
        while j < items.count, !items[j].isLayer, items[j].layerID == id { n += 1; j += 1 }
        // An effect list whose kinds changed (same count) still needs new rows.
        if n > 0, let row = model.row(id), let style = row.state.style {
            let kinds = LayerEffectKind.present(in: style)
            for (o, k) in kinds.enumerated() where items[i + 2 + o] != .effect(id, k) { return -1 }
        }
        return n
    }

    /// Diffs the item list against the table and inserts/removes rows (moves are a remove plus an insert).
    private func applyItems(animated: Bool) {
        guard let table else { return }
        let new = makeItems()
        guard new != items else { return }
        let diff = new.difference(from: items)
        var removed = IndexSet(), inserted = IndexSet()
        for c in diff {
            switch c {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        items = new
        let anim: NSTableView.AnimationOptions = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? [.effectFade, .slideDown] : []
        table.beginUpdates()
        if !removed.isEmpty { table.removeRows(at: removed, withAnimation: anim) }
        if !inserted.isEmpty { table.insertRows(at: inserted, withAnimation: anim) }
        table.endUpdates()
        view?.showsEmptyNote = items.isEmpty
        if let p = hoverPoint() { hover(at: p) }
    }

    /// Reconfigures the instantiated rows of `ids` (all of them when nil). Rows the table hasn't made yet are
    /// configured when it asks for them.
    private func refresh(_ ids: Set<LayerID>?) {
        guard let table else { return }
        if ids?.isEmpty == true { return }
        table.enumerateAvailableRowViews { _, row in
            guard row < items.count else { return }
            if let ids, !ids.contains(items[row].layerID) { return }
            configure(row: row)
        }
    }

    private func refresh(item: LayerListItem?) {
        guard let item, let row = items.firstIndex(of: item) else { return }
        configure(row: row)
    }

    private func configure(row: Int) {
        guard let table, row < items.count, let model = self.model.row(items[row].layerID) else { return }
        let item = items[row]
        let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false)
        switch item {
        case .layer:
            (cell as? LayerRowCell)?.configure(model, decoration(for: model.id))
        case .effects, .effect:
            (cell as? EffectRowCell)?.configure(item, row: model, hovered: hovered == item)
        }
        if let rv = table.rowView(atRow: row, makeIfNecessary: false) as? LayerListRowView { rv.item = item; rv.list = self }
    }

    private func decoration(for id: LayerID) -> LayerRowDecoration {
        LayerRowDecoration(isRenaming: renaming == id, drop: drop?.row == id ? drop?.zone : nil, isHovered: hovered == .layer(id),
                           effectsExpanded: !collapsedEffects.contains(id))
    }

    private func scrollToVisible(_ id: LayerID) {
        guard let table, let row = items.firstIndex(of: .layer(id)) else { return }
        // Only when the row isn't fully visible (a clicked row usually is).
        let r = table.rect(ofRow: row)
        let visible = table.visibleRect
        guard !visible.contains(r) else { return }
        table.scrollRowToVisible(row)
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < items.count else { return LayerRowMetrics.effectHeight }
        switch items[row] {
        case .layer: return LayerRowMetrics.height
        case .effects: return LayerRowMetrics.effectHeight + LayerRowMetrics.effectsGap
        case .effect: return LayerRowMetrics.effectHeight
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count, let model = self.model.row(items[row].layerID) else { return nil }
        let item = items[row]
        switch item {
        case .layer:
            let cell = tableView.makeView(withIdentifier: LayerRowCell.identifier, owner: nil) as? LayerRowCell ?? LayerRowCell()
            cell.list = self
            cell.configure(model, decoration(for: model.id))
            return cell
        case .effects, .effect:
            let cell = tableView.makeView(withIdentifier: EffectRowCell.identifier, owner: nil) as? EffectRowCell ?? EffectRowCell()
            cell.list = self
            cell.configure(item, row: model, hovered: hovered == item)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rv = LayerListRowView()
        rv.list = self
        rv.item = row < items.count ? items[row] : nil
        return rv
    }

    func selectionShouldChange(in tableView: NSTableView) -> Bool { false }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { false }

    // MARK: Accessibility

    func accessibilityLabel(for item: LayerListItem) -> String? {
        guard let s = model.row(item.layerID)?.state else { return nil }
        switch item {
        case .layer: return "\(s.name), \(Self.kindName(s))"
        case .effects, .effect:
            guard let style = s.style else { return nil }
            if case .effect(_, let k) = item { return k.displayName + (k.isEnabled(in: style) ? "" : ", hidden") }
            return "Effects" + (style.isEnabled ? "" : ", hidden")
        }
    }

    func accessibilityValue(for item: LayerListItem) -> String? {
        let value = accessibilityStates(for: item).joined(separator: ", ")
        return value.isEmpty ? nil : value.prefix(1).uppercased() + value.dropFirst()
    }

    /// The label and the states in one line: a table passes its cells' labels on to assistive apps, but not their values.
    func accessibilityCellLabel(for item: LayerListItem) -> String? {
        accessibilityLabel(for: item).map { ([$0] + accessibilityStates(for: item)).joined(separator: ", ") }
    }

    private func accessibilityStates(for item: LayerListItem) -> [String] {
        guard item.isLayer, let s = model.row(item.layerID)?.state else { return [] }
        let states = [s.isActive && s.kind == .pixels && !s.paintsMask ? "painting here" : nil,
                     s.mask?.isEnabled == false ? "layer mask off" : nil, s.vectorMask?.isEnabled == false ? "vector mask off" : nil]
        return states.compactMap { $0 }
    }

    func accessibilityActions(for item: LayerListItem) -> [NSAccessibilityCustomAction]? {
        guard let s = model.row(item.layerID)?.state else { return nil }
        let id = item.layerID
        switch item {
        case .layer:
            var actions: [NSAccessibilityCustomAction] = [
                action("Select") { $0.select(id, modifiers: []) },
                action("Rename") { $0.beginRename(id) },
                action("Blending Options") { $0.session.openLayerStyle(id) },
                action("Move up") { $0.session.moveLayer(id, by: 1) },
                action("Move down") { $0.session.moveLayer(id, by: -1) },
                action(s.isVisible ? "Hide" : "Show") { $0.session.setVisibility(id, !s.isVisible) },
            ]
            if let expanded = s.groupExpanded {
                actions.append(action(expanded ? "Collapse" : "Expand") { $0.session.setGroupExpanded(id, !expanded) })
            }
            if s.mask != nil { actions.append(action("Layer mask") { $0.maskClicked(id, modifiers: []) }) }
            if let m = s.vectorMask {
                actions.append(action(m.isEnabled ? "Disable vector mask" : "Enable vector mask") { $0.session.toggleVectorMaskEnabled(id) })
            }
            if s.style != nil {
                actions.append(action("Edit Layer Style") { $0.session.openLayerStyle(id, page: firstEffectPage(s.style)) })
            }
            return actions
        case .effects, .effect:
            guard let style = s.style else { return nil }
            var on = style.isEnabled, page = firstEffectPage(style)
            if case .effect(_, let k) = item { on = k.isEnabled(in: style); page = .effect(k) }
            return [
                action("Edit") { $0.session.openLayerStyle(id, page: page) },
                action(on ? "Hide" : "Show") { $0.toggleEffect(item) },
            ]
        }
    }

    private func action(_ name: String, _ body: @escaping @MainActor (LayersListController) -> Void) -> NSAccessibilityCustomAction {
        NSAccessibilityCustomAction(name: name) { [weak self] in
            guard let self else { return false }
            MainActor.assumeIsolated { body(self) }
            return true
        }
    }

    static func kindName(_ s: LayerRowState) -> String {
        switch s.kind {
        case .pixels: "pixel layer"
        case .text: "text layer"
        case .shape: "shape layer"
        case .group: "group"
        case .adjustment: "\(s.adjustmentKind?.displayName ?? "") adjustment layer"
        case .solidColor: "color fill layer"
        case .gradientFill: "gradient fill layer"
        case .patternFill: "pattern fill layer"
        }
    }

    // MARK: Row actions

    func select(_ id: LayerID, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.shift) { session.selectLayerRange(to: id) }
        else { session.selectLayer(id, extend: modifiers.contains(.command)) }
    }

    func eyeClicked(_ id: LayerID?) {
        guard let id, let s = model.row(id)?.state else { return }
        if ClickModifiers.option { session.soloVisibility(id) } else { session.setVisibility(id, !s.isVisible) }
    }

    func maskClicked(_ id: LayerID?, modifiers: NSEvent.ModifierFlags = ClickModifiers.flags) {
        guard let id else { return }
        if modifiers.contains(.command) { session.selectMaskPixels(id); return }
        if modifiers.contains(.shift) { session.setMaskEnabled(id, !(model.row(id)?.state.mask?.isEnabled ?? true)); return }
        session.selectLayer(id)
        session.paintTarget = .mask
    }

    func vectorMaskClicked(_ id: LayerID?, modifiers: NSEvent.ModifierFlags = ClickModifiers.flags) {
        guard let id else { return }
        if modifiers.contains(.command) { session.selectVectorMask(id); return }
        if modifiers.contains(.shift) { session.toggleVectorMaskEnabled(id); return }
        session.selectLayer(id)
    }

    private func pixelsThumbClicked(_ id: LayerID, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) { session.selectLayerPixels(id); return }
        session.selectLayer(id)
        session.paintTarget = .pixels
    }

    func toggleEffects(_ id: LayerID?) {
        guard let id else { return }
        if collapsedEffects.contains(id) { collapsedEffects.remove(id) } else { collapsedEffects.insert(id) }
        applyItems(animated: true)
        refresh(item: .layer(id))
    }

    func toggleEffect(_ item: LayerListItem) {
        guard let style = model.row(item.layerID)?.state.style else { return }
        switch item {
        case .effects(let id): session.setLayerEffectsEnabled(id, !style.isEnabled)
        case .effect(let id, let k): session.setEffectEnabled(id, k, !k.isEnabled(in: style))
        case .layer: break
        }
    }

    // MARK: Rename

    func beginRename(_ id: LayerID?) {
        guard let id, renaming == nil, let row = items.firstIndex(of: .layer(id)) else { return }
        scrollToVisible(id)
        table?.scrollRowToVisible(row)
        responderBeforeRename = view?.window?.firstResponder
        renaming = id
        refresh(item: .layer(id))
    }

    /// Called by the row when editing ends; `name` is nil when cancelled.
    func finishRename(_ id: LayerID, _ name: String?) {
        guard renaming == id else { return }
        renaming = nil
        let current = model.row(id)?.state.name
        refresh(item: .layer(id))
        if let name, name != current { session.renameLayer(id, name) }
        if let r = responderBeforeRename, let w = view?.window, r !== w { w.makeFirstResponder(r) }
        responderBeforeRename = nil
    }

    // MARK: Focus

    func focusChanged(_ focused: Bool) { view?.showsFocusRing = focused }

    // MARK: Hover

    private func hoverPoint() -> NSPoint? {
        guard let table, let w = table.window else { return nil }
        let p = table.convert(w.mouseLocationOutsideOfEventStream, from: nil)
        return table.visibleRect.contains(p) ? p : nil
    }

    @objc private func scrolled() { hover(at: hoverPoint()) }

    func hover(at point: NSPoint?) {
        guard let table else { return }
        updateClipCursor(at: point, modifiers: NSEvent.modifierFlags)
        var item: LayerListItem?
        var button: IconButton?
        if let point {
            let row = table.row(at: point)
            if row >= 0, row < items.count {
                item = items[row]
                let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false)
                let p = cell.map { $0.convert(point, from: table) } ?? .zero
                button = (cell as? LayerRowCell)?.hitButton(at: p) ?? (cell as? EffectRowCell)?.hitButton(at: p)
            }
        }
        if button !== hoveredButton {
            hoveredButton?.isHovered = false
            button?.isHovered = true
            hoveredButton = button
        }
        guard item != hovered else { return }
        let old = hovered
        hovered = item
        refresh(item: old)
        refresh(item: item)
        showCanvasBounds(of: item.flatMap { $0.isLayer ? $0.layerID : nil })
    }

    /// Show Hover Bounds from Layers: the canvas outlines the layer whose row is under the pointer.
    private func showCanvasBounds(of id: LayerID?) {
        (session.canvasHost as? CanvasNSView)?.setLayersPanelHover(id)
    }

    func clippingLayer(at point: NSPoint, modifiers: NSEvent.ModifierFlags) -> LayerID? {
        guard modifiers.intersection([.option, .command, .shift, .control]) == .option,
              let table, table.visibleRect.contains(point) else { return nil }
        let row = table.row(at: point)
        guard items.indices.contains(row) else { return nil }
        let frame = table.rect(ofRow: row)
        let upper = point.y < frame.midY ? row - 1 : row
        guard items.indices.contains(upper), items.indices.contains(upper + 1),
              abs(point.y - table.rect(ofRow: upper).maxY) <= Theme.space1,
              case .layer(let id) = items[upper], case .layer(let belowID) = items[upper + 1],
              let layer = model.row(id), let below = model.row(belowID),
              layer.state.parentID == below.state.parentID, layer.state.index == below.state.index + 1,
              EditorSession.clippingMaskUnavailableReason(in: session.document, for: id) == nil else { return nil }
        return id
    }

    private func updateClipCursor(at point: NSPoint?, modifiers: NSEvent.ModifierFlags) {
        if let point, clippingLayer(at: point, modifiers: modifiers) != nil {
            NSCursor.dragLink.set()
            showsClipCursor = true
        } else if showsClipCursor {
            NSCursor.arrow.set()
            showsClipCursor = false
        }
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
        if let id = clippingLayer(at: p, modifiers: e.modifierFlags) {
            press = nil
            session.toggleClippingMask(id)
            return
        }
        let row = table.row(at: p)
        guard row >= 0, row < items.count else { press = nil; return }
        let item = items[row]
        if case .effects = item, p.y < table.rect(ofRow: row).minY + LayerRowMetrics.effectsGap { press = nil; return }
        var part = LayerRowPart.blank
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? LayerRowCell {
            part = cell.part(at: cell.convert(p, from: table))
        }
        press = Press(item: item, part: part, point: p, event: e)
    }

    func mouseDragged(_ e: NSEvent) {
        guard let table, var pr = press, !pr.dragStarted else { return }
        let p = table.convert(e.locationInWindow, from: nil)
        guard hypot(p.x - pr.point.x, p.y - pr.point.y) > 3, renaming == nil else { return }
        pr.dragStarted = true
        press = pr
        startDrag(pr)
    }

    func mouseUp(_ e: NSEvent) {
        guard let pr = press, !pr.dragStarted else { press = nil; return }
        press = nil
        click(pr)
    }

    private func click(_ pr: Press) {
        let mods = pr.event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let double = pr.event.clickCount >= 2
        switch pr.item {
        case .layer(let id):
            if double {
                guard renaming == nil else { return }
                switch pr.part {
                case .name: beginRename(id)
                case .fx: session.openLayerStyle(id, page: firstEffectPage(model.row(id)?.state.style))
                case .mask, .vectorMask: break
                case .blank, .thumbnail: session.openLayerStyle(id)
                }
                return
            }
            switch pr.part {
            case .thumbnail: pixelsThumbClicked(id, modifiers: mods)
            case .mask: maskClicked(id, modifiers: mods)
            case .vectorMask: vectorMaskClicked(id, modifiers: mods)
            default: select(id, modifiers: mods)
            }
        case .effects(let id):
            if double { session.openLayerStyle(id, page: firstEffectPage(model.row(id)?.state.style)) }
        case .effect(let id, let k):
            if double { session.openLayerStyle(id, page: .effect(k)) }
        }
    }

    // MARK: Drag source

    private func startDrag(_ pr: Press) {
        guard let table, let item = prepareDrag(pr.item, part: pr.part) else { return }
        table.beginDraggingSession(with: [item], event: pr.event, source: self)
    }

    /// Sets the drag state for `item` (a layer, or a style when it starts on the fx badge or an effect row) and
    /// returns the dragging item: the source layer id on the pasteboard and a snapshot of the row (or badge).
    func prepareDrag(_ listItem: LayerListItem, part: LayerRowPart) -> NSDraggingItem? {
        guard let table, let row = items.firstIndex(of: listItem) else { return nil }
        let id = listItem.layerID
        switch listItem {
        case .layer where part == .fx: styleDrag = StyleDragItem(source: id, effect: nil); dragging = nil
        case .layer: dragging = id; styleDrag = nil
        case .effects: styleDrag = StyleDragItem(source: id, effect: nil); dragging = nil
        case .effect(_, let k): styleDrag = StyleDragItem(source: id, effect: k); dragging = nil
        }
        let pb = NSPasteboardItem()
        pb.setString(id.raw.uuidString, forType: .chromaLayer)
        let item = NSDraggingItem(pasteboardWriter: pb)
        var frame = table.rect(ofRow: row)
        if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) {
            var source: NSView = cell
            if listItem.isLayer, part == .fx, let lc = cell as? LayerRowCell, let fx = lc.subviews.first(where: { $0 is FxBadgeView }) {
                source = fx
            }
            frame = source.convert(source.bounds, to: table)
            item.setDraggingFrame(frame, contents: Self.snapshot(source))
        } else {
            item.draggingFrame = frame
        }
        return item
    }

    /// Ends a drag without a drop (what the dragging session's end does).
    func endDrag() {
        dragging = nil
        styleDrag = nil
        setDrop(nil)
    }

    private static func snapshot(_ v: NSView) -> NSImage? {
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        let img = NSImage(size: v.bounds.size)
        img.addRepresentation(rep)
        return img
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.move, .copy] : []
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        MainActor.assumeIsolated { endDrag() }
    }

    // MARK: Drop destination

    /// Where a drop at `info` would land: a row zone, the bottom of the stack (`bottom`), or nowhere.
    private func target(_ info: any NSDraggingInfo) -> (target: LayerDropTarget?, bottom: Bool) {
        guard let table else { return (nil, false) }
        let p = table.convert(info.draggingLocation, from: nil)
        let row = table.row(at: p)
        if row < 0 {
            // Below the last row: the bottom of the stack (layers only).
            let bottomY = items.isEmpty ? 0 : table.rect(ofRow: items.count - 1).maxY
            return (nil, p.y >= bottomY && dragging != nil && styleDrag == nil)
        }
        guard row < items.count, case .layer(let id) = items[row], let model = model.row(id) else { return (nil, false) }
        let r = table.rect(ofRow: row)
        let y = p.y - r.minY, h = r.height
        let zone: LayerDropTarget.Zone
        if styleDrag != nil { zone = .into }   // effects land on the whole layer
        else if model.layer.isGroup, y > h * 0.3, y < h * 0.7 { zone = .into }
        else { zone = y < h / 2 ? .above : .below }
        guard isValid(model) else { return (nil, false) }
        if let id = dragging, session.document.layer(id)?.artboard != nil,
           Self.destination(of: id, zone: zone, row: model, in: session.document).0 != nil {
            return (nil, false)
        }
        return (LayerDropTarget(row: id, zone: zone), false)
    }

    private func isValid(_ row: LayerRowModel) -> Bool {
        if let s = styleDrag { return s.source != row.id && session.styleProblem(row.layer) == nil }
        guard let d = dragging, d != row.id else { return false }
        return !session.isDescendant(row.id, of: d)
    }

    func setDrop(_ t: LayerDropTarget?) {
        guard t != drop else { return }
        let old = drop?.row
        drop = t
        if let old { refresh(item: .layer(old)) }
        if let new = t?.row, new != old { refresh(item: .layer(new)) }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard dragging != nil || styleDrag != nil else { return [] }
        let t = target(info)
        setDrop(t.target)
        tableView.setDropRow(-1, dropOperation: .on)
        if t.target == nil && !t.bottom { return [] }
        return styleDrag != nil && NSEvent.modifierFlags.contains(.option) ? .copy : .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let t = target(info)
        defer { setDrop(nil); dragging = nil; styleDrag = nil }
        if t.bottom, let d = dragging {
            session.moveLayer(d, toParent: nil, index: 0)
            return true
        }
        guard let target = t.target, let row = model.row(target.row) else { return false }
        if let s = styleDrag {
            let copy = NSEvent.modifierFlags.contains(.option)
            if let k = s.effect { session.transferEffect(k, from: s.source, to: row.id, copy: copy) }
            else { session.transferLayerStyle(from: s.source, to: row.id, copy: copy) }
            return true
        }
        guard let d = dragging else { return false }
        let (parent, index) = Self.destination(of: d, zone: target.zone, row: row, in: session.document)
        session.moveLayer(d, toParent: parent, index: index)
        return true
    }

    /// Parent and index for dropping layer `d` in `zone` of `row` (indices count bottom-to-top).
    static func destination(of d: LayerID, zone: LayerDropTarget.Zone, row: LayerRowModel, in doc: ChromaDocument) -> (LayerID?, Int) {
        var parent: LayerID?
        var index: Int
        switch zone {
        case .above:
            parent = row.state.parentID; index = row.state.index + 1
        case .below:
            if case .group(let g) = row.layer.content, g.isExpanded, !g.children.isEmpty {
                parent = row.id; index = g.children.count
            } else {
                parent = row.state.parentID; index = row.state.index
            }
        case .into:
            parent = row.id; index = row.layer.children?.count ?? 0
        }
        // Removing the dragged layer first shifts later siblings down by one.
        if let src = doc.siblings(of: d), doc.parentID(of: d) == parent, src.index < index { index -= 1 }
        return (parent, index)
    }

    // MARK: Keyboard

    func keyDown(_ e: NSEvent) -> Bool {
        guard renaming == nil else { return false }
        let rows = model.rows
        let doc = session.document
        let i = doc.activeLayerID.flatMap { id in rows.firstIndex { $0.id == id } }
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch e.specialKey {
        case .upArrow?, .downArrow?:
            let up = e.specialKey == .upArrow
            if mods.contains(.command) {
                if let id = doc.activeLayerID { session.moveLayer(id, by: up ? 1 : -1) }
            } else {
                let next = clamp((i ?? -1) + (up ? -1 : 1), 0, rows.count - 1)
                guard rows.indices.contains(next) else { return true }
                if mods.contains(.shift) { session.selectLayerRange(to: rows[next].id) } else { session.selectLayer(rows[next].id) }
            }
            return true
        case .leftArrow?, .rightArrow?:
            if let i, rows[i].layer.isGroup { session.setGroupExpanded(rows[i].id, e.specialKey == .rightArrow) }
            return true
        case .carriageReturn?, .enter?, .newline?:
            beginRename(doc.activeLayerID)
            return true
        case .delete?, .deleteForward?:
            session.deleteSelectedLayers()
            return true
        default:
            if e.charactersIgnoringModifiers == " " {
                if let i { session.setVisibility(rows[i].id, !rows[i].layer.isVisible) }
                return true
            }
            return false
        }
    }

    // MARK: Context menus

    func menu(for event: NSEvent) -> NSMenu? {
        guard let table else { return nil }
        let p = table.convert(event.locationInWindow, from: nil)
        let row = table.row(at: p)
        guard row >= 0, row < items.count, let model = model.row(items[row].layerID) else { return nil }
        switch items[row] {
        case .layer: return LayerMenus.layer(model, session: session, rename: { [weak self] in self?.beginRename(model.id) })
        case .effects: return LayerMenus.effects(model, session: session)
        case .effect(_, let k): return LayerMenus.effect(k, model, session: session)
        }
    }
}
