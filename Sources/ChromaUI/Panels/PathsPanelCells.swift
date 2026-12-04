// Paths list rows in AppKit: a thumbnail of the path over the canvas's aspect, then the name (italic for the
// Work Path and the vector mask) or the inline rename field. Same row height, padding and fills as the
// Layers list, laid out by hand.
import AppKit
import ChromaCore

/// What the list shows on top of a row's own content.
struct PathRowDecoration: Equatable {
    var isActive = false
    var isHovered = false
    var isRenaming = false
    var drop: LayerDropTarget.Zone?
}

final class PathRowCell: LayerListRowBase, NSTextFieldDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("PathRow")
    static let italicFont = NSFontManager.shared.convert(Theme.NS.textBody, toHaveTrait: .italicFontMask)

    weak var list: PathsListController?
    private(set) var id: UUID?
    private var row: PathRow?
    private var decoration = PathRowDecoration()
    let thumb = PathThumbnailView()
    private let nameLabel = NSTextField(labelWithString: "")
    private var renameBox: RenameFieldBox?
    private var nameSize: NSSize = .zero

    override func accessibilityLabel() -> String? { id.flatMap { list?.accessibilityLabel(for: $0) } }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? { id.flatMap { list?.accessibilityActions(for: $0) } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        nameLabel.textColor = Theme.NS.fg
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        nameLabel.cell?.truncatesLastVisibleLine = true
        nameLabel.setAccessibilityElement(false)
        addSubview(thumb)
        addSubview(nameLabel)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows `row` with the list's decoration; touches only what changed.
    func configure(_ row: PathRow, canvas: IntSize, _ d: PathRowDecoration, renameText: String) {
        let old = id == row.id ? self.row : nil
        id = row.id
        self.row = row
        thumb.show(row.path, canvas: canvas)
        if old?.name != row.name || old?.isSaved != row.isSaved {
            nameLabel.stringValue = row.name
            nameLabel.font = row.isSaved ? Theme.NS.textBody : Self.italicFont
            nameLabel.toolTip = row.isVectorMask ? "Select to edit the vector mask with the path tools"
                : row.isWorkPath ? "Double-click to save the Work Path" : "Double-click to rename"
            nameSize = nameLabel.singleLineSize
            needsLayout = true
        }
        guard d != decoration || old == nil else { return }
        decoration = d
        fillKind = d.isActive ? .active : d.isHovered ? .hover : .none
        dropZone = d.drop
        nameLabel.isHidden = d.isRenaming
        if d.isRenaming, renameBox == nil { beginRename(renameText) }
        if !d.isRenaming, let box = renameBox { box.removeFromSuperview(); renameBox = nil }
    }

    override func layout() {
        super.layout()
        let h = bounds.height, mid = h / 2
        let side = ThumbnailView.side
        let x = LayerRowMetrics.pad + Theme.space1
        thumb.frame = CGRect(x: x, y: (mid - side / 2).rounded(), width: side, height: side)
        let nameX = thumb.frame.maxX + LayerRowMetrics.nameGap
        let nameMax = max(bounds.width - LayerRowMetrics.pad - nameX, 0)
        let fit = nameSize
        nameLabel.frame = CGRect(x: nameX - 2, y: (mid - ceil(fit.height) / 2).rounded(), width: min(ceil(fit.width), nameMax + 4),
                                 height: ceil(fit.height))
        renameBox?.frame = CGRect(x: nameX, y: (mid - 11).rounded(), width: nameMax, height: 22)
    }

    /// Whether `point` (row coordinates) is on the thumbnail.
    func isOnThumbnail(_ point: CGPoint) -> Bool { thumb.frame.contains(point) }

    // MARK: Rename

    private func beginRename(_ text: String) {
        let box = RenameFieldBox(label: "Path name")
        box.field.stringValue = text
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

    /// The rename field while renaming (tests type into it).
    var renameField: NSTextField? { renameBox?.field }
}

/// A path drawn over the canvas's aspect: the canvas as a plate, the enclosed area filled in the muted gray
/// and the outline in the text color. Redrawn only when the path, the canvas size or the appearance changes.
final class PathThumbnailView: NSView {
    private var path: VectorPath?
    private var canvas = IntSize(width: 1, height: 1)
    private var outline: CGPath?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: ThumbnailView.side, height: ThumbnailView.side))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // the list handles clicks and drags

    func show(_ path: VectorPath, canvas: IntSize) {
        guard path != self.path || canvas != self.canvas else { return }
        if path.subpaths != self.path?.subpaths || path.initialFill != self.path?.initialFill || canvas != self.canvas {
            outline = path.filledPath(in: IntRect(origin: .zero, size: canvas).cgRect)
        }
        self.path = path
        self.canvas = canvas
        needsDisplay = true
    }

    /// The canvas's aspect, fitted and centred in the thumbnail.
    var plateRect: CGRect {
        let w = CGFloat(max(canvas.width, 1)), h = CGFloat(max(canvas.height, 1))
        let s = min(bounds.width / w, bounds.height / h)
        let size = CGSize(width: max((w * s).rounded(), 1), height: max((h * s).rounded(), 1))
        return CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
                      width: size.width, height: size.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let plate = plateRect
        cg.setFillColor(Theme.NS.surface.cgColor)
        cg.fill(plate)
        if let outline, !outline.isEmpty {
            let s = plate.width / CGFloat(max(canvas.width, 1))
            var t = CGAffineTransform(translationX: plate.minX, y: plate.minY).scaledBy(x: s, y: s)
            if let scaled = outline.copy(using: &t) {
                cg.saveGState()
                cg.clip(to: plate)
                cg.addPath(scaled)
                cg.setFillColor(Theme.NS.muted.withAlphaComponent(0.55).cgColor)
                cg.fillPath(using: .winding)
                cg.addPath(scaled)
                cg.setStrokeColor(Theme.NS.fg.cgColor)
                cg.setLineWidth(1)
                cg.setLineJoin(.round)
                cg.strokePath()
                cg.restoreGState()
            }
        }
        cg.setStrokeColor(Theme.NS.lineStrong.cgColor)
        cg.setLineWidth(1)
        cg.stroke(plate.insetBy(dx: 0.5, dy: 0.5))
    }
}
