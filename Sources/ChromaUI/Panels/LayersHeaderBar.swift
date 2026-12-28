// The Layers panel header (blend mode, Opacity, lock buttons, Fill) in AppKit.
//
// The header follows the active layer's summary through the LayerRowsModel listener and updates
// only controls whose values change.
//
// Controls act on the layer active when they're used. An Opacity/Fill edit (scrub, typing,
// ↑/↓, slider) previews live on the layer it started on and records one history step when it ends; selecting
// another layer first finishes the edit. Disabled controls say why in their help tag.
import AppKit
import ChromaCore
import SwiftUI

// MARK: - SwiftUI host

struct LayersHeaderBar: NSViewRepresentable {
    let session: EditorSession

    func makeCoordinator() -> LayersHeaderController { LayersHeaderController(session: session) }
    func makeNSView(context: Context) -> LayersHeaderView { context.coordinator.makeView() }
    func updateNSView(_ view: LayersHeaderView, context: Context) {}
    static func dismantleNSView(_ view: LayersHeaderView, coordinator: LayersHeaderController) { coordinator.detach() }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LayersHeaderView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? Theme.panelWidth, height: LayersHeaderView.height)
    }
}

// MARK: - Controller

@MainActor
final class LayersHeaderController {
    let session: EditorSession
    private var model: LayerRowsModel { session.layerRows }
    private(set) var view: LayersHeaderView?
    private var listener: Int?
    private(set) var state = LayersHeaderState(nil)

    init(session: EditorSession) { self.session = session }

    func makeView() -> LayersHeaderView {
        let v = LayersHeaderView()
        v.blend.target = self
        v.blend.action = #selector(blendChosen(_:))
        for kind in [PercentKind.opacity, .fill] {
            let c = v.percent(kind)
            c.live = { [weak self] value in self?.live(kind, value) }
            c.commit = { [weak self] value in self?.commit(kind, value) }
        }
        for b in v.locks { b.button.action = { [weak self] in self?.toggle(b.lock) } }
        view = v
        listener = model.addListener { [weak self] change in self?.modelChanged(change) }
        apply(LayersHeaderState(model.active, inkMode: session.document.colorMode == .cmyk), force: true)
        return v
    }

    func detach() {
        finishEdit()
        if let listener { model.removeListener(listener) }
        listener = nil
    }

    private func modelChanged(_ change: LayerRowsChange) {
        if change.activeChanged {
            // A delayed field callback must never reach the new layer.
            view?.percent(.opacity).dropDraft()
            view?.percent(.fill).dropDraft()
            clearDraft()
        }
        apply(LayersHeaderState(model.active, inkMode: session.document.colorMode == .cmyk), force: false)
    }

    /// 53 for the Float nearest to 0.53, not 52.999996, so that a typed percentage is the one that comes back.
    private static func percentage(_ fraction: Float) -> Double { NumberText.quantize(Double(fraction) * 100, precision: 3) }

    private func apply(_ s: LayersHeaderState, force: Bool) {
        guard let v = view, force || s != state else { return }
        let old = force ? nil : state
        state = s
        let reason: String? = s.hasLayer ? nil : "Select a layer first."
        if old?.inkMode != s.inkMode || old?.blendMode != s.blendMode || old?.isGroup != s.isGroup || old?.hasLayer != s.hasLayer {
            v.showBlend(s.blendMode, includesPassThrough: s.isGroup, inkMode: s.inkMode, enabled: s.hasLayer, reason: reason)
        }
        if old?.opacity != s.opacity || old?.hasLayer != s.hasLayer {
            v.percent(.opacity).show(s.hasLayer ? Self.percentage(s.opacity) : 100, enabled: s.hasLayer, reason: reason)
        }
        if old?.fillOpacity != s.fillOpacity || old?.hasLayer != s.hasLayer {
            v.percent(.fill).show(s.hasLayer ? Self.percentage(s.fillOpacity) : 100, enabled: s.hasLayer, reason: reason)
        }
        if old?.locks != s.locks || old?.hasLayer != s.hasLayer {
            for b in v.locks {
                let on = s.hasLayer && (b.lock == .all ? s.locks == .all : s.locks.contains(b.lock))
                b.show(on: on, enabled: s.hasLayer)
            }
        }
    }

