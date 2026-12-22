// AppKit versions of the shared panel pieces (`ChromaButtonStyle`, `.chroma` checkbox, `PanelSection` title,
// `FactRow`, `EmptyNote`) for panels that update on every selection. Same tokens (`Theme.NS`), sizes and states
// as the SwiftUI originals.
import AppKit
import ChromaCore
import QuartzCore

// MARK: - Labelled button

/// Labelled button (Aurora): secondary (surface fill, strong line) or ghost; darkens and shrinks to 97% when
/// pressed (no scale under reduced motion); disabled is flat on the stage color, doesn't press, and says why in its
/// help tag. 28 pt tall, 12 pt padding, 12 pt medium title. Space presses it under Full Keyboard Access.
final class ChromaButtonView: NSView {
    enum Kind { case secondary, ghost }
    var action: (() -> Void)?
    private let kind: Kind
    private let label = NSTextField(labelWithString: "")
    private let darken = CALayer.still()
    private let ring = CALayer.still()
    private var pressed = false { didSet { if pressed != oldValue { needsDisplay = true; applyScale() } } }
    private(set) var isEnabled = true
    private var reason: String?
    /// What it does, shown as the help tag while the button is enabled.
    var help: String? { didSet { toolTip = reason ?? help } }

    init(_ title: String, kind: Kind = .secondary) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = Theme.radius
        darken.cornerRadius = Theme.radius
        darken.backgroundColor = NSColor.black.withAlphaComponent(0.14).cgColor
        darken.isHidden = true
        ring.borderWidth = 2
        ring.cornerRadius = Theme.radius + 2
        ring.isHidden = true
        // DOCK & WORKSPACE: use Theme.NS token for macOS-consistent typography.
        label.font = Theme.NS.textButton
        label.stringValue = title
        label.setAccessibilityElement(false)
        addSubview(label)
        layer?.addSublayer(darken)
        layer?.addSublayer(ring)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var intrinsicContentSize: NSSize {
        let s = label.singleLineSize
        return NSSize(width: ceil(s.width) - 4 + Theme.space3 * 2, height: Theme.hitMin)
    }

    /// Enables the button, or disables it with the reason shown as its help tag.
    func setEnabled(_ enabled: Bool, reason: String? = nil) {
        guard enabled != isEnabled || reason != self.reason else { return }
        isEnabled = enabled
        self.reason = enabled ? nil : reason
        toolTip = self.reason ?? help
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let s = label.singleLineSize
        label.frame = CGRect(x: ((bounds.width - ceil(s.width)) / 2).rounded(), y: ((bounds.height - ceil(s.height)) / 2 - 0.5).rounded(.down),
                             width: ceil(s.width), height: ceil(s.height))
        darken.frame = bounds
        ring.frame = bounds.insetBy(dx: -4, dy: -4)
        applyScale()
    }

    override func updateLayer() {
        let fill: NSColor? = !isEnabled ? Theme.NS.stage : (kind == .secondary ? Theme.NS.surface : nil)
        layer?.backgroundColor = fill?.cgColor
        layer?.borderWidth = kind == .secondary ? 1 : 0
        layer?.borderColor = Theme.NS.lineStrong.cgColor
        label.textColor = isEnabled ? Theme.NS.fg : Theme.NS.muted
        darken.isHidden = !(pressed && isEnabled)
        ring.borderColor = Theme.NS.fg.cgColor
    }

    private func applyScale() {
        guard let layer else { return }
        let s: CGFloat = pressed && isEnabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.97 : 1
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        var t = CATransform3DMakeTranslation(c.x, c.y, 0)
        t = CATransform3DScale(t, s, s, 1)
        t = CATransform3DTranslate(t, -c.x, -c.y, 0)
        CATransaction.begin()
        CATransaction.setAnimationDuration(Theme.dur1)
        CATransaction.setAnimationTimingFunction(Theme.NS.ease)
        layer.sublayerTransform = t
        CATransaction.commit()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        pressed = true
        var inside = true
        tracking: while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            inside = bounds.contains(convert(e.locationInWindow, from: nil))
            if e.type == .leftMouseDragged { pressed = inside } else { break tracking }
        }
        pressed = false
        if inside { action?() }
    }

    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled && !NSApp.isHandlingMouseEvent }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func becomeFirstResponder() -> Bool { ring.isHidden = false; return true }
    override func resignFirstResponder() -> Bool { ring.isHidden = true; return true }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " || event.keyCode == 36 { if isEnabled { action?() } } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool { guard isEnabled else { return false }; action?(); return true }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func accessibilityHelp() -> String? { reason ?? help }
}

