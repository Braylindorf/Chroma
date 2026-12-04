// Layers list rows in AppKit: the layer row (eye, indentation, clip arrow, disclosure, thumbnails with the
// paint-target outline, name / inline rename, fx badge, lock) and the effect rows under a styled layer. Laid
// out by hand (no Auto Layout) and configured from `LayerRowState`: `configure` touches only what changed, so a
// selection change re-tints one row and a stroke swaps one thumbnail.
//
// Geometry follows the SwiftUI rows these replace: 44 pt layer rows and 24 pt effect rows, 4 pt padding and
// spacing, 14 pt per indentation level, 32 pt thumbnails, 24 pt eye buttons, and as much space after the
// thumbnails as the eye leaves before them.
import AppKit
import ChromaCore

/// What the list shows on top of a row's own state (owned by the list, not the document).
struct LayerRowDecoration: Equatable {
    var isRenaming = false
    var drop: LayerDropTarget.Zone?
    var isHovered = false
    var effectsExpanded = true
}

/// The parts of a layer row a click can land on (buttons handle their own clicks).
enum LayerRowPart: Equatable {
    case blank, name, thumbnail, mask, vectorMask, fx
}

enum LayerRowMetrics {
    static let height: CGFloat = 44
    static let effectHeight: CGFloat = 24
    /// Space above a layer's "Effects" row. The SwiftUI list had 8 pt there by accident (implicit stack spacing);
    /// without it the effect rows sit as close to their layer as the next layer does to them.
    static let effectsGap: CGFloat = 0
    static let indent: CGFloat = 14
    static let pad: CGFloat = Theme.space1
    static let gap: CGFloat = Theme.space1
    /// Space between the last thumbnail and the name: the same visible space as on the thumbnail's other side
    /// (two gaps plus the eye symbol's side bearing inside its 24 pt button).
    static let nameGap: CGFloat = Theme.space3
    /// A row with both masks shrinks them, then drops the link symbol, to leave its name this much.
    static let nameMin: CGFloat = 48
    static let maskMin: CGFloat = 20
    /// Extra indentation of an individual effect's name under the "Effects" header.
    static let effectChildIndent: CGFloat = Theme.space4

    /// Leading x of a layer row's 32 pt thumbnail / type-icon slot.
    @MainActor static func thumbnailSlotX(for s: LayerRowState, clipArrowWidth: CGFloat? = nil) -> CGFloat {
        var x = pad + 24 + gap
        let indentEnd = x + CGFloat(s.depth) * indent + (s.isClippingMask ? indent : 0)
        x = indentEnd + gap
        if s.isClippingMask {
            let width = clipArrowWidth ?? (Symbols.image("arrow.turn.left.down", size: 10)?.size.width ?? 0)
            x += max(width - indent, 0) + gap
        }
        if s.groupExpanded != nil {
            x += 20 + gap
        }
        return x
    }

    /// Visual left edge of the layer's preview thumbnail (or type icon when the layer has no pixel thumbnail).
    @MainActor static func thumbnailVisualMinX(for s: LayerRowState, clipArrowWidth: CGFloat? = nil) -> CGFloat {
        let slotX = thumbnailSlotX(for: s, clipArrowWidth: clipArrowWidth)
        guard s.hasThumbnail else { return slotX }
        let fitted = ImageSampling.fitted(s.canvas, maxSide: Int(ThumbnailView.side))
        return slotX + (ThumbnailView.side - CGFloat(fitted.width)) / 2
    }

    /// Leading inset of the 11 pt eye symbol inside its 24 pt button, snapped for `scale`.
    @MainActor static func effectEyeLeadingInset(scale: CGFloat) -> CGFloat {
        let w = Symbols.image("eye", size: 11)?.size.width ?? 15
        return ((12 - w / 2) * scale).rounded() / scale
    }
}

// MARK: - Row background and drop feedback

