// Draws tool overlays, guides, slices, color samplers and the brush outline above the Metal canvas with
// CoreGraphics in view space: 1-pt lines with a contrasting halo, fixed-size handles and labels.
import AppKit
import ChromaCore
import ChromaTools

final class CanvasOverlayView: NSView {
    struct TransformLabel: Equatable {
        let text: String
        let anchor: CGPoint
    }

    struct ArtboardMark: Equatable {
        let name: String
        let rect: IntRect
    }

    /// Supplies everything the overlay draws; set by the canvas.
    struct Content {
        var transform: CGAffineTransform = .identity
        var documentSize: IntSize = .zero
        var zoom: Double = 1
        var items: [OverlayItem] = []
        var transformLabel: TransformLabel?
        var guides: [Guide] = []
        /// Document annotations, drawn whatever tool is active (`Document.slices`, `Document.colorSamplers`).
        var slices: [Slice] = []
        var samplers: [ColorSampler] = []
        var artboards: [ArtboardMark] = []
        var pendingGuide: (Guide.Orientation, Double)?
        /// Brush outline at the pointer (view point, diameter in view points).
        var brush: (center: CGPoint, diameter: CGFloat)?
        /// The shape of `brush` and of the tool's `.brushOutline` items.
        var brushShape = BrushOutlineShape.circle
        /// Crosshair at the pointer for tiny brushes.
        var pointerCrosshair: CGPoint?
        /// Smart guides from the active tool's drag (document space).
        var snap: SnapFeedback?
        /// The hovered layer's bounds (document space): a shape layer, so it never repaints the overlay.
        var hoverBounds: CGRect?
    }

    var content = Content()

    /// Guide color and line style (Grid & Guides preferences); set by the container.
    var guideAppearance = GuideAppearance.default {
        didSet { if guideAppearance != oldValue, !content.guides.isEmpty || content.pendingGuide != nil { needsDisplay = true } }
    }

    /// Updates the marks on each call. Matching drawable content avoids a full overlay repaint unless forced.
    func setContent(_ c: Content, force: Bool = false) {
        let redraw = force || !c.drawsSame(as: content)
        let oldContent = content
        content = c
        setPointerMarks(brush: c.brush, shape: c.brushShape, crosshair: c.pointerCrosshair)
        updateItemMarks()
        hoverMark.show(c.hoverBounds, transform: c.transform)
        updateEdge(force: force)
        if selectionImage != nil { placeSelectionImage() }
        if redraw {
            needsDisplay = true
        } else if oldContent.transformLabel != c.transformLabel || oldContent.transform != c.transform {
            for state in [oldContent, c] {
                if let label = state.transformLabel {
                    let text = attributedLabel(label.text)
                    setNeedsDisplay(labelBox(text, at: label.anchor.applying(state.transform)).insetBy(dx: -1, dy: -1))
                }
            }
        }
    }

    /// Outlines a hovered layer's bounds (document space), or hides the outline. Moves a shape layer only.
    func setHoverBounds(_ rect: CGRect?) {
        content.hoverBounds = rect
        hoverMark.show(rect, transform: content.transform)
    }

