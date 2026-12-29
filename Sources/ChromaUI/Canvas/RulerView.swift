// Rulers along the canvas's top and left edges, in the app's ruler unit (px, in, cm, mm, pt, pc, %). Dragging
// out of a ruler creates a guide (the container routes the drag to the canvas).
//
// Performance: the ruler redraws its ticks only when its own document range changes (a vertical pan
// doesn't touch the horizontal ruler), labels draw from cached CTLines, and the pointer marker is a
// separate layer that moves without redrawing anything.
import AppKit
import ChromaCore
import CoreText

final class RulerView: NSView {
    enum Axis { case horizontal, vertical }
    let axis: Axis
    /// Document → canvas-view transform and the canvas view's size (the ruler sits outside the canvas).
    var viewport = Viewport() { didSet { if viewport != oldValue { rangeMayHaveChanged() } } }
    var canvasSize: CGSize = .zero { didSet { if canvasSize != oldValue { rangeMayHaveChanged() } } }
    /// Pointer position along the ruler, in canvas view points.
    var pointer: CGFloat? { didSet { if pointer != oldValue { movePointerMarker() } } }
    /// Unit, document resolution (ppi) and the percent reference (the document's width or height, in pixels).
    var units = Units() { didSet { if units != oldValue { rangeMayHaveChanged() } } }

    struct Units: Equatable {
        var unit: LengthUnit = .pixels
        var resolution: Double = 72
        var reference: Double = 1
    }

    /// What the ticks depend on; redraw only when it changes.
    private struct Scale: Equatable { var a: Double; var b: Double; var length: CGFloat; var thick: CGFloat; var rotation: Double; var units: Units }
    private var drawnScale: Scale?
    private let marker = CALayer()
    /// Label lines by text (labels repeat as the view pans).
    private var labelCache: [String: CTLine] = [:]

    var onDragBegan: ((NSEvent) -> Void)?
    var onDragMoved: ((NSEvent) -> Void)?
    var onDragEnded: ((NSEvent) -> Void)?

    init(axis: Axis) {
        self.axis = axis
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.ruler)
        setAccessibilityLabel(axis == .horizontal ? "Horizontal ruler" : "Vertical ruler")
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        marker.isHidden = true
        marker.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull()]
        marker.zPosition = 1
        layer?.addSublayer(marker)
        updateMarkerColor()
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMarkerColor()
        labelCache.removeAll()
        drawnScale = nil
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        if marker.superlayer == nil { layer?.addSublayer(marker) }
        rangeMayHaveChanged()
        movePointerMarker()
    }

    private var currentScale: Scale {
        let length = axis == .horizontal ? bounds.width : bounds.height
        let thick = axis == .horizontal ? bounds.height : bounds.width
        return Scale(a: docCoordinate(0), b: docCoordinate(length), length: length, thick: thick, rotation: viewport.rotation, units: units)
    }

    private func rangeMayHaveChanged() {
        if currentScale != drawnScale { needsDisplay = true }
    }

    private func updateMarkerColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance { marker.backgroundColor = CanvasStyle.rulerPointer.cgColor }
    }

    private func movePointerMarker() {
        guard let p = pointer else { marker.isHidden = true; return }
        let x = p.rounded()
        marker.frame = axis == .horizontal ? CGRect(x: x, y: 0, width: 1, height: bounds.height)
                                           : CGRect(x: 0, y: x, width: bounds.width, height: 1)
        marker.isHidden = false
    }

    private func label(_ text: String) -> CTLine {
        if let l = labelCache[text] { return l }
        if labelCache.count > 512 { labelCache.removeAll() }
        let attrs: [NSAttributedString.Key: Any] = [.font: CanvasStyle.rulerFont, .foregroundColor: CanvasStyle.rulerTick]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        labelCache[text] = line
        return line
    }

    override var isFlipped: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: axis == .horizontal ? .resizeUpDown : .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) { onDragBegan?(event) }
    override func mouseDragged(with event: NSEvent) { onDragMoved?(event) }
    override func mouseUp(with event: NSEvent) { onDragEnded?(event) }

    /// Document coordinate under a canvas-view position along this ruler.
    private func docCoordinate(_ v: CGFloat) -> Double {
        let p = axis == .horizontal ? CGPoint(x: v, y: canvasSize.height / 2) : CGPoint(x: canvasSize.width / 2, y: v)
        let d = viewport.viewToDocument(p, viewSize: canvasSize)
        return axis == .horizontal ? d.x : d.y
    }
    private func viewCoordinate(_ doc: Double) -> CGFloat {
        let p = axis == .horizontal ? CGPoint(x: doc, y: viewport.center.y) : CGPoint(x: viewport.center.x, y: doc)
        let v = viewport.documentToView(p, viewSize: canvasSize)
        return axis == .horizontal ? v.x : v.y
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        drawnScale = currentScale
        cg.setFillColor(CanvasStyle.rulerBackground.cgColor)
        cg.fill(bounds)

        let length = axis == .horizontal ? bounds.width : bounds.height
        let thick = axis == .horizontal ? bounds.height : bounds.width
        let a = docCoordinate(0), b = docCoordinate(length)
        let lo = min(a, b), hi = max(a, b)
        let pointsPerPixel = Double(length) / max(hi - lo, 1e-6)

        // Label spacing: the smallest "nice" step in the ruler's unit that leaves 50 pt between labels.
        let (_, marks) = RulerScale.ticks(from: lo, to: hi, pointsPerPixel: pointsPerPixel, unit: units.unit,
                                          resolution: units.resolution, reference: units.reference)

        cg.setStrokeColor(CanvasStyle.rulerTick.cgColor)
        cg.setLineWidth(1)
        // Labels: CTLine draws in a y-up text space; the view is flipped.
        let ascent = CanvasStyle.rulerFont.ascender
        var labels: [(CTLine, CGFloat)] = []

        let ticks = CGMutablePath()
        for m in marks {
            let pos = viewCoordinate(m.position).rounded() + 0.5
            let tick = m.isMajor ? thick : thick * 0.3
            if axis == .horizontal {
                ticks.move(to: CGPoint(x: pos, y: thick)); ticks.addLine(to: CGPoint(x: pos, y: thick - tick))
            } else {
                ticks.move(to: CGPoint(x: thick, y: pos)); ticks.addLine(to: CGPoint(x: thick - tick, y: pos))
            }
            if let text = m.label { labels.append((label(text), pos)) }
        }
        cg.addPath(ticks)
        cg.strokePath()

        for (line, pos) in labels {
            cg.saveGState()
            if axis == .horizontal {
                cg.translateBy(x: pos + 2, y: 1 + ascent)
            } else {
                // Rotated a quarter turn clockwise, reading top to bottom along the ruler.
                cg.translateBy(x: 1, y: pos + 2)
                cg.rotate(by: .pi / 2)
                cg.translateBy(x: 0, y: -1)
            }
            cg.scaleBy(x: 1, y: -1)
            cg.textPosition = .zero
            CTLineDraw(line, cg)
            cg.restoreGState()
        }

        cg.setStrokeColor(CanvasStyle.rulerEdge.cgColor)
        if axis == .horizontal { cg.move(to: CGPoint(x: 0, y: thick - 0.5)); cg.addLine(to: CGPoint(x: bounds.width, y: thick - 0.5)) }
        else { cg.move(to: CGPoint(x: thick - 0.5, y: 0)); cg.addLine(to: CGPoint(x: thick - 0.5, y: bounds.height)) }
        cg.strokePath()
    }
}