/// Fill, hover tint and drop indicators shared by both row kinds.
class LayerListRowBase: NSView {
    private let fill = CALayer.still()
    private let lineTop = CALayer.still()
    private let lineBottom = CALayer.still()
    private let intoBorder = CALayer.still()
    enum Fill { case none, hover, selected, active }
    var fillKind: Fill = .none { didSet { if fillKind != oldValue { needsDisplay = true } } }
    /// Empty space at the top of the row that the fill and drop feedback leave out.
    var topInset: CGFloat = 0 { didSet { if topInset != oldValue { needsLayout = true } } }
    /// What the row shows and the list that names it.
    var accessibilityItem: (list: LayersListController, item: LayerListItem)? { nil }
    override func accessibilityLabel() -> String? { accessibilityItem.flatMap { $0.list.accessibilityCellLabel(for: $0.item) } }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? { accessibilityItem.flatMap { $0.list.accessibilityActions(for: $0.item) } }

    var contentRect: CGRect { CGRect(x: 0, y: topInset, width: bounds.width, height: max(bounds.height - topInset, 0)) }
    var dropZone: LayerDropTarget.Zone? {
        didSet {
            guard dropZone != oldValue else { return }
            lineTop.isHidden = dropZone != .above
            lineBottom.isHidden = dropZone != .below
            intoBorder.isHidden = dropZone != .into
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(fill)
        intoBorder.borderWidth = 2
        intoBorder.cornerRadius = Theme.radiusSmall
        for l in [lineTop, lineBottom, intoBorder] { l.isHidden = true; l.zPosition = 10; layer?.addSublayer(l) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { needsLayout = true }
        super.setFrameSize(newSize)
    }

    override func layout() {
        super.layout()
        let c = contentRect
        fill.frame = c
        lineTop.frame = CGRect(x: 0, y: c.minY, width: c.width, height: 2)
        lineBottom.frame = CGRect(x: 0, y: c.maxY - 2, width: c.width, height: 2)
        intoBorder.frame = c
    }

    override func updateLayer() {
        let c: NSColor? = switch fillKind {
        case .none: nil
        case .hover: Theme.NS.hoverTint
        case .selected: Theme.NS.selectedTintHalf
        case .active: Theme.NS.selectedTint
        }
        fill.backgroundColor = c?.cgColor
        let accent = Theme.NS.accent.cgColor
        lineTop.backgroundColor = accent
        lineBottom.backgroundColor = accent
        intoBorder.borderColor = accent
    }
}

// MARK: - Layer row

final class LayerRowCell: LayerListRowBase, NSTextFieldDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("LayerRow")

    weak var list: LayersListController?
    private(set) var id: LayerID?
    override var accessibilityItem: (list: LayersListController, item: LayerListItem)? { list.flatMap { l in id.map { (l, .layer($0)) } } }
    private var state: LayerRowState?
    private var decoration = LayerRowDecoration()

    private let eye = IconButton(size: 24)
    private let clipArrow = SymbolView("arrow.turn.left.down", size: 10)
    private let disclosure = IconButton(size: 20)
    private let thumb = ThumbnailView(isMask: false)
    private let typeIcon = LayerTypeIconView(frame: .zero)
    private let kindBadge = KindBadgeView()
    private let link = SymbolView("link", size: 8)
    private let mask = MaskThumbView(.layer)
    private let vectorMask = MaskThumbView(.vector)
    private let nameLabel = NSTextField(labelWithString: "")
    private var renameBox: RenameFieldBox?
    private let fx = FxBadgeView()
    private let lock = SymbolView("lock", size: 10)

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        nameLabel.font = Theme.NS.textBody
        nameLabel.textColor = Theme.NS.fg
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        nameLabel.cell?.truncatesLastVisibleLine = true
        nameLabel.toolTip = "Double-click to rename"
        nameLabel.setAccessibilityElement(false)
        clipArrow.setAccessibilityElement(true)
        clipArrow.setAccessibilityRole(.image)
        clipArrow.setAccessibilityLabel("Clipped to the layer below")
        lock.setAccessibilityElement(true)
        lock.setAccessibilityRole(.image)
        lock.setAccessibilityLabel("Locked")
        link.setAccessibilityElement(false)
        for v in [eye, clipArrow, disclosure, thumb, typeIcon, kindBadge, link, mask, vectorMask, nameLabel, fx, lock] as [NSView] { addSubview(v) }
        eye.action = { [weak self] in self.map { $0.list?.eyeClicked($0.id) } }
        disclosure.action = { [weak self] in
            guard let self, let id, let expanded = state?.groupExpanded else { return }
            list?.session.setGroupExpanded(id, !expanded)
        }
        fx.chevron.action = { [weak self] in self.map { $0.list?.toggleEffects($0.id) } }
        mask.press = { [weak self] in self.map { $0.list?.maskClicked($0.id) } }
        vectorMask.press = { [weak self] in self.map { $0.list?.vectorMaskClicked($0.id) } }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows `row` with the list's decoration. Only properties whose inputs changed are touched.
    func configure(_ row: LayerRowModel, _ d: LayerRowDecoration) {
        let s = row.state
        let old = id == row.id ? state : nil
        id = row.id
        if old != s || decoration != d {
            state = s
            decoration = d
            apply(s, old: old, d, colors: row.colors)
        }
        // Thumbnails key on tile versions: cheap when unchanged.
        if s.hasThumbnail {
            thumb.show(layer: row.layer, key: row.thumbnails.layer, canvas: s.canvas, colorSpace: row.colorSpace)
        }
        if s.mask != nil {
            mask.thumb.show(layer: row.layer, key: row.thumbnails.mask, canvas: s.canvas, colorSpace: row.colorSpace)
        }
        if s.vectorMask != nil {
            vectorMask.thumb.show(layer: row.layer, key: row.thumbnails.vectorMask, canvas: s.canvas, colorSpace: row.colorSpace)
        }
    }

    private func apply(_ s: LayerRowState, old: LayerRowState?, _ d: LayerRowDecoration, colors: InterfaceColors) {
        fillKind = s.isActive ? .active : s.isSelected ? .selected : d.isHovered ? .hover : .none
        dropZone = d.drop
        alphaValue = s.isEffectivelyVisible ? 1 : 0.6
        if old?.isVisible != s.isVisible || old?.name != s.name {
            eye.setSymbol(s.isVisible ? "eye" : "eye.slash", size: 12)
            eye.symbolTint = s.isVisible ? Theme.NS.fg : Theme.NS.muted
            eye.setAccessibilityLabel(s.isVisible ? "Hide \(s.name)" : "Show \(s.name)")
            eye.toolTip = s.isVisible ? "Hide layer. ⌥-click to show only this layer." : "Show layer"
        }
        clipArrow.isHidden = !s.isClippingMask
        disclosure.isHidden = s.groupExpanded == nil
        if let expanded = s.groupExpanded, old?.groupExpanded != expanded || old?.name != s.name {
            disclosure.setSymbol("chevron.right", size: 10, weight: .semibold)
            disclosure.setRotation(expanded ? .pi / 2 : 0, animated: false)
            disclosure.setAccessibilityLabel(expanded ? "Collapse \(s.name)" : "Expand \(s.name)")
        }
        thumb.isHidden = !s.hasThumbnail
        typeIcon.isHidden = s.hasThumbnail
        if !s.hasThumbnail, old == nil || old?.kind != s.kind || old?.groupExpanded != s.groupExpanded
            || old?.adjustmentKind != s.adjustmentKind || old?.solidColor != s.solidColor
            || old?.solidColorProfileDigest != s.solidColorProfileDigest || old?.hasThumbnail != s.hasThumbnail {
            typeIcon.show(s, colors: colors)
        }
        let badge: String? = s.hasThumbnail ? (s.kind == .text ? "textformat" : s.kind == .shape ? "square.on.circle" : nil) : nil
        kindBadge.setSymbol(badge)
        if old?.kind != s.kind { thumb.toolTip = s.kind == .pixels ? "Click to paint on the layer. ⌘-click to select its pixels." : nil }
        thumb.isTarget = s.isActive && !s.paintsMask && s.kind == .pixels
        link.isHidden = s.mask == nil
        mask.isHidden = s.mask == nil
        if let m = s.mask { mask.show(enabled: m.isEnabled, isTarget: s.paintsMask) }
        vectorMask.isHidden = s.vectorMask == nil
        if let m = s.vectorMask { vectorMask.show(enabled: m.isEnabled, isTarget: false) }
        if old?.name != s.name { nameLabel.stringValue = s.name }
        fx.isHidden = s.style == nil
        if let style = s.style {
            fx.show(name: s.name, effectsVisible: style.hasVisibleEffects, expanded: d.effectsExpanded)
        }
        lock.isHidden = s.locks.isEmpty
        if !s.locks.isEmpty { lock.setSymbol(s.locks == .all ? "lock.fill" : "lock", size: 10) }
        nameLabel.isHidden = d.isRenaming
        if d.isRenaming, renameBox == nil { beginRename(s.name) }
        if !d.isRenaming, let box = renameBox { box.removeFromSuperview(); renameBox = nil }
        // Selection, visibility and hover change colors only: no layout pass (it's the costly part).
        if let o = old, !Self.geometryDiffers(o, s), layoutRenaming == d.isRenaming { return }
        layoutRenaming = d.isRenaming
        if old?.name != s.name { nameSize = nameLabel.singleLineSize }
        needsLayout = true
    }

    private var layoutRenaming = false
    private var nameSize: NSSize = .zero

    /// Whether two states lay the row out differently.
    private static func geometryDiffers(_ a: LayerRowState, _ b: LayerRowState) -> Bool {
        a.depth != b.depth || a.isClippingMask != b.isClippingMask || (a.groupExpanded == nil) != (b.groupExpanded == nil)
            || a.hasThumbnail != b.hasThumbnail || a.mask?.isLinked != b.mask?.isLinked
            || (a.vectorMask == nil) != (b.vectorMask == nil) || a.name != b.name
            || (a.style == nil) != (b.style == nil) || a.locks.isEmpty != b.locks.isEmpty || (a.locks == .all) != (b.locks == .all)
            || a.kind != b.kind || a.canvas != b.canvas
    }

    override func layout() {
        super.layout()
        guard let s = state else { return }
        let h = bounds.height, mid = h / 2
        let pad = LayerRowMetrics.pad, gap = LayerRowMetrics.gap
        func center(_ v: NSView, x: CGFloat, size: CGSize) { v.frame = CGRect(x: x, y: (mid - size.height / 2).rounded(), width: size.width, height: size.height) }
        var x = pad
        center(eye, x: x, size: CGSize(width: 24, height: 24))
        x += 24 + gap
        let indentEnd = x + CGFloat(s.depth) * LayerRowMetrics.indent + (s.isClippingMask ? LayerRowMetrics.indent : 0)
        x = indentEnd + gap
        if s.isClippingMask {
            let size = clipArrow.intrinsicContentSize
            center(clipArrow, x: x - LayerRowMetrics.indent, size: size)
            x += max(size.width - LayerRowMetrics.indent, 0) + gap
        }
        if s.groupExpanded != nil {
            center(disclosure, x: x, size: CGSize(width: 20, height: 20))
            x += 20 + gap
        }
        let side = ThumbnailView.side
        let thumbFrame = CGRect(x: x, y: (mid - side / 2).rounded(), width: side, height: side)
        thumb.frame = thumbFrame
        typeIcon.frame = thumbFrame
        let b = kindBadge.intrinsicContentSize
        kindBadge.frame = CGRect(x: thumbFrame.maxX - b.width + 2, y: thumbFrame.maxY - b.height + 2, width: b.width, height: b.height)
        x += side + gap
        let linkWidth = link.intrinsicContentSize.width + gap
        var maskSide = side, showsLink = true
        if s.mask != nil, s.vectorMask != nil {
            let trailing = (s.locks.isEmpty ? 0 : lock.intrinsicContentSize.width + gap) + (s.style == nil ? 0 : FxBadgeView.width + gap)
            let start = x + 2 * (side + gap) + LayerRowMetrics.nameGap - gap
            var short = LayerRowMetrics.nameMin - (bounds.width - pad - trailing - gap - start - linkWidth)
            if short > 0 {
                maskSide = max(LayerRowMetrics.maskMin, (side - short / 2).rounded(.down))
                short -= 2 * (side - maskSide)
                showsLink = short <= 0
            }
        }
        link.alphaValue = showsLink && s.mask?.isLinked == true ? 1 : 0
        if s.mask != nil {
            if showsLink {
                center(link, x: x, size: link.intrinsicContentSize)
                x += linkWidth
            }
            mask.frame = CGRect(x: x, y: thumbFrame.minY, width: maskSide, height: side)
            x += maskSide + gap
        }
        if s.vectorMask != nil {
            vectorMask.frame = CGRect(x: x, y: thumbFrame.minY, width: maskSide, height: side)
            x += maskSide + gap
        }
        x += LayerRowMetrics.nameGap - gap
        var r = bounds.width - pad
        if !s.locks.isEmpty {
            let l = lock.intrinsicContentSize
            center(lock, x: r - l.width, size: l)
            r -= l.width + gap
        }
        if s.style != nil {
            center(fx, x: r - FxBadgeView.width, size: CGSize(width: FxBadgeView.width, height: 24))
            r -= FxBadgeView.width + gap
        }
        let nameMax = max(r - gap - x, 0)
        let fit = nameSize
        // NSTextField insets its text by the line fragment padding (2 pt); SwiftUI's Text starts at its frame.
        center(nameLabel, x: x - 2, size: CGSize(width: min(ceil(fit.width), nameMax + 4), height: ceil(fit.height)))
        renameBox?.frame = CGRect(x: x, y: (mid - 11).rounded(), width: nameMax, height: 22)
    }

    /// Visual left edge of the layer's preview thumbnail or type icon in row coordinates (tests).
    var thumbnailVisualMinX: CGFloat {
        guard let s = state else { return thumb.frame.minX }
        guard s.hasThumbnail else { return typeIcon.frame.minX }
        let fitted = ImageSampling.fitted(s.canvas, maxSide: Int(ThumbnailView.side))
        return thumb.frame.minX + (thumb.bounds.width - CGFloat(fitted.width)) / 2
    }

    /// Which part of the row is under `point` (in the row's coordinates).
    func part(at point: CGPoint) -> LayerRowPart {
        guard let s = state else { return .blank }
        if !mask.isHidden, mask.frame.contains(point) { return .mask }
        if !vectorMask.isHidden, vectorMask.frame.contains(point) { return .vectorMask }
        if !fx.isHidden, fx.textFrame(in: self).contains(point) { return .fx }
        if thumb.frame.contains(point) { return .thumbnail }
        if !nameLabel.isHidden, nameLabel.frame.insetBy(dx: 0, dy: -4).contains(point), !s.name.isEmpty { return .name }
        return .blank
    }

    func setHoveredButton(_ view: NSView?) {
        for b in [eye, disclosure, fx.chevron] { b.isHovered = b === view }
    }

    func hitButton(at point: CGPoint) -> IconButton? {
        for b in [eye, disclosure, fx.chevron] where !b.isHidden && !(b.superview?.isHidden ?? false) {
            if b.convert(b.bounds, to: self).contains(point) { return b }
        }
        return nil
    }

    // MARK: Rename

    private func beginRename(_ name: String) {
        let box = RenameFieldBox(label: "Layer name")
        box.field.stringValue = name
        box.field.delegate = self
        addSubview(box)
        renameBox = box
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.makeFirstResponder(box.field)
        box.field.currentEditor()?.selectAll(nil)
    }

    /// Return or focus loss commits; Escape cancels.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) { finishRename(commit: false); return true }
        if selector == #selector(NSResponder.insertNewline(_:)) { finishRename(commit: true); return true }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) { finishRename(commit: true) }

    private func finishRename(commit: Bool) {
        guard let box = renameBox, let id else { return }
        let text = box.field.stringValue
        renameBox = nil
        box.field.delegate = nil
        list?.finishRename(id, commit ? text : nil)
        box.removeFromSuperview()
    }
}

/// The inline rename field: plain text on the surface color with a 1.5 pt accent border (as before).
final class RenameFieldBox: NSView {
    let field = NSTextField(string: "")