// MARK: - Checkbox

/// The `.chroma` checkbox: a 16 pt rounded box (accent when on, surface with a strong line when off, hover tint),
/// a check drawn on, and a 13 pt label; 28 pt tall. Space toggles under Full Keyboard Access. Disabled, it is flat on
/// the stage color, keeps showing its state and says why in its help tag.
final class ChromaCheckboxView: NSView {
    var onToggle: ((Bool) -> Void)?
    private(set) var isOn = false
    private(set) var isEnabled = true
    private var reason: String?
    /// What it does, shown as the help tag while the checkbox is enabled.
    var help: String? { didSet { toolTip = reason ?? help } }
    private let box = CALayer.still()
    private let check = CAShapeLayer()
    private let ring = CALayer.still()
    private let label = NSTextField(labelWithString: "")
    private var hovering = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    init(_ title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        box.cornerRadius = Theme.radiusSmall
        check.fillColor = nil
        check.lineWidth = 1.75
        check.lineCap = .round
        check.lineJoin = .round
        check.strokeEnd = 0
        ring.borderWidth = 2
        ring.cornerRadius = Theme.radiusSmall + 2
        ring.isHidden = true
        for l in [box, check, ring] { layer?.addSublayer(l) }
        label.font = Theme.NS.textBody
        label.stringValue = title
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: 16 + Theme.space2 + ceil(label.singleLineSize.width) - 4, height: Theme.hitMin)
    }

    /// Enables the checkbox, or disables it with the reason shown as its help tag.
    func setEnabled(_ enabled: Bool, reason: String? = nil) {
        guard enabled != isEnabled || reason != self.reason else { return }
        isEnabled = enabled
        self.reason = enabled ? nil : reason
        toolTip = self.reason ?? help
        needsDisplay = true
    }

    func setOn(_ on: Bool, animated: Bool) {
        guard on != isOn else { return }
        isOn = on
        let animate = animated && window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(!animate)
        CATransaction.setAnimationDuration(Theme.dur2)
        CATransaction.setAnimationTimingFunction(Theme.NS.ease)
        check.strokeEnd = on ? 1 : 0
        CATransaction.commit()
        setAccessibilityValue(on ? 1 : 0)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let b = CGRect(x: 0, y: ((bounds.height - 16) / 2).rounded(), width: 16, height: 16)
        box.frame = b
        ring.frame = b.insetBy(dx: -4, dy: -4)
        check.frame = b
        let r = CGRect(x: 0, y: 0, width: 16, height: 16).insetBy(dx: 3.5, dy: 3.5)
        // The SwiftUI check: from left-middle down to the lower third, up to the top right (y down).
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r.minX, y: r.midY + r.height * 0.05))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY - r.height * 0.1))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + r.height * 0.12))
        check.path = p
        check.isGeometryFlipped = false
        let s = label.singleLineSize
        label.frame = CGRect(x: 16 + Theme.space2 - 2, y: ((bounds.height - s.height) / 2).rounded(), width: ceil(s.width), height: ceil(s.height))
    }

    override func updateLayer() {
        let on: NSColor = isOn ? Theme.NS.accent : hovering ? Theme.NS.hoverTint : Theme.NS.surface
        box.backgroundColor = (isEnabled ? on : Theme.NS.stage).cgColor
        box.borderWidth = isOn && isEnabled ? 0 : 1
        box.borderColor = Theme.NS.lineStrong.cgColor
        check.strokeColor = (isEnabled ? Theme.NS.onAccent : Theme.NS.muted).cgColor
        ring.borderColor = Theme.NS.fg.cgColor
        label.textColor = isEnabled ? Theme.NS.fg : Theme.NS.muted
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { toggle() }
    }
    override func mouseDown(with event: NSEvent) {}

    private func toggle() {
        guard isEnabled else { return }
        setOn(!isOn, animated: true)
        onToggle?(isOn)
    }

    override var acceptsFirstResponder: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled && !NSApp.isHandlingMouseEvent }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func becomeFirstResponder() -> Bool { ring.isHidden = false; return true }
    override func resignFirstResponder() -> Bool { ring.isHidden = true; return true }
    override func keyDown(with event: NSEvent) { if event.charactersIgnoringModifiers == " " { toggle() } else { super.keyDown(with: event) } }
    override func accessibilityPerformPress() -> Bool { guard isEnabled else { return false }; toggle(); return true }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func accessibilityHelp() -> String? { reason ?? help }
}