    private(set) lazy var hoverMark = BoundsMark(in: layer, appearance: effectiveAppearance)

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        hoverMark.resolveColors(effectiveAppearance)
    }

    /// Document edge, so a white canvas reads against a light pasteboard. A shape layer: panning and
    /// zooming move it without repainting the full-window overlay.
    private lazy var edgeLayer: CAShapeLayer = {
        let l = CAShapeLayer()
        l.fillColor = nil
        l.lineWidth = 1
        l.actions = ["path": NSNull(), "strokeColor": NSNull(), "fillColor": NSNull()]
        l.zPosition = -1
        layer?.addSublayer(l)
        return l
    }()

    /// Fills the document's rectangle until the canvas presents its first frame (`EditorSession.openingFill`).
    var openingFill: CGColor? {
        didSet { edgeLayer.fillColor = openingFill }
    }

    /// A selection preview stretched over the document (`SelectionPreview.image`), or none. The layer moves with the
    /// view, and nothing is drawn again.
    var selectionImage: IOSurface? {
        didSet {
            guard selectionImage !== oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            selectionLayer.contents = selectionImage
            selectionLayer.isHidden = selectionImage == nil
            CATransaction.commit()
            if selectionImage != nil { placeSelectionImage() }
        }
    }

    private(set) lazy var selectionLayer: CALayer = {
        let l = CALayer()
        l.anchorPoint = .zero
        l.zPosition = -2
        l.minificationFilter = .trilinear
        layer?.addSublayer(l)
        return l
    }()

    private func placeSelectionImage() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionLayer.bounds = CGRect(origin: .zero, size: content.documentSize.cgSize)
        selectionLayer.setAffineTransform(content.transform)
        // One mask pixel for each document pixel stays crisp when zoomed in.
        selectionLayer.magnificationFilter = selectionImage?.width == content.documentSize.width ? .nearest : .linear
        CATransaction.commit()
    }

    private func updateEdge(force: Bool) {
        var t = content.transform
        let path = CGPath(rect: CGRect(origin: .zero, size: content.documentSize.cgSize), transform: &t)
        if force || edgeLayer.path != path { edgeLayer.path = path }
        if force || edgeLayer.strokeColor == nil {
            effectiveAppearance.performAsCurrentDrawingAppearance { edgeLayer.strokeColor = CanvasStyle.documentEdge.cgColor }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for m in [pointerMark] + itemMarks { m.setScale(scale) }
        hoverMark.setScale(scale)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true   // guides are drawn as long lines; keep them off the surrounding chrome
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        // The document edge, pointer marks and outline items are shape layers; nothing else, nothing to paint.
        guard content.hasDrawnContent || content.transformLabel != nil, let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.setLineCap(.butt)
        cg.setLineJoin(.miter)
        for g in content.guides { drawGuide(cg, g.orientation, g.position, alpha: 1) }
        if let (o, pos) = content.pendingGuide { drawGuide(cg, o, pos, alpha: 0.8) }
        drawArtboards(in: cg, dirty: dirtyRect)
        if !content.slices.isEmpty { drawSlices(content.slices, in: cg) }
        for (i, sampler) in content.samplers.enumerated() { drawSampler(sampler, number: i + 1, in: cg) }

        for item in content.items { draw(item, in: cg) }
        if let label = content.transformLabel { drawLabel(label.text, at: label.anchor.applying(content.transform), in: cg) }
        if let snap = content.snap { drawSmartGuides(snap, in: cg) }

        // The pointer's brush outline / crosshair live in `pointerMark` (a shape layer), not here.
    }

    // MARK: Marks (shape layers)

    /// The pointer's brush outline (or tiny-brush crosshair). Moves with the pointer without redrawing.
    private lazy var pointerMark = MarkLayer(in: layer)
    /// Tools' `.brushOutline` items (the Brush tool reports one at the pointer on every move). Drawn as
    /// shape layers so hovering doesn't repaint the full-window overlay.
    private var itemMarks: [MarkLayer] = []
    /// The brush outlines on screen around their own centers, the pointer's first (tests and diagnostics).
    var brushOutlinePaths: [CGPath] { ([pointerMark] + itemMarks).compactMap(\.path) }

    /// Shows the brush outline (view point, diameter) or a crosshair at the pointer, or hides both.
    func setPointerMarks(brush: (center: CGPoint, diameter: CGFloat)?, shape: BrushOutlineShape, crosshair: CGPoint?) {
        content.brush = brush
        content.brushShape = shape
        content.pointerCrosshair = crosshair
        if let b = brush { pointerMark.show(brushShape(b.diameter), at: b.center) }
        else if let c = crosshair { pointerMark.show(.crosshair, at: c) }
        else { pointerMark.hide() }
    }

    /// For a brush with a single footprint the only other item is an optional path prepended by
    /// the canvas. Keep it in place and change just the pressure-sensitive outline.
    func setBrushOutline(_ outline: OverlayItem) {
        if case .brushOutline? = content.items.last {
            content.items[content.items.count - 1] = outline
        } else {
            content.items.append(outline)
        }
        updateItemMarks()
    }

    /// Places tool outline items (document space) on mark layers.
    private func updateItemMarks() {
        var i = 0
        for item in content.items {
            guard case .brushOutline(let center, let diameter) = item else { continue }
            if i == itemMarks.count { itemMarks.append(MarkLayer(in: layer)) }
            let d = CGFloat(diameter * content.zoom)
            itemMarks[i].show(d < CanvasStyle.minBrushOutline ? .crosshair : brushShape(d),
                              at: center.applying(content.transform))
            i += 1
        }
        for m in itemMarks[i...] { m.hide() }
    }

    private func brushShape(_ diameter: CGFloat) -> MarkLayer.Shape {
        let t = content.transform, tip = content.brushShape
        let heightScale = hypot(t.c, t.d)
        let widthScale = hypot(t.a, t.b)
        guard heightScale > 0 else { return .circle(diameter) }
        if tip == .circle, abs(widthScale - heightScale) <= 1e-6 { return .circle(diameter) }
        let basis = CGAffineTransform(a: t.a / heightScale, b: t.b / heightScale,
                                      c: t.c / heightScale, d: t.d / heightScale, tx: 0, ty: 0)
        if tip.isSquare { return .square(diameter, basis) }
        return .ellipse(diameter, CGAffineTransform(scaleX: 1, y: tip.roundness)
            .concatenating(CGAffineTransform(rotationAngle: tip.angle * .pi / 180)).concatenating(basis))
    }

    // MARK: Pieces

    private func drawGuide(_ cg: CGContext, _ o: Guide.Orientation, _ pos: Double, alpha: CGFloat) {
        let t = content.transform
        let far = 1_000_000.0
        let (a, b): (CGPoint, CGPoint) = o == .horizontal
            ? (CGPoint(x: -far, y: pos), CGPoint(x: far, y: pos))
            : (CGPoint(x: pos, y: -far), CGPoint(x: pos, y: far))
        // Clipped to the view first: a dashed 2,000,000-pt line would cost a dash per few points.
        guard let (p, q) = Self.clip(a.applying(t), b.applying(t), to: bounds.insetBy(dx: -2, dy: -2)) else { return }
        cg.move(to: p); cg.addLine(to: q)
        cg.setStrokeColor(guideAppearance.color.cgColor(alpha: Double(alpha)))
        cg.setLineWidth(1)
        cg.setLineDash(phase: 0, lengths: guideAppearance.style.dashPattern)
        cg.strokePath()
        cg.setLineDash(phase: 0, lengths: [])
    }

    /// User slices: a blue outline on a faint halo and a number badge in the top-left corner. Later slices are
    /// drawn last, on top, as they stack.
    private func drawArtboards(in cg: CGContext, dirty: NSRect) {
        guard !content.artboards.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: Theme.NS.textLabel, .foregroundColor: Theme.NS.muted]
        cg.setStrokeColor(Theme.NS.lineStrong.cgColor)
        cg.setLineWidth(CanvasStyle.lineWidth)
        for board in content.artboards {
            let rect = board.rect.cgRect.applying(content.transform)
            let text = NSAttributedString(string: board.name, attributes: attributes)
            let size = text.size()
            let label = CGRect(x: rect.minX, y: rect.minY - size.height - Theme.space1,
                               width: size.width, height: size.height)
            if dirty.intersects(rect.insetBy(dx: -CanvasStyle.lineWidth, dy: -CanvasStyle.lineWidth)) {
                var transform = content.transform
                cg.addPath(CGPath(rect: board.rect.cgRect, transform: &transform))
                cg.strokePath()
            }
            if dirty.intersects(label) { text.draw(at: label.origin) }
        }
    }

    private func drawSlices(_ slices: [Slice], in cg: CGContext) {
        let t = content.transform
        let numbers = Slice.numbers(slices)
        cg.setLineDash(phase: 0, lengths: [])
        for slice in slices {
            let path = CGPath(rect: slice.rect.cgRect, transform: [t])
            guard path.boundingBox.intersects(bounds) else { continue }
            cg.addPath(path)
            cg.setLineWidth(CanvasStyle.haloWidth)
            cg.setStrokeColor(CanvasStyle.sliceHalo.cgColor)
            cg.strokePath()
            cg.addPath(path)
            cg.setLineWidth(CanvasStyle.lineWidth)
            cg.setStrokeColor(CanvasStyle.slice.cgColor)
            cg.strokePath()
            // The badge sits inside the slice's on-screen top-left corner.
            let r = slice.rect.cgRect
            let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                           CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map { $0.applying(t) }
            let corner = corners.min { ($0.y, $0.x) < ($1.y, $1.x) } ?? corners[0]
            let text = NSAttributedString(string: Slice.defaultName(numbers[slice.id] ?? 0),
                                          attributes: [.font: CanvasStyle.samplerFont, .foregroundColor: CanvasStyle.labelText])
            let size = text.size()
            let pad: CGFloat = 3
            let badge = CGRect(x: corner.x + 1, y: corner.y + 1, width: size.width + pad * 2, height: size.height + 1)
            cg.setFillColor(CanvasStyle.slice.cgColor)
            cg.fill(badge)
            NSGraphicsContext.saveGraphicsState()
            text.draw(at: CGPoint(x: badge.minX + pad, y: badge.minY + 0.5))
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// A Color Sampler: a ring with crosshair arms (light line in a dark halo) and its number beside it.
    private func drawSampler(_ sampler: ColorSampler, number: Int, in cg: CGContext) {
        let c = sampler.location.applying(content.transform)
        guard bounds.insetBy(dx: -40, dy: -40).contains(c) else { return }
        let r = CanvasStyle.samplerRadius, arm = CanvasStyle.samplerArm
        let p = CGMutablePath()
        p.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        p.move(to: CGPoint(x: c.x - arm, y: c.y)); p.addLine(to: CGPoint(x: c.x - 1.5, y: c.y))
        p.move(to: CGPoint(x: c.x + 1.5, y: c.y)); p.addLine(to: CGPoint(x: c.x + arm, y: c.y))
        p.move(to: CGPoint(x: c.x, y: c.y - arm)); p.addLine(to: CGPoint(x: c.x, y: c.y - 1.5))
        p.move(to: CGPoint(x: c.x, y: c.y + 1.5)); p.addLine(to: CGPoint(x: c.x, y: c.y + arm))
        stroke(p, .solid, in: cg)
        let text = NSAttributedString(string: "\(number)", attributes: [
            .font: CanvasStyle.samplerFont, .foregroundColor: CanvasStyle.labelText,
            .strokeColor: CanvasStyle.lineHalo, .strokeWidth: -3,
        ])
        NSGraphicsContext.saveGraphicsState()
        text.draw(at: CGPoint(x: c.x + r + 2, y: c.y + r - 1))
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The part of segment `a`–`b` inside `r` (Liang–Barsky), or nil when it misses.
    static func clip(_ a: CGPoint, _ b: CGPoint, to r: CGRect) -> (CGPoint, CGPoint)? {
        var t0: CGFloat = 0, t1: CGFloat = 1
        let dx = b.x - a.x, dy = b.y - a.y
        for (p, q) in [(-dx, a.x - r.minX), (dx, r.maxX - a.x), (-dy, a.y - r.minY), (dy, r.maxY - a.y)] {
            if p == 0 { if q < 0 { return nil }; continue }
            let u = q / p
            if p < 0 { if u > t1 { return nil }; t0 = max(t0, u) } else { if u < t0 { return nil }; t1 = min(t1, u) }
        }
        return (CGPoint(x: a.x + t0 * dx, y: a.y + t0 * dy), CGPoint(x: a.x + t1 * dx, y: a.y + t1 * dy))
    }

    private func draw(_ item: OverlayItem, in cg: CGContext) {
        let t = content.transform
        switch item {
        case .path(let path, let style):
            guard let p = path.copy(using: [t]) else { return }
            style == .shield ? fill(p, in: cg) : stroke(p, style, in: cg)
        case .pathGeometry(let path, let selected):
            drawPath(path, selected: selected, in: cg)
        case .pathPreview(let path):
            if let preview = path.copy(using: [t]) { stroke(preview, .accent, in: cg) }
        case .rect(let r, let style):
            let p = CGPath(rect: r, transform: [t])
            style == .shield ? fill(p, in: cg) : stroke(p, style, in: cg)
        case .handles(let points):
            let s = CanvasStyle.handleSize
            for pt in points {
                let v = pt.applying(t)
                let r = CGRect(x: (v.x - s / 2).rounded() + 0.5, y: (v.y - s / 2).rounded() + 0.5, width: s - 1, height: s - 1)
                cg.setFillColor(CanvasStyle.lineLight.cgColor)
                cg.fill(r)
                cg.setStrokeColor(CanvasStyle.dash.cgColor)
                cg.setLineWidth(1)
                cg.setLineDash(phase: 0, lengths: [])
                cg.stroke(r)
            }
        case .brushOutline:
            break   // shape layers (`itemMarks`)
        case .selectionStroke(let points, let diameter, let subtracting):
            guard let first = points.first else { return }
            cg.saveGState()
            defer { cg.restoreGState() }
            cg.clip(to: CGRect(origin: .zero, size: content.documentSize.cgSize).applying(t))
            cg.concatenate(t)
            let tint = CanvasStyle.selectionBrushTint(subtracting: subtracting).cgColor
            if points.count == 1 {
                cg.setFillColor(tint)
                cg.fillEllipse(in: CGRect(x: first.x - diameter / 2, y: first.y - diameter / 2,
                                         width: diameter, height: diameter))
            } else {
                cg.setStrokeColor(tint)
                cg.setLineWidth(diameter)
                cg.setLineCap(.round)
                cg.setLineJoin(.round)
                cg.setLineDash(phase: 0, lengths: [])
                cg.addLines(between: points)
                cg.strokePath()
            }
        case .label(let text, let at):
            drawLabel(text, at: at.applying(t), in: cg)
        case .line(let from, let to, let style):
            let a = from.applying(t), b = to.applying(t)
            let p = CGMutablePath()
            p.move(to: a); p.addLine(to: b)
            stroke(p, style, in: cg)
            for pt in [a, b] {
                let r = CanvasStyle.endDotRadius
                let dot = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
                cg.setFillColor(CanvasStyle.lineLight.cgColor)
                cg.fillEllipse(in: dot)
                cg.setStrokeColor(CanvasStyle.lineHalo.cgColor)
                cg.setLineWidth(1)
                cg.setLineDash(phase: 0, lengths: [])
                cg.strokeEllipse(in: dot)
            }
        case .crosshair(let p):
            drawCrosshair(p.applying(t), in: cg)
        }
    }

    private func drawPath(_ path: VectorPath, selected: Set<PathAnchorIndex>, in cg: CGContext) {
        let transform = content.transform
        if let outline = path.cgPath.copy(using: [transform]) { stroke(outline, .accent, in: cg) }

        for (s, subpath) in path.subpaths.enumerated() {
            for (a, anchor) in subpath.anchors.enumerated() {
                let point = anchor.point.applying(transform)
                let marked = selected.contains(PathAnchorIndex(subpath: s, anchor: a))
                if marked {
                    for handle in [anchor.inHandle, anchor.outHandle] where handle != anchor.point {
                        let end = handle.applying(transform)
                        let line = CGMutablePath()
                        line.move(to: point)
                        line.addLine(to: end)
                        stroke(line, .solid, in: cg)
                        let radius = CanvasStyle.endDotRadius
                        let dot = CGRect(x: end.x - radius, y: end.y - radius, width: radius * 2, height: radius * 2)
                        cg.setFillColor(CanvasStyle.lineLight.cgColor)
                        cg.fillEllipse(in: dot)
                        cg.setStrokeColor(CanvasStyle.lineHalo.cgColor)
                        cg.strokeEllipse(in: dot)
                    }
                }

                let size = CanvasStyle.handleSize
                let box = CGRect(x: (point.x - size / 2).rounded() + 0.5, y: (point.y - size / 2).rounded() + 0.5,
                                 width: size - 1, height: size - 1)
                cg.setLineDash(phase: 0, lengths: [])
                cg.setLineWidth(CanvasStyle.haloWidth)
                cg.setStrokeColor(CanvasStyle.lineHalo.cgColor)
                cg.stroke(box)
                cg.setLineWidth(CanvasStyle.lineWidth)
                cg.setStrokeColor(CanvasStyle.lineLight.cgColor)
                cg.stroke(box)
                if marked {
                    cg.setFillColor(CanvasStyle.accent.cgColor)
                    cg.fill(box.insetBy(dx: 0.5, dy: 0.5))
                }
            }
        }
    }

    private func stroke(_ path: CGPath, _ style: OverlayStyle, in cg: CGContext) {
        cg.setLineDash(phase: 0, lengths: [])
        cg.addPath(path)
        cg.setLineWidth(CanvasStyle.haloWidth)
        cg.setStrokeColor(style == .accent ? CanvasStyle.lineLight.withAlphaComponent(0.7).cgColor : CanvasStyle.lineHalo.cgColor)
        cg.strokePath()

        cg.addPath(path)
        cg.setLineWidth(CanvasStyle.lineWidth)
        switch style {
        case .accent: cg.setStrokeColor(CanvasStyle.accent.cgColor)
        default: cg.setStrokeColor(CanvasStyle.lineLight.cgColor)
        }
        cg.strokePath()

        if style == .dashed {
            cg.addPath(path)
            cg.setLineWidth(CanvasStyle.lineWidth)
            cg.setStrokeColor(CanvasStyle.dash.cgColor)
            cg.setLineDash(phase: 0, lengths: CanvasStyle.dashPattern)
            cg.strokePath()
            cg.setLineDash(phase: 0, lengths: [])
        }
    }

    private func fill(_ path: CGPath, in cg: CGContext) {
        cg.addPath(path)
        cg.setFillColor(CanvasStyle.shield.cgColor)
        cg.fillPath(using: .evenOdd)
    }

    private func drawCrosshair(_ c: CGPoint, in cg: CGContext) {
        let s = CanvasStyle.crosshairSize / 2
        let p = CGMutablePath()
        p.move(to: CGPoint(x: c.x - s, y: c.y)); p.addLine(to: CGPoint(x: c.x + s, y: c.y))
        p.move(to: CGPoint(x: c.x, y: c.y - s)); p.addLine(to: CGPoint(x: c.x, y: c.y + s))
        stroke(p, .solid, in: cg)
    }

    private func attributedLabel(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: CanvasStyle.labelFont, .foregroundColor: CanvasStyle.labelText])
    }

    private func labelBox(_ text: NSAttributedString, at point: CGPoint) -> CGRect {
        let size = text.size()
        let pad: CGFloat = 4
        var origin = CGPoint(x: point.x + 12, y: point.y + 12)
        // Keep the label inside the view.
        origin.x = min(origin.x, bounds.maxX - size.width - pad * 2 - 2)
        origin.y = min(origin.y, bounds.maxY - size.height - pad * 2 - 2)
        return CGRect(x: origin.x, y: origin.y, width: size.width + pad * 2, height: size.height + pad)
    }

    private func drawLabel(_ text: String, at p: CGPoint, in cg: CGContext) {
        let s = attributedLabel(text)
        let box = labelBox(s, at: p)
        let pad: CGFloat = 4
        cg.addPath(CGPath(roundedRect: box, cornerWidth: 4, cornerHeight: 4, transform: nil))
        cg.setFillColor(CanvasStyle.labelFill.cgColor)
        cg.fillPath()
        NSGraphicsContext.saveGraphicsState()
        s.draw(at: CGPoint(x: box.minX + pad, y: box.minY + pad / 2))
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: Smart guides

    /// Alignment lines and distance measurements: thin magenta lines on a faint dark halo, and the
    /// distance in a pill centered on its measurement.
    private func drawSmartGuides(_ snap: SnapFeedback, in cg: CGContext) {
        let t = content.transform
        let path = CGMutablePath()
        for line in snap.lines {
            path.move(to: pixelAligned(line.from.applying(t)))
            path.addLine(to: pixelAligned(line.to.applying(t)))
        }
        var labels: [(String, CGPoint)] = []
        for m in snap.measurements {
            let a = m.from.applying(t), b = m.to.applying(t)
            let d = CGPoint(x: b.x - a.x, y: b.y - a.y)
            let length = max(hypot(d.x, d.y), 0.001)
            guard length >= 2 else { continue }
            path.move(to: a); path.addLine(to: b)
            // End ticks across the measurement.
            let n = CGPoint(x: -d.y / length * CanvasStyle.measureTick, y: d.x / length * CanvasStyle.measureTick)
            for p in [a, b] {
                path.move(to: CGPoint(x: p.x - n.x, y: p.y - n.y)); path.addLine(to: CGPoint(x: p.x + n.x, y: p.y + n.y))
            }
            labels.append((m.label, CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)))
        }
        guard !path.isEmpty else { return }
        cg.setLineDash(phase: 0, lengths: [])
        cg.addPath(path)
        cg.setLineWidth(CanvasStyle.haloWidth)
        cg.setStrokeColor(CanvasStyle.smartGuideHalo.cgColor)
        cg.strokePath()
        cg.addPath(path)
        cg.setLineWidth(CanvasStyle.lineWidth)
        cg.setStrokeColor(CanvasStyle.smartGuide.cgColor)
        cg.strokePath()
        for (text, center) in labels { drawCenteredLabel(text, at: center, fill: CanvasStyle.smartGuideLabelFill, in: cg) }
    }

    /// Lines at half-point offsets so 1-pt strokes stay crisp.
    private func pixelAligned(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - 0.5).rounded() + 0.5, y: (p.y - 0.5).rounded() + 0.5)
    }

    private func drawCenteredLabel(_ text: String, at p: CGPoint, fill: NSColor, in cg: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [.font: CanvasStyle.labelFont, .foregroundColor: CanvasStyle.labelText]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        let pad: CGFloat = 4
        var box = CGRect(x: p.x - size.width / 2 - pad, y: p.y - size.height / 2 - pad / 2,
                         width: size.width + pad * 2, height: size.height + pad)
        box.origin.x = min(max(box.minX, bounds.minX + 2), bounds.maxX - box.width - 2)
        box.origin.y = min(max(box.minY, bounds.minY + 2), bounds.maxY - box.height - 2)
        cg.addPath(CGPath(roundedRect: box, cornerWidth: 4, cornerHeight: 4, transform: nil))
        cg.setFillColor(fill.cgColor)
        cg.fillPath()
        NSGraphicsContext.saveGraphicsState()
        s.draw(at: CGPoint(x: box.minX + pad, y: box.minY + pad / 2))
        NSGraphicsContext.restoreGraphicsState()
    }

    /// View-space bounds of a brush outline (diagnostics; the outline itself is a shape layer).
    static func dirtyRect(for brush: (center: CGPoint, diameter: CGFloat)?) -> CGRect? {
        guard let b = brush else { return nil }
        let r = max(b.diameter, CanvasStyle.crosshairSize) / 2 + CanvasStyle.haloWidth + 2
        return CGRect(x: b.center.x - r, y: b.center.y - r, width: r * 2, height: r * 2)
    }
}