    init(label: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = Theme.radiusSmall
        layer?.borderWidth = 1.5
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Theme.NS.textBody
        field.textColor = Theme.NS.fg
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.placeholderString = label
        // Assistive apps read a text field through its cell.
        field.cell?.setAccessibilityLabel(label)
        addSubview(field)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        let h = ceil(field.intrinsicContentSize.height)
        field.frame = CGRect(x: Theme.space1, y: ((bounds.height - h) / 2).rounded(), width: max(bounds.width - Theme.space1 * 2, 0), height: h)
    }
    override func updateLayer() {
        layer?.backgroundColor = Theme.NS.surface.cgColor
        layer?.borderColor = Theme.NS.accent.cgColor
    }
}

/// Text/shape badge on a thumbnail's corner: an 8 pt bold symbol on a small surface-colored plate.
final class KindBadgeView: NSView {
    private let symbol = SymbolView("textformat", size: 8, weight: .bold, tint: Theme.NS.fg)
    private var name: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = 3
        addSubview(symbol)
        isHidden = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSymbol(_ name: String?) {
        isHidden = name == nil
        guard let name, name != self.name else { return }
        self.name = name
        symbol.setSymbol(name, size: 8, weight: .bold)
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        let s = symbol.intrinsicContentSize
        return NSSize(width: s.width + 4, height: s.height + 4)
    }
    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); symbol.frame = bounds.insetBy(dx: 2, dy: 2) }
    override func updateLayer() { layer?.backgroundColor = Theme.NS.surface.cgColor }
}