// MARK: - Text pieces

extension NSTextField {
    /// A label in a panel type role.
    static func panelLabel(_ text: String = "", font: NSFont, color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = font
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        l.maximumNumberOfLines = 1
        return l
    }
}

/// A label/value fact: 11 pt medium muted label, 11 pt monospaced value you can select and copy, on one baseline.
/// VoiceOver reads it as one element ("Size, 120 × 80 px").
final class FactRowView: NSView {
    // DOCK & WORKSPACE: use Theme.NS tabular-digit system font instead of SF Mono.
    static let valueFont = Theme.NS.textData
    private let label = NSTextField.panelLabel(font: Theme.NS.textLabel, color: Theme.NS.muted)
    private let value = NSTextField.panelLabel(font: FactRowView.valueFont, color: Theme.NS.fg)
    private var labelSize: NSSize = .zero
    private var valueSize: NSSize = .zero

    init(_ title: String) {
        super.init(frame: .zero)
        label.stringValue = title
        value.isSelectable = true
        value.alignment = .right
        label.setAccessibilityElement(false)
        value.setAccessibilityElement(false)
        addSubview(label)
        addSubview(value)
        labelSize = label.singleLineSize
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func set(_ text: String) {
        guard text != value.stringValue || valueSize == .zero else { return }
        value.stringValue = text
        valueSize = value.singleLineSize
        setAccessibilityLabel("\(label.stringValue), \(text)")
        needsLayout = true
    }

    var height: CGFloat { ceil(max(labelSize.height, valueSize.height)) }

    override func layout() {
        super.layout()
        // First-text baseline: align both baselines with the taller line's.
        let lb = label.font.map { $0.ascender } ?? 0, vb = value.font.map { $0.ascender } ?? 0
        let base = max(lb, vb)
        label.frame = CGRect(x: -2, y: (base - lb).rounded(), width: ceil(labelSize.width), height: ceil(labelSize.height))
        let vw = min(ceil(valueSize.width), max(bounds.width - ceil(labelSize.width) - Theme.space2, 0) + 4)
        value.frame = CGRect(x: bounds.width - vw + 2, y: (base - vb).rounded(), width: vw, height: ceil(valueSize.height))
    }
}

// MARK: - Disclosure header

/// A collapsible section's header row (28 pt): a chevron that turns down when open and the title in the heading role.
/// The whole row toggles; it tints on hover, shows the focus ring under Full Keyboard Access, and VoiceOver reads it
/// as a disclosure triangle. Under reduced motion the chevron snaps instead of turning.
final class DisclosureHeaderView: NSView {
    var onToggle: ((Bool) -> Void)?
    private(set) var isOpen = true
    private let label = NSTextField.panelLabel(font: NSFont.systemFont(ofSize: 13, weight: .semibold), color: Theme.NS.fg)
    private let chevron = SymbolLayer()
    private let tint = CALayer.still()
    private let ring = CALayer.still()
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    var title: String {
        get { label.stringValue }
        set { if newValue != label.stringValue { label.stringValue = newValue; setAccessibilityLabel(newValue); needsLayout = true } }
    }