extension CanvasOverlayView.Content {
    /// Something the overlay paints on the CPU (guides, tool items other than outlines, smart guides).
    var hasDrawnContent: Bool {
        !guides.isEmpty || pendingGuide != nil || snap != nil || !slices.isEmpty || !samplers.isEmpty || !artboards.isEmpty
            || items.contains { if case .brushOutline = $0 { false } else { true } }
    }

    /// Compares the overlay outside the separately invalidated transform label.
    func drawsSame(as other: Self) -> Bool {
        // Nothing painted either way (the common case while panning a document without guides).
        if !hasDrawnContent && !other.hasDrawnContent { return true }
        guard transform == other.transform, documentSize == other.documentSize, zoom == other.zoom,
              guides == other.guides, snap == other.snap, slices == other.slices, samplers == other.samplers, artboards == other.artboards,
              pendingGuide?.0 == other.pendingGuide?.0, pendingGuide?.1 == other.pendingGuide?.1,
              items.count == other.items.count else { return false }
        // `brush` and `pointerCrosshair` are shape layers, not drawn: they don't count.
        return zip(items, other.items).allSatisfy { a, b in
            // Outline items are shape layers, not drawn: only their kind has to match.
            if case .brushOutline = a, case .brushOutline = b { return true }
            return a.drawsSame(as: b)
        }
    }
}