/// A mask's thumbnail: a button for VoiceOver ("Layer mask" or "Vector mask"), clicks come through the list (so a drag that
/// starts here still moves the layer). Shows a red X when the mask is off and the target outline when the
/// paint tools edit the mask.
final class MaskThumbView: NSView {
    enum Kind { case layer, vector }
    private let kind: Kind
    let thumb = ThumbnailView(isMask: true)
    private let cross = SymbolView("xmark", size: 18, weight: .bold, tint: Theme.NS.danger)
    var press: (() -> Void)?

    init(_ kind: Kind) {
        self.kind = kind
        super.init(frame: NSRect(x: 0, y: 0, width: ThumbnailView.side, height: ThumbnailView.side))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        addSubview(thumb)
        addSubview(cross)
        layer?.masksToBounds = false
        toolTip = kind == .layer ? "Click to paint on the mask. ⌘-click to select it, ⇧-click to turn it off or on."
            : "Vector mask. ⌘-click to select its shape, ⇧-click to turn it off or on."
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(enabled: Bool, isTarget: Bool) {
        cross.isHidden = enabled
        thumb.isTarget = isTarget
        setAccessibilityLabel((kind == .layer ? "Layer mask" : "Vector mask") + (enabled ? "" : ", off"))
        setAccessibilityValue(isTarget ? "Painting here" : nil)
    }

    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // the list handles clicks and drags
    override func layout() {
        super.layout()
        thumb.frame = bounds
        let c = cross.intrinsicContentSize
        cross.frame = CGRect(x: (bounds.width - c.width) / 2, y: (bounds.height - c.height) / 2, width: c.width, height: c.height)
    }
    override func accessibilityPerformPress() -> Bool { press?(); return true }
}

/// "fx" on a styled layer's row plus the chevron that shows or hides its effect rows.
final class FxBadgeView: NSView {
    static let width: CGFloat = 40
    let chevron = IconButton(size: 20)
    private let text = NSTextField(labelWithString: "fx")
    private var name = ""