    init(_ title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        tint.cornerRadius = Theme.radiusSmall
        ring.borderWidth = 2
        ring.cornerRadius = Theme.radiusSmall + 2
        ring.isHidden = true
        layer?.addSublayer(tint)
        layer?.addSublayer(chevron)
        layer?.addSublayer(ring)
        label.stringValue = title
        label.setAccessibilityElement(false)
        addSubview(label)
        chevron.set(Symbols.image("chevron.right", size: 9, weight: .semibold), scale: 2)
        chevron.transform = CATransform3DMakeRotation(.pi / 2, 0, 0, 1)
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityLabel(title)
        setAccessibilityValue(1)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    func setOpen(_ open: Bool, animated: Bool) {
        guard open != isOpen else { return }
        isOpen = open
        let animate = animated && window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let to: CGFloat = open ? .pi / 2 : 0
        if animate {
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.fromValue = open ? 0 : CGFloat.pi / 2
            a.toValue = to
            a.duration = Theme.dur1
            a.timingFunction = Theme.NS.ease
            chevron.add(a, forKey: "turn")
        }
        chevron.transform = CATransform3DMakeRotation(to, 0, 0, 1)
        setAccessibilityValue(open ? 1 : 0)
        setAccessibilityExpanded(open)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        chevron.set(chevron.image, scale: window?.backingScaleFactor ?? 2)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        tint.frame = bounds.insetBy(dx: -Theme.space1, dy: 0)
        ring.frame = bounds.insetBy(dx: -Theme.space1 - 2, dy: -2)
        let t = chevron.transform
        chevron.transform = CATransform3DIdentity
        chevron.place(in: CGRect(x: 0, y: 0, width: 12, height: bounds.height))
        chevron.transform = t
        let s = label.singleLineSize
        label.frame = CGRect(x: 16 - 2, y: ((bounds.height - s.height) / 2).rounded(), width: max(bounds.width - 16, 0) + 4, height: ceil(s.height))
    }

    override func updateLayer() {
        tint.backgroundColor = hovering ? Theme.NS.hoverTint.cgColor : nil
        chevron.tint = Theme.NS.muted
        chevron.resolveColors()
        ring.borderColor = Theme.NS.fg.cgColor
        label.textColor = Theme.NS.fg
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { toggle() }
    }

    func toggle() {
        setOpen(!isOpen, animated: true)
        onToggle?(isOpen)
    }

    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled && !NSApp.isHandlingMouseEvent }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func becomeFirstResponder() -> Bool { ring.isHidden = false; return true }
    override func resignFirstResponder() -> Bool { ring.isHidden = true; return true }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49, 36: toggle()                                   // Space, Return
        case 124: if !isOpen { toggle() }                       // →
        case 123: if isOpen { toggle() }                        // ←
        default: super.keyDown(with: event)
        }
    }
    override func accessibilityPerformPress() -> Bool { toggle(); return true }
}

// MARK: - Number field with a unit

/// A number field in a 24 pt well with its unit after the number (W/H, resolution). Commits on Return or when focus
/// leaves; Escape restores the shown value; ↑/↓ step by 1 (⇧ 10) without committing. Invalid text keeps the field
/// open with a danger border and says why in its help tag.
final class UnitFieldView: NSView, NSTextFieldDelegate {
    var onCommit: ((Double) -> Void)?
    let name: String
    private let box = FieldBoxView()
    private let field = NSTextField(string: "")
    private let suffix = NSTextField(labelWithString: "")
    private(set) var value: Double = 0
    private var precision = 0
    private var range: ClosedRange<Double> = 0...1
    private var enabled = true
    private var refreshText = false
    /// The text `show` last put in the field. While it stands, nobody has typed.
    private var shownText = ""
    private var focused = false { didSet { box.focused = focused } }
    private var invalid = false { didSet { if invalid != oldValue { box.invalid = invalid; updateHelp() } } }
    private var reason: String?

    static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let height: CGFloat = 24