extension OverlayItem {
    func drawsSame(as other: OverlayItem) -> Bool {
        switch (self, other) {
        case let (.path(a, s), .path(b, t)): s == t && a == b
        case let (.pathGeometry(a, s), .pathGeometry(b, t)): a == b && s == t
        case let (.pathPreview(a), .pathPreview(b)): a == b
        case let (.rect(a, s), .rect(b, t)): s == t && a == b
        case let (.handles(a), .handles(b)): a == b
        case let (.brushOutline(c, d), .brushOutline(e, f)): c == e && d == f
        case let (.selectionStroke(a, d, s), .selectionStroke(b, e, t)): a == b && d == e && s == t
        case let (.label(a, p), .label(b, q)): a == b && p == q
        case let (.line(a, b, s), .line(c, d, t)): a == c && b == d && s == t
        case let (.crosshair(a), .crosshair(b)): a == b
        default: false
        }
    }
}

/// A 1-pt white line inside a dark halo, as a pair of shape layers (circle or crosshair). Repositioning it
/// is a layer property change, not a redraw.
@MainActor
final class MarkLayer {
    enum Shape: Equatable { case circle(CGFloat), ellipse(CGFloat, CGAffineTransform), square(CGFloat, CGAffineTransform), crosshair }
    private let halo = CAShapeLayer(), line = CAShapeLayer()
    private var shape: Shape?
    /// Both layers share this rounded position. Nil while hidden.
    private var shownAt: CGPoint?