    // MARK: Actions (act on the layer active when used)

    @objc func blendChosen(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String, let m = LayerBlendMode(rawValue: raw),
              let id = model.active?.id else { return }
        session.setBlendMode(id, m)
    }

    private var draft: (kind: PercentKind, id: LayerID)?

    private func clearDraft() {
        draft = nil
        if session.editingLayerHeader === self { session.editingLayerHeader = nil }
    }

    func live(_ kind: PercentKind, _ value: Double) {
        guard let id = model.active?.id else { return }
        // The setter settles other pending edits, including a different percentage field.
        if draft?.kind == kind { clearDraft() }
        set(kind, id, value, commit: false)
        draft = (kind, id)
        session.editingLayerHeader = self
    }

    /// The layer an open Opacity/Fill edit belongs to (diagnostics and tests).
    func draftLayer(_ kind: PercentKind) -> LayerID? { draft?.kind == kind ? draft?.id : nil }

    func commit(_ kind: PercentKind, _ value: Double) {
        guard let id = draftLayer(kind) else { return }
        clearDraft()
        set(kind, id, value, commit: true)
    }

    /// Settle before another command sees the live value. The next layer may have the same number.
    func finishEdit() {
        guard let (kind, id) = draft else { return }
        clearDraft()
        view?.percent(kind).dropDraft()
        guard let before = session.committedDocument.layer(id), let after = session.document.layer(id) else { return }
        switch kind {
        case .opacity where before.opacity != after.opacity: session.commit("Opacity")
        case .fill where before.fillOpacity != after.fillOpacity: session.commit("Fill Opacity")
        default: break
        }
    }

    private func set(_ kind: PercentKind, _ id: LayerID, _ value: Double, commit: Bool) {
        let committed = session.committedDocument.layer(id)
        /// `percentage` can round, so the committed value's own number brings that value back.
        func fraction(_ stored: Float?) -> Float { stored.flatMap { Self.percentage($0) == value ? $0 : nil } ?? Float(value / 100) }
        switch kind {
        case .opacity: session.setOpacity(id, fraction(committed?.opacity), commit: commit)
        case .fill: session.setFillOpacity(id, fraction(committed?.fillOpacity), commit: commit)
        }
    }

    private func toggle(_ lock: LayerLocks) {
        guard let active = model.active else { return }
        let on = lock == .all ? active.locks == .all : active.locks.contains(lock)
        var locks = active.locks
        if lock == .all { locks = on ? [] : .all } else if on { locks.remove(lock) } else { locks.insert(lock) }
        session.setLocks(active.id, locks)
    }
}

enum PercentKind: Hashable { case opacity, fill }

// MARK: - View

/// Header layout (as the SwiftUI header): 8 pt padding; row 1 the blend menu (flexible) and Opacity; row 2
/// "Lock", four 24 pt lock buttons and Fill on the right.
final class LayersHeaderView: NSView {
    static let height: CGFloat = 8 + 24 + 8 + 24 + 8
    let blend = NSPopUpButton(frame: .zero, pullsDown: false)
    private let opacity = PercentControlView(label: "Opacity")
    private let fill = PercentControlView(label: "Fill")
    private let lockLabel = NSTextField(labelWithString: "Lock")
    let locks: [LockButtonView] = [
        LockButtonView(symbol: "checkerboard.rectangle", name: "Lock transparent pixels", lock: .transparency),
        LockButtonView(symbol: "paintbrush.pointed", name: "Lock image pixels", lock: .pixels),
        LockButtonView(symbol: "arrow.up.and.down.and.arrow.left.and.right", name: "Lock position", lock: .position),
        LockButtonView(symbol: "lock", name: "Lock all", lock: .all),
    ]
    private var blendItems: (includesPassThrough: Bool, inkMode: Bool, built: Bool) = (false, false, false)