    init(name: String) {
        self.name = name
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
        field.cell?.setAccessibilityLabel(name)
        suffix.font = Theme.NS.textLabel
        suffix.textColor = Theme.NS.muted
        suffix.setAccessibilityElement(false)
        addSubview(box)
        box.addSubview(field)
        box.addSubview(suffix)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// The text shown (tests).
    var text: String { field.stringValue }
    /// What VoiceOver calls the field (defaults to `name`).
    var accessibilityName: String = "" { didSet { field.cell?.setAccessibilityLabel(accessibilityName) } }

    /// Shows a value (kept out of the text while the user is typing, unless it was their own commit landing).
    func show(_ v: Double, precision: Int, unit: String, range: ClosedRange<Double>, enabled: Bool = true, reason: String? = nil) {
        value = v
        self.precision = precision
        self.range = range
        if suffix.stringValue != unit { suffix.stringValue = unit; needsLayout = true }
        if !focused || refreshText || field.stringValue == shownText { display(v) }
        if enabled != self.enabled {
            self.enabled = enabled
            field.isEnabled = enabled
            field.textColor = enabled ? Theme.NS.fg : Theme.NS.muted
            box.enabled = enabled
        }
        self.reason = enabled ? nil : reason
        updateHelp()
    }

    private func display(_ v: Double) {
        refreshText = false
        shownText = NumberText.format(v, precision: precision)
        if field.stringValue != shownText { field.stringValue = shownText }
        invalid = false
    }

    private func updateHelp() {
        let help = invalid ? "Enter a number from \(NumberText.format(range.lowerBound, precision: precision)) to \(NumberText.format(range.upperBound, precision: precision))." : reason
        if field.toolTip != help { field.toolTip = help }
        field.setAccessibilityHelp(help)
    }

    /// Types `text` and commits it as Return would (tests and scripted walkthroughs).
    func enter(_ text: String) {
        field.stringValue = text
        finish()
    }

    func controlTextDidBeginEditing(_ obj: Notification) { focused = true }
    func controlTextDidEndEditing(_ obj: Notification) { finish(); focused = false }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let shift = NSEvent.modifierFlags.contains(.shift)
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): finish(); textView.selectAll(nil); return true
        case #selector(NSResponder.cancelOperation(_:)):
            display(value)
            return true
        case #selector(NSResponder.moveUp(_:)): step(shift ? 10 : 1); return true
        case #selector(NSResponder.moveDown(_:)): step(shift ? -10 : -1); return true
        case #selector(NSResponder.moveUpAndModifySelection(_:)): step(10); return true
        case #selector(NSResponder.moveDownAndModifySelection(_:)): step(-10); return true
        default: return false
        }
    }

    private func step(_ n: Double) {
        let base = NumberText.parse(field.stringValue) ?? value
        field.stringValue = NumberText.format(min(max(base + n, range.lowerBound), range.upperBound), precision: precision)
        invalid = false
    }

    private func finish() {
        guard field.stringValue != shownText else { invalid = false; return }
        guard let v = NumberText.parse(field.stringValue), v.isFinite else { invalid = true; return }
        let q = NumberText.quantize(min(max(v, range.lowerBound), range.upperBound), precision: precision)
        invalid = false
        field.stringValue = NumberText.format(q, precision: precision)
        if q != NumberText.quantize(value, precision: precision) {
            refreshText = true
            onCommit?(q)
        }
    }

    override func layout() {
        super.layout()
        box.frame = CGRect(x: 0, y: ((bounds.height - Self.height) / 2).rounded(), width: bounds.width, height: Self.height)
        let inner = box.bounds.insetBy(dx: Theme.space1 + 2, dy: 0)
        let us = suffix.singleLineSize
        let uw = suffix.stringValue.isEmpty ? 0 : ceil(us.width)
        suffix.frame = CGRect(x: inner.maxX - uw + 2, y: ((Self.height - us.height) / 2).rounded(), width: uw, height: ceil(us.height))
        let fh = ceil(Self.font.ascender - Self.font.descender + Self.font.leading) + 2
        let right = uw > 0 ? suffix.frame.minX + 2 : inner.maxX + 2
        field.frame = CGRect(x: inner.minX - 2, y: ((Self.height - fh) / 2).rounded(), width: max(right - inner.minX, 10), height: fh)
    }
}

// MARK: - Pop-up menu

/// A pop-up button over `(id, title)` items (nil id = separator) that reports the chosen id. `select` shows a value
/// without reporting it.
final class MenuPopUpView: NSPopUpButton {
    var onSelect: ((String) -> Void)?
    private var shown: [String] = []

    init(name: String) {
        super.init(frame: .zero, pullsDown: false)
        font = Theme.NS.textBody
        setAccessibilityLabel(name)
        toolTip = name
        target = self
        action = #selector(chose(_:))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setItems(_ items: [(id: String?, title: String)]) {
        let key = items.map { "\($0.id ?? "—")|\($0.title)" }
        guard key != shown else { return }
        shown = key
        let menu = NSMenu()
        for i in items {
            if let id = i.id {
                let item = NSMenuItem(title: i.title, action: nil, keyEquivalent: "")
                item.representedObject = id
                menu.addItem(item)
            } else {
                menu.addItem(.separator())
            }
        }
        self.menu = menu
    }