    static let font: NSFont = {
        let base = NSFont.systemFont(ofSize: 12, weight: .semibold)
        var d = base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor
        d = d.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold.rawValue,
                                          NSFontDescriptor.TraitKey.symbolic: NSFontDescriptor.SymbolicTraits.italic.rawValue]])
        return NSFont(descriptor: d, size: 12) ?? base
    }()

    override init(frame: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 24))
        text.font = Self.font
        text.alignment = .center
        text.toolTip = "Layer effects. Double-click to edit them; drag onto another layer to move them, ⌥-drag to copy."
        text.setAccessibilityElement(false)
        addSubview(text)
        addSubview(chevron)
        chevron.setSymbol("chevron.down", size: 9, weight: .semibold)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(name: String, effectsVisible: Bool, expanded: Bool) {
        text.textColor = effectsVisible ? Theme.NS.fg : Theme.NS.muted
        let animate = window != nil && self.name == name
        self.name = name
        chevron.setRotation(expanded ? 0 : -.pi / 2, animated: animate)
        chevron.setAccessibilityLabel(expanded ? "Hide effects of \(name)" : "Show effects of \(name)")
        chevron.toolTip = expanded ? "Hide the effects list" : "Show the effects list"
        setAccessibilityLabel("Layer effects" + (effectsVisible ? "" : ", hidden"))
    }

    func textFrame(in view: NSView) -> CGRect { convert(CGRect(x: 0, y: 0, width: 20, height: bounds.height), to: view) }

    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        let h = ceil(text.intrinsicContentSize.height)
        text.frame = CGRect(x: 0, y: ((bounds.height - h) / 2).rounded(), width: 20, height: h)
        chevron.frame = CGRect(x: 20, y: ((bounds.height - 20) / 2).rounded(), width: 20, height: 20)
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only the chevron is a control; the "fx" text belongs to the row (double-click, drag).
        let p = convert(point, from: superview)
        return chevron.frame.contains(p) ? chevron.hitTest(convert(p, to: chevron.superview)) ?? chevron : nil
    }
}