    init(in parent: CALayer?) {
        for l in [halo, line] {
            l.fillColor = nil
            l.actions = ["position": NSNull(), "path": NSNull(), "hidden": NSNull(), "bounds": NSNull()]
            l.isHidden = true
            l.zPosition = 10
            l.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            parent?.addSublayer(l)
        }
        halo.lineWidth = CanvasStyle.haloWidth
        halo.strokeColor = CanvasStyle.lineHalo.cgColor
        line.lineWidth = CanvasStyle.lineWidth
        line.strokeColor = CanvasStyle.lineLight.cgColor
    }

    func setScale(_ s: CGFloat) { halo.contentsScale = s; line.contentsScale = s }

    var path: CGPath? { line.isHidden ? nil : line.path }

    func show(_ s: Shape, at center: CGPoint) {
        // Whole points keep the 1-pt line crisp. Repeated samples need no Core Animation reads or writes.
        let p = CGPoint(x: center.x.rounded(), y: center.y.rounded())
        guard s != shape || p != shownAt else { return }
        if s != shape {
            shape = s
            let path: CGPath
            switch s {
            case .crosshair:
                let r = CanvasStyle.crosshairSize / 2
                let p = CGMutablePath()
                p.move(to: CGPoint(x: -r, y: 0)); p.addLine(to: CGPoint(x: r, y: 0))
                p.move(to: CGPoint(x: 0, y: -r)); p.addLine(to: CGPoint(x: 0, y: r))
                path = p
            case .circle(let d):
                path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: nil)
            case .ellipse(let d, var basis):
                path = CGPath(ellipseIn: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: &basis)
            case .square(let d, var basis):
                path = CGPath(rect: CGRect(x: -d / 2, y: -d / 2, width: d, height: d), transform: &basis)
            }
            halo.path = path; line.path = path
        }
        if shownAt != p { halo.position = p; line.position = p }
        if shownAt == nil { halo.isHidden = false; line.isHidden = false }
        shownAt = p
    }

    func hide() {
        guard shownAt != nil else { return }
        shownAt = nil
        halo.isHidden = true; line.isHidden = true
    }
}