    override init(frame: NSRect) {
        super.init(frame: frame)
        blend.setAccessibilityLabel("Blend mode")
        blend.toolTip = "Blend mode"
        blend.font = Theme.NS.textBody
        lockLabel.font = Theme.NS.textLabel
        lockLabel.textColor = Theme.NS.muted
        for v in [blend, opacity, fill, lockLabel] as [NSView] { addSubview(v) }
        for b in locks { addSubview(b.button) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func percent(_ k: PercentKind) -> PercentControlView { k == .opacity ? opacity : fill }

    func showBlend(_ mode: LayerBlendMode, includesPassThrough: Bool, inkMode: Bool = false, enabled: Bool, reason: String?) {
        if !blendItems.built || blendItems.includesPassThrough != includesPassThrough || blendItems.inkMode != inkMode {
            blendItems = (includesPassThrough, inkMode, true)
            let menu = NSMenu()
            menu.autoenablesItems = false
            func add(_ m: LayerBlendMode) {
                let item = NSMenuItem(title: m.displayName, action: nil, keyEquivalent: "")
                item.representedObject = m.rawValue
                if inkMode && m != .normal && m != .passThrough {
                    item.isEnabled = false
                    item.toolTip = "This blend mode is unavailable for native CMYK plates."
                }
                menu.addItem(item)
            }
            if includesPassThrough { add(.passThrough); menu.addItem(.separator()) }
            for (i, section) in LayerBlendMode.menuSections.enumerated() {
                if i > 0 { menu.addItem(.separator()) }
                section.forEach(add)
            }
            blend.menu = menu
        }
        if let item = blend.menu?.items.first(where: { ($0.representedObject as? String) == mode.rawValue }) { blend.select(item) }
        blend.isEnabled = enabled
        blend.toolTip = reason ?? "Blend mode"
    }

    override func layout() {
        super.layout()
        let pad = Theme.space2
        let w = bounds.width
        var y = pad
        let ow = opacity.fittingWidth
        opacity.frame = CGRect(x: w - pad - ow, y: y, width: ow, height: 24)
        let bh = blend.intrinsicContentSize.height
        blend.frame = CGRect(x: pad, y: y + ((24 - bh) / 2).rounded(), width: max(opacity.frame.minX - Theme.space2 - pad, 40), height: bh)
        y += 24 + Theme.space2
        let ls = lockLabel.singleLineSize
        lockLabel.frame = CGRect(x: pad - 2, y: y + ((24 - ls.height) / 2).rounded(), width: ceil(ls.width), height: ceil(ls.height))
        var x = pad - 2 + ceil(ls.width) - 2 + Theme.space1
        for b in locks {
            b.button.frame = CGRect(x: x, y: y, width: 24, height: 24)
            x += 24 + Theme.space1
        }
        let fw = fill.fittingWidth
        fill.frame = CGRect(x: w - pad - fw, y: y, width: fw, height: 24)
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { needsLayout = true }
        super.setFrameSize(newSize)
    }
}

/// A lock toggle: icon button tinted when on.
@MainActor
final class LockButtonView {
    let button = IconButton(size: 24)
    let lock: LayerLocks
    private let symbol: String
    private let name: String

    init(symbol: String, name: String, lock: LayerLocks) {
        self.symbol = symbol
        self.name = name
        self.lock = lock
        button.setSymbol(symbol, size: 12)
        button.setAccessibilityLabel(name)
        button.toolTip = name
    }

    func show(on: Bool, enabled: Bool) {
        button.isSelected = on
        button.isEnabled = enabled
        button.setSymbol(on && lock == .all ? "lock.fill" : symbol, size: 12)
        button.setAccessibilityValue(on ? "On" : "Off")
        button.toolTip = enabled ? name : "Select a layer first."
    }
}

// MARK: - Percent control

/// Scrubbable label, a percent field and a slider in a popover (Opacity, Fill). Edits preview live
/// (`live`) and end with one `commit`.
final class PercentControlView: NSView, NSTextFieldDelegate {
    var live: ((Double) -> Void)?
    var commit: ((Double) -> Void)?

    private let title: String
    private let scrub: ScrubLabelView
    private let box = FieldBoxView()
    private let field = NSTextField(string: "100")
    private let unit = NSTextField(labelWithString: "%")
    private let warning = SymbolView("exclamationmark.circle.fill", size: 10, tint: Theme.NS.danger)
    private let chevron = IconButton(size: 20)
    private var popover: NSPopover?

    /// The layer's value; the field shows it unless an edit is open.
    private var value: Double = 100
    /// An open edit: the value it started from and its current value.
    private var draft: (start: Double, current: Double)?
    private var enabled = true
    private var keyTask: Task<Void, Never>?
    /// The text the control last put in the field. While it stands, nobody has typed.
    private var shownText = ""
    private var focused = false { didSet { box.focused = focused } }
    private var invalid = false { didSet { box.invalid = invalid; warning.isHidden = !invalid; needsLayout = true } }

    static let fieldWidth: CGFloat = 54
    // DOCK & WORKSPACE: use Theme.NS tabular-digit system font instead of SF Mono.
    static let font = Theme.NS.textData

    init(label: String) {
        title = label
        scrub = ScrubLabelView(title: label)
        super.init(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Self.font
        field.alignment = .right
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        // Assistive apps read a text field through its cell.
        field.cell?.setAccessibilityLabel(label)
        unit.font = Theme.NS.textLabel
        unit.textColor = Theme.NS.muted
        unit.setAccessibilityElement(false)
        warning.isHidden = true
        warning.toolTip = "Enter a number from 0 to 100"
        chevron.setSymbol("chevron.down", size: 9, weight: .semibold)
        chevron.setAccessibilityLabel("\(label) slider")
        chevron.toolTip = "Show the \(label.lowercased()) slider"
        chevron.action = { [weak self] in self?.showSlider() }
        scrub.onScrub = { [weak self] dx, fine, ended in self?.scrubbed(dx, fine: fine, ended: ended) }
        for v in [scrub, box, chevron] as [NSView] { addSubview(v) }
        for v in [warning, field, unit] as [NSView] { box.addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// The field's text (tests).
    var displayedText: String { field.stringValue }

    var fittingWidth: CGFloat { ceil(scrub.width) + Theme.space1 + Self.fieldWidth + Theme.space1 + 20 }

    /// Shows the layer's value (ignored while an edit is open, unless the edit's value landed).
    func show(_ v: Double, enabled: Bool, reason: String?) {
        value = v
        if let d = draft, d.current == v { draft = nil }
        if draft == nil, !focused || field.stringValue == shownText { display(v) }
        if enabled != self.enabled {
            self.enabled = enabled
            field.isEnabled = enabled
            field.textColor = enabled ? Theme.NS.fg : Theme.NS.muted
            scrub.isEnabled = enabled
            chevron.isEnabled = enabled
            box.enabled = enabled
        }
        let help = reason ?? "Drag to change \(title.lowercased()). ⇧ for bigger steps, ⌥ for finer."
        if scrub.toolTip != help { scrub.toolTip = help }
        field.toolTip = reason
    }

    private func display(_ v: Double) {
        shownText = NumberText.format(v, precision: 0)
        if field.stringValue != shownText { field.stringValue = shownText }
        invalid = false
    }

    /// Drops an open edit without committing (the layer it belonged to is no longer active).
    func dropDraft() {
        guard draft != nil else { return }
        draft = nil
        display(value)
        keyTask?.cancel()
        popover?.close()
    }

    private func setLive(_ v: Double) { setLive(exactly: NumberText.quantize(clamp(v, 0, 100), precision: 0)) }

    private func setLive(exactly q: Double) {
        let start = draft?.start ?? value
        guard q != (draft?.current ?? value) else { return }
        draft = (start, q)
        display(q)
        live?(q)
    }

    private func endEdit() {
        guard let d = draft else { return }
        if d.current != d.start { commit?(d.current) } else { draft = nil }
    }

    // MARK: Scrub

    private var scrubStart: Double?

    private func scrubbed(_ dx: CGFloat, fine: Double, ended: Bool) {
        guard enabled else { return }
        if ended { scrubStart = nil; endEdit(); return }
        let start = scrubStart ?? draft?.current ?? value
        scrubStart = start
        let v = start + Double(dx) * 0.5 * fine
        // Back at the number the drag started from: the exact value behind it.
        let isBack = NumberText.quantize(clamp(v, 0, 100), precision: 0) == NumberText.quantize(start, precision: 0)
        if isBack { setLive(exactly: start) } else { setLive(v) }
    }

    // MARK: Field

    func controlTextDidBeginEditing(_ obj: Notification) { focused = true }
    func controlTextDidEndEditing(_ obj: Notification) { focused = false; finish() }

    func controlTextDidChange(_ obj: Notification) {
        // Live while typing a valid value; a bad one is reported when leaving the field.
        if let v = NumberText.parse(field.stringValue), (0...100).contains(v) {
            invalid = false
            let q = NumberText.quantize(v, precision: 0)
            let start = draft?.start ?? value
            if q != (draft?.current ?? value) { draft = (start, q); live?(q) }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let shift = NSEvent.modifierFlags.contains(.shift)
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): finish(); return true
        case #selector(NSResponder.cancelOperation(_:)):
            display(draft?.current ?? value)
            return true
        case #selector(NSResponder.moveUp(_:)): step(shift ? 10 : 1); return true
        case #selector(NSResponder.moveDown(_:)): step(shift ? -10 : -1); return true
        case #selector(NSResponder.moveUpAndModifySelection(_:)): step(10); return true
        case #selector(NSResponder.moveDownAndModifySelection(_:)): step(-10); return true
        default: return false
        }
    }

    private func finish() {
        guard field.stringValue != shownText else { display(draft?.current ?? value); endEdit(); return }
        guard let v = NumberText.parse(field.stringValue) else { invalid = true; return }
        let q = NumberText.quantize(clamp(v, 0, 100), precision: 0)
        // A finer stored value than the field shows stays as it is until another number is entered.
        if q != NumberText.quantize(draft?.current ?? value, precision: 0) { setLive(q) }
        display(q)
        endEdit()
    }

    private func step(_ n: Double) {
        let base = NumberText.parse(field.stringValue) ?? (draft?.current ?? value)
        setLive(base + n)
        display(draft?.current ?? value)
        keyTask?.cancel()
        keyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.endEdit()
        }
    }

    // MARK: Slider popover

    private func showSlider() {
        if let p = popover, p.isShown { p.close(); return }
        let p = NSPopover()
        p.behavior = .transient
        let host = NSHostingController(rootView: PercentSliderPopover(initial: draft?.current ?? value, name: title,
            onChange: { [weak self] v in self?.setLive(v) },
            onEnd: { [weak self] in self?.endEdit() }))
        p.contentViewController = host
        popover = p
        p.show(relativeTo: chevron.bounds, of: chevron, preferredEdge: .maxY)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let h = bounds.height
        let sw = ceil(scrub.width)
        scrub.frame = CGRect(x: 0, y: 0, width: sw, height: h)
        box.frame = CGRect(x: sw + Theme.space1, y: ((h - 22) / 2).rounded(), width: Self.fieldWidth, height: 22)
        chevron.frame = CGRect(x: box.frame.maxX + Theme.space1, y: ((h - 20) / 2).rounded(), width: 20, height: 20)
        // Inside the field: 6 pt padding, [warning] text "%" with 2 pt gaps.
        let inner = box.bounds.insetBy(dx: Theme.space1 + 2, dy: 0)
        let us = unit.singleLineSize
        unit.frame = CGRect(x: inner.maxX - ceil(us.width) + 2, y: ((22 - us.height) / 2).rounded(), width: ceil(us.width), height: ceil(us.height))
        var left = inner.minX
        if !warning.isHidden {
            let ws = warning.intrinsicContentSize
            warning.frame = CGRect(x: left, y: ((22 - ws.height) / 2).rounded(), width: ws.width, height: ws.height)
            left += ws.width + 2
        }
        let fh = ceil(Self.font.ascender - Self.font.descender + Self.font.leading) + 2
        field.frame = CGRect(x: left - 2, y: ((22 - fh) / 2).rounded(), width: max(unit.frame.minX - left + 4, 10), height: fh)
    }
}

/// The percent field's well: stage fill, line border; accent when focused, danger when the text is invalid.
final class FieldBoxView: NSView {
    var focused = false { didSet { needsDisplay = true } }
    var invalid = false { didSet { needsDisplay = true } }
    var enabled = true { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = Theme.radiusSmall
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = (enabled ? Theme.NS.stage : Theme.NS.bg).cgColor
        layer?.borderColor = (invalid ? Theme.NS.danger : focused ? Theme.NS.accent : Theme.NS.line).cgColor
        layer?.borderWidth = focused || invalid ? 1.5 : 1
    }
}

/// A label you drag left/right to change a value (↔ cursor, text brightens on hover). ⇧ ×10, ⌥ ×0.1.
final class ScrubLabelView: NSView {
    private let text: NSTextField
    var onScrub: ((CGFloat, Double, Bool) -> Void)?
    var isEnabled = true { didSet { updateColor(); window?.invalidateCursorRects(for: self) } }
    private var hovering = false { didSet { updateColor() } }
    private var downX: CGFloat?
    private var dragged = false
    private var tracking: NSTrackingArea?

    init(title: String) {
        text = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        text.font = Theme.NS.textLabel
        text.lineBreakMode = .byClipping
        addSubview(text)
        updateColor()
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    var width: CGFloat { text.singleLineSize.width - 4 }

    private func updateColor() {
        text.textColor = !isEnabled ? Theme.NS.muted.withAlphaComponent(0.7) : (hovering || downX != nil ? Theme.NS.fg : Theme.NS.muted)
    }

    override func layout() {
        super.layout()
        let s = text.singleLineSize
        text.frame = CGRect(x: -2, y: ((bounds.height - s.height) / 2).rounded(), width: ceil(s.width), height: ceil(s.height))
    }

    override func resetCursorRects() { if isEnabled { addCursorRect(bounds, cursor: .resizeLeftRight) } }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = isEnabled }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        downX = event.locationInWindow.x
        dragged = false
        updateColor()
    }
    override func mouseDragged(with event: NSEvent) {
        guard let x0 = downX else { return }
        let dx = event.locationInWindow.x - x0
        guard dragged || abs(dx) >= 1 else { return }
        dragged = true
        let mods = event.modifierFlags
        onScrub?(dx, mods.contains(.option) ? 0.1 : (mods.contains(.shift) ? 10 : 1), false)
    }
    override func mouseUp(with event: NSEvent) {
        if dragged { onScrub?(0, 1, true) }
        downX = nil
        dragged = false
        updateColor()
    }
}

/// The slider in the Opacity/Fill popover (the shared Aurora slider).
private struct PercentSliderPopover: View {
    @State var value: Double
    var name: String
    var onChange: (Double) -> Void
    var onEnd: () -> Void

    init(initial: Double, name: String, onChange: @escaping (Double) -> Void, onEnd: @escaping () -> Void) {
        _value = State(initialValue: initial)
        self.name = name
        self.onChange = onChange
        self.onEnd = onEnd
    }

    var body: some View {
        ChromaSlider(value: Binding(get: { value }, set: { value = $0; onChange($0) }), range: 0...100, step: 1, accessibilityName: name) {
            if !$0 { onEnd() }
        }
        .frame(width: 160)
        .padding(Theme.space3)
    }
}