// MARK: - Effect rows

/// "Effects" (the style's master switch) or one effect, under a styled layer's row.
final class EffectRowCell: LayerListRowBase {
    static let identifier = NSUserInterfaceItemIdentifier("EffectRow")

    weak var list: LayersListController?
    private(set) var item: LayerListItem?
    override var accessibilityItem: (list: LayersListController, item: LayerListItem)? { list.flatMap { l in item.map { (l, $0) } } }
    private let eye = IconButton(size: 24)
    private let title = NSTextField(labelWithString: "")
    private var eyeVisualMinX: CGFloat = 0
    private var titleIndent: CGFloat = 0
    private var shown: (title: String, on: Bool, dimmed: Bool)?

    /// Frame of the visibility toggle button (tests).
    var eyeFrame: CGRect { eye.frame }
    /// Visual left edge of the visibility toggle's eye glyph in row coordinates (tests).
    var eyeSymbolMinX: CGFloat { eye.frame.minX + LayerRowMetrics.effectEyeLeadingInset(scale: window?.backingScaleFactor ?? 2) }
    /// Frame of the effect title label (tests).
    var titleFrame: CGRect { title.frame }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        title.font = Theme.NS.textLabel
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.setAccessibilityElement(false)
        addSubview(eye)
        addSubview(title)
        toolTip = "Double-click to edit. Drag onto another layer to move, ⌥-drag to copy."
        eye.action = { [weak self] in
            guard let self, let item else { return }
            list?.toggleEffect(item)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ item: LayerListItem, row: LayerRowModel, hovered: Bool) {
        self.item = item
        let s = row.state
        guard let style = s.style else { return }
        let layerName = s.name
        let oldEyeVisualMinX = eyeVisualMinX
        let oldTitleIndent = titleIndent
        var t = "Effects", on = style.isEnabled, dimmed = false
        var eyeName = on ? "Hide effects of \(layerName)" : "Show effects of \(layerName)"
        eyeVisualMinX = LayerRowMetrics.thumbnailVisualMinX(for: s)
        titleIndent = 0
        if case .effect(_, let k) = item {
            t = k.displayName
            on = k.isEnabled(in: style)
            dimmed = !style.isEnabled
            eyeName = on ? "Hide \(k.displayName)" : "Show \(k.displayName)"
            titleIndent = LayerRowMetrics.effectChildIndent
        }
        fillKind = hovered ? .hover : .none
        topInset = item == .effects(row.id) ? LayerRowMetrics.effectsGap : 0
        alphaValue = s.isEffectivelyVisible ? 1 : 0.6
        if shown?.title != t || shown?.on != on || shown?.dimmed != dimmed {
            if shown?.title != t { needsLayout = true }
            shown = (t, on, dimmed)
            title.stringValue = t
            let color = on && !dimmed ? Theme.NS.fg : Theme.NS.muted
            title.textColor = color
            eye.setSymbol(on ? "eye" : "eye.slash", size: 11)
            eye.symbolTint = color
        }
        if eye.accessibilityLabel() != eyeName {
            eye.setAccessibilityLabel(eyeName)
            eye.toolTip = eyeName
        }
        if eyeVisualMinX != oldEyeVisualMinX || titleIndent != oldTitleIndent { needsLayout = true }
    }