/// A layer's bounds outline: a 1-pt accent line in a light halo, the overlay's accent style, as a pair of shape
/// layers. Axis-aligned edges sit on half points so the line stays crisp at any zoom; rotated edges are
/// antialiased like every other overlay line. Showing the same rectangle under the same transform does nothing.
@MainActor
final class BoundsMark {
    private let halo = CAShapeLayer(), line = CAShapeLayer()
    private var shown: (rect: CGRect, transform: CGAffineTransform)?

    init(in parent: CALayer?, appearance: NSAppearance) {
        for l in [halo, line] {
            l.fillColor = nil
            l.actions = ["path": NSNull(), "hidden": NSNull(), "strokeColor": NSNull()]
            l.isHidden = true
            l.zPosition = 5
            l.lineJoin = .miter
            l.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            parent?.addSublayer(l)
        }
        halo.lineWidth = CanvasStyle.haloWidth
        line.lineWidth = CanvasStyle.lineWidth
        resolveColors(appearance)
    }

    /// Whether the outline is on screen (tests and diagnostics).
    var isVisible: Bool { !line.isHidden }
    /// The outline's view-space path (tests and diagnostics).
    var path: CGPath? { line.isHidden ? nil : line.path }

    func setScale(_ s: CGFloat) { halo.contentsScale = s; line.contentsScale = s }

    func resolveColors(_ appearance: NSAppearance) {
        appearance.performAsCurrentDrawingAppearance {
            halo.strokeColor = CanvasStyle.lineLight.withAlphaComponent(0.7).cgColor
            line.strokeColor = Theme.NS.accent.cgColor
        }
    }

    func show(_ rect: CGRect?, transform t: CGAffineTransform) {
        guard let rect, !rect.isEmpty else {
            shown = nil
            if !line.isHidden { halo.isHidden = true; line.isHidden = true }
            return
        }
        if let shown, shown.rect == rect, shown.transform == t, !line.isHidden { return }
        shown = (rect, t)
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)].map { $0.applying(t) }
        let axisAligned = abs(t.b) < 1e-9 && abs(t.c) < 1e-9 || abs(t.a) < 1e-9 && abs(t.d) < 1e-9
        let p = CGMutablePath()
        p.addLines(between: axisAligned ? corners.map(Self.halfPoint) : corners)
        p.closeSubpath()
        halo.path = p; line.path = p
        if line.isHidden { halo.isHidden = false; line.isHidden = false }
    }

    private static func halfPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - 0.5).rounded() + 0.5, y: (p.y - 0.5).rounded() + 0.5)
    }
}