    func select(id: String) {
        if let item = itemArray.first(where: { ($0.representedObject as? String) == id }), selectedItem !== item { select(item) }
    }

    var selectedID: String? { selectedItem?.representedObject as? String }

    /// Chooses an item as a click would (tests).
    func choose(_ id: String) {
        select(id: id)
        onSelect?(id)
    }

    @objc private func chose(_ sender: Any?) {
        if let id = selectedID { onSelect?(id) }
    }
}

// MARK: - Color swatch

/// A color chip button (40 × 24): the color, or a checkerboard for transparent; a strong line around it, a darker
/// line on hover, shrinks to 90% when pressed, focus ring under Full Keyboard Access.
final class ColorSwatchView: NSView {
    var action: (() -> Void)?
    var color: RGBA? { didSet { if color != oldValue { needsDisplay = true; updateAccessibility() } } }
    /// How `color` is shown: as the canvas of the document it belongs to shows it.
    var colors: InterfaceColors = .sRGB { didSet { if colors != oldValue { needsDisplay = true } } }
    private var hovering = false { didSet { if hovering != oldValue { needsDisplay = true } } }
    private var pressed = false { didSet { if pressed != oldValue { applyScale() } } }
    private var focused = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    private let name: String

    init(name: String) {
        self.name = name
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(name)
        updateAccessibility()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    private func updateAccessibility() {
        if let c = color { setAccessibilityValue("#\(c.hex)"); toolTip = "\(name): #\(c.hex). Click to change." }
        else { setAccessibilityValue("Transparent"); toolTip = "\(name): transparent. Click to choose a color." }
    }

    override func draw(_ dirtyRect: NSRect) {
        let chip = bounds.insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(roundedRect: chip, xRadius: Theme.radiusSmall, yRadius: Theme.radiusSmall)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        if let c = color {
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.setFillColor(colors.previewCGColor(c.withAlpha(1)))
                ctx.fill(chip)
            }
        } else {
            NSColor.white.setFill(); chip.fill()
            NSColor(white: 0.8, alpha: 1).setFill()
            let s: CGFloat = 5
            var y = chip.minY, row = 0
            while y < chip.maxY {
                var x = chip.minX + (row % 2 == 0 ? 0 : s)
                while x < chip.maxX { NSRect(x: x, y: y, width: s, height: s).fill(); x += s * 2 }
                y += s; row += 1
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        (hovering ? Theme.NS.muted : Theme.NS.lineStrong).setStroke()
        path.lineWidth = 1
        let inset = NSBezierPath(roundedRect: chip.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.radiusSmall, yRadius: Theme.radiusSmall)
        inset.lineWidth = 1
        inset.stroke()
        if focused {
            Theme.NS.fg.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: Theme.radiusSmall + 2, yRadius: Theme.radiusSmall + 2)
            ring.lineWidth = 2
            ring.stroke()
        }
    }

    private func applyScale() {
        guard let layer else { return }
        let s: CGFloat = pressed && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.9 : 1
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        var t = CATransform3DMakeTranslation(c.x, c.y, 0)
        t = CATransform3DScale(t, s, s, 1)
        t = CATransform3DTranslate(t, -c.x, -c.y, 0)
        CATransaction.begin()
        CATransaction.setAnimationDuration(Theme.dur1)
        CATransaction.setAnimationTimingFunction(Theme.NS.ease)
        layer.sublayerTransform = t
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        pressed = true
        var inside = true
        tracking: while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            inside = bounds.contains(convert(e.locationInWindow, from: nil))
            if e.type == .leftMouseDragged { pressed = inside } else { break tracking }
        }
        pressed = false
        if inside { action?() }
    }
    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled && !NSApp.isHandlingMouseEvent }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override func becomeFirstResponder() -> Bool { focused = true; return true }
    override func resignFirstResponder() -> Bool { focused = false; return true }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " || event.keyCode == 36 { action?() } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool { action?(); return true }
}