    func setHoveredButton(_ view: NSView?) { eye.isHovered = eye === view }
    func hitButton(at point: CGPoint) -> IconButton? { eye.frame.contains(point) ? eye : nil }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // The gap above "Effects" belongs to nothing (clicks there do nothing, as before).
        let p = convert(point, from: superview)
        return p.y < topInset ? nil : super.hitTest(point)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let mid = contentRect.midY
        let scale = window?.backingScaleFactor ?? 2
        let eyeX = ((eyeVisualMinX - LayerRowMetrics.effectEyeLeadingInset(scale: scale)) * scale).rounded() / scale
        eye.frame = CGRect(x: eyeX, y: (mid - 12).rounded(), width: 24, height: 24)
        let x = eye.frame.maxX + LayerRowMetrics.gap + titleIndent
        let fit = title.singleLineSize
        let maxW = max(bounds.width - LayerRowMetrics.pad - LayerRowMetrics.gap - x, 0)
        title.frame = CGRect(x: x - 2, y: (mid - ceil(fit.height) / 2).rounded(), width: min(ceil(fit.width), maxW + 4), height: ceil(fit.height))
    }
}

// MARK: - Row view

/// The table's row view: no system selection drawing (rows draw their own tint). It answers for the row when asked
/// directly; through the table, assistive apps read the cell (`LayerListRowBase`). Built when an assistive app asks,
/// not on every update.
final class LayerListRowView: NSTableRowView {
    weak var list: LayersListController?
    var item: LayerListItem?

    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawBackground(in dirtyRect: NSRect) {}
    override var isEmphasized: Bool { get { false } set {} }

    override func accessibilityLabel() -> String? { item.flatMap { list?.accessibilityLabel(for: $0) } }
    override func accessibilityValue() -> Any? { item.flatMap { list?.accessibilityValue(for: $0) } }
    override func isAccessibilitySelected() -> Bool { item.map { list?.accessibilitySelected($0) ?? false } ?? false }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? { item.flatMap { list?.accessibilityActions(for: $0) } }
}

extension NSTextField {
    /// The label's one-line size for its whole text. (`intrinsicContentSize` of a truncating label is
    /// measured against its current width, so it can't grow back after a narrow layout.)
    var singleLineSize: NSSize {
        cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 100_000, height: 1_000)) ?? intrinsicContentSize
    }
}
