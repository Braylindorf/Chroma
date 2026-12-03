// The picture in Select and Mask: zoom, pan and the Refine Edge brush. Pictures, strokes and the brush outline are Core
// Animation layers in document coordinates, so moving, zooming and painting change layers and redraw nothing.
import AppKit
import ChromaCore
import ChromaTools
import SwiftUI

/// A finished picture on the canvas.
struct SelectAndMaskShown {
    let image: CGImage
    /// Where it belongs in the document.
    let area: CGRect
    /// The brush strokes it includes.
    let strokesRevision: Int
}

struct SelectAndMaskCanvasView: NSViewRepresentable {
    let model: SelectAndMaskPreviewModel
    let documentSize: IntSize
    var overview: SelectAndMaskShown?
    var detail: SelectAndMaskShown?
    var label: String
    /// Why the brush can't paint.
    var brushReason: String?

    func makeNSView(context: Context) -> SelectAndMaskCanvas { SelectAndMaskCanvas(model: model) }

    func updateNSView(_ canvas: SelectAndMaskCanvas, context: Context) {
        canvas.isEnabled = context.environment.isEnabled
        canvas.brushReason = brushReason
        canvas.documentSize = documentSize
        canvas.show(overview: overview, detail: detail)
        canvas.diameterChanged(model.diameter)
        canvas.setAccessibilityLabel(label)
        canvas.setAccessibilityHelp(brushReason ?? "Drag to widen the detection band. Hold Option to erase, Space to pan.")
        let count = model.strokes.count
        canvas.setAccessibilityValue(count == 0 ? "No brush strokes" : count == 1 ? "1 brush stroke" : "\(count) brush strokes")
    }
}

final class SelectAndMaskCanvas: NSView {
    private let model: SelectAndMaskPreviewModel

    var documentSize = IntSize.zero { didSet { if documentSize != oldValue { fit() } } }
    var isEnabled = true { didSet { if !isEnabled { cancelStroke(); spaceHeld = false; panAnchor = nil }; updatePointer() } }
    var brushReason: String? { didSet { if brushReason != nil { cancelStroke() }; updatePointer() } }

    private var viewport = Viewport()
    private var isFitted = true
    private var pointer: CGPoint?
    private var spaceHeld = false
    private var panAnchor: CGPoint?
    private var keyMonitor: Any?
    private lazy var keyFocus = CanvasKeyFocus(canvas: self) { [weak self] in self }
    private var settle: Task<Void, Never>?

    /// Holds everything that belongs to the document, in its pixels.
    private let content = CALayer()
    private let overviewLayer = CALayer()
    private let detailLayer = CALayer()
    /// Strokes the pictures don't show yet, flattened before they are made translucent.
    private let addedTint = CALayer()
    private let erasedTint = CALayer()
    private lazy var mark = MarkLayer(in: layer)

    /// The stroke being painted. Its layers hold a bounded number of points each, so a long stroke costs no more per
    /// event than a short one.
    private struct Painting {
        let diameter: Double
        let erases: Bool
        var points: [CGPoint]
        var tint: CALayer
        var segment: CAShapeLayer
        var segmentPoints: Int
    }
    private var painting: Painting?
    private var tints: [(revision: Int, layer: CALayer)] = []
    private static let segmentLimit = 48

    init(model: SelectAndMaskPreviewModel) {
        self.model = model
        super.init(frame: .zero)
        model.canvas = self
        wantsLayer = true
        clipsToBounds = true
        content.anchorPoint = .zero
        content.masksToBounds = true
        overviewLayer.anchorPoint = .zero
        detailLayer.anchorPoint = .zero
        // Detail is read at the size it is shown, so enlarging it means looking at single document pixels.
        detailLayer.magnificationFilter = .nearest
        for tint in [addedTint, erasedTint] { tint.anchorPoint = .zero }
        for sublayer in [overviewLayer, detailLayer, addedTint, erasedTint] { content.addSublayer(sublayer) }
        layer?.addSublayer(content)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        resolveColors()
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: Pictures

    func show(overview: SelectAndMaskShown?, detail: SelectAndMaskShown?) {
        withoutAnimation {
            for (layer, picture) in [(overviewLayer, overview), (detailLayer, detail)] {
                layer.isHidden = picture == nil
                layer.contents = picture?.image
                if let picture {
                    layer.bounds = CGRect(origin: .zero, size: picture.area.size)
                    layer.position = picture.area.origin
                }
            }
            if let overview { overviewLayer.magnificationFilter = overview.image.width < documentSize.width ? .linear : .nearest }
            let shown = (detail ?? overview)?.strokesRevision ?? -1
            tints.removeAll { tint in
                let isDone = tint.revision <= max(shown, model.strokesResetRevision)
                if isDone { tint.layer.removeFromSuperlayer() }
                return isDone
            }
        }
    }

    private func withoutAnimation(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        resolveColors()
    }

    private func resolveColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            withoutAnimation {
                layer?.backgroundColor = Theme.NS.stage.cgColor
                detailLayer.backgroundColor = Theme.NS.stage.cgColor
                for tint in [addedTint, erasedTint] {
                    tint.opacity = Float(CanvasStyle.selectionBrushTint(subtracting: tint === erasedTint).alphaComponent)
                }
            }
        }
    }

    // MARK: Zoom and pan

    private var backing: Double { Double(window?.backingScaleFactor ?? 2) }
    private var fitted: Viewport { Viewport.fit(documentSize, in: bounds.size, padding: 0, allowUpscale: true) }

    private func fit() {
        isFitted = true
        viewportChanged()
    }

    /// `scale` is in display pixels per document pixel.
    func setZoom(_ scale: Double, anchor: CGPoint? = nil) {
        var next = viewport
        next.zoom(to: scale / backing, anchor: anchor ?? CGPoint(x: bounds.midX, y: bounds.midY), viewSize: bounds.size)
        apply(next)
    }

    func stepZoom(up: Bool) { setZoom(viewport.nextZoomStep(up: up, backingScale: backing) * backing) }

    private func apply(_ next: Viewport) {
        guard painting == nil else { return }
        isFitted = next.zoom <= fitted.zoom
        viewport = next
        viewportChanged()
    }

    private func viewportChanged() {
        guard !documentSize.isEmpty, !bounds.isEmpty else { return }
        let fitted = fitted
        if isFitted { viewport = fitted }
        // The picture fills the view where it can, and is centered where it can't.
        func center(_ value: CGFloat, length: Int, view: CGFloat) -> CGFloat {
            let half = view / 2 / viewport.zoom
            return half * 2 >= CGFloat(length) ? CGFloat(length) / 2 : clamp(value, half, CGFloat(length) - half)
        }
        viewport.center = CGPoint(x: center(viewport.center.x, length: documentSize.width, view: bounds.width),
                                  y: center(viewport.center.y, length: documentSize.height, view: bounds.height))
        withoutAnimation {
            content.bounds = CGRect(origin: .zero, size: documentSize.cgSize)
            content.setAffineTransform(viewport.transform(viewSize: bounds.size))
        }
        // A zoom can come from inside a SwiftUI update; what it shows follows the update.
        if model.zoom != viewport.zoom * backing || model.fitZoom != fitted.zoom * backing {
            let zoom = viewport.zoom * backing, fit = fitted.zoom * backing
            Task { model.zoom = zoom; model.fitZoom = fit }
        }
        updatePointer()
        requestDetail()
    }

    private func requestDetail() {
        let visible = bounds.applying(viewport.transform(viewSize: bounds.size).inverted())
            .intersection(CGRect(origin: .zero, size: documentSize.cgSize))
        guard !visible.isEmpty else { return }
        let next = SelectAndMaskDetailRequest(visible: visible, scale: viewport.zoom * backing, document: documentSize)
        settle?.cancel()
        if let current = model.detailRequest, current.factor == next.factor, current.documentRect.contains(visible) { return }
        settle = Task {
            if model.detailRequest != nil { try? await Task.sleep(for: .milliseconds(120)) }
            if !Task.isCancelled { model.detailRequest = next }
        }
    }

    override func layout() {
        super.layout()
        viewportChanged()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        mark.setScale(CGFloat(backing))
        viewportChanged()
    }

    override func magnify(with event: NSEvent) {
        var next = viewport
        next.zoom(to: next.zoom * (1 + event.magnification), anchor: convert(event.locationInWindow, from: nil), viewSize: bounds.size)
        apply(next)
    }

    override func smartMagnify(with event: NSEvent) {
        guard painting == nil else { return }
        if isFitted { setZoom(max(1, viewport.zoom * backing * 2), anchor: convert(event.locationInWindow, from: nil)) } else { fit() }
    }

    override func scrollWheel(with event: NSEvent) {
        let precise = event.hasPreciseScrollingDeltas
        var next = viewport
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
            next.zoom(to: next.zoom * pow(1.01, Double(event.scrollingDeltaY) * (precise ? 1 : 8)),
                      anchor: convert(event.locationInWindow, from: nil), viewSize: bounds.size)
        } else {
            let k: CGFloat = precise ? 1 : 10
            next.pan(by: CGPoint(x: event.scrollingDeltaX * k, y: event.scrollingDeltaY * k))
        }
        apply(next)
    }

    // MARK: Painting

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        pointer = p
        if spaceHeld {
            panAnchor = p
        } else if brushReason == nil, !documentSize.isEmpty {
            beginStroke(at: viewport.viewToDocument(p, viewSize: bounds.size), erases: event.modifierFlags.contains(.option))
        }
        updatePointer()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        pointer = p
        if let anchor = panAnchor {
            var next = viewport
            next.pan(by: CGPoint(x: p.x - anchor.x, y: p.y - anchor.y))
            panAnchor = p
            apply(next)
        } else {
            extendStroke(to: viewport.viewToDocument(p, viewSize: bounds.size))
            updatePointer()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        panAnchor = nil
        if painting != nil {
            extendStroke(to: viewport.viewToDocument(p, viewSize: bounds.size), isLast: true)
            finishStroke()
        }
        pointer = bounds.contains(p) ? p : nil
        updatePointer()
    }

    private func beginStroke(at p: CGPoint, erases: Bool) {
        let tint = CALayer()
        tint.anchorPoint = .zero
        (erases ? erasedTint : addedTint).addSublayer(tint)
        painting = Painting(diameter: model.diameter, erases: erases, points: [p], tint: tint,
                            segment: addSegment(to: tint, from: p, diameter: model.diameter, erases: erases), segmentPoints: 1)
    }

    private func addSegment(to tint: CALayer, from p: CGPoint, diameter: Double, erases: Bool) -> CAShapeLayer {
        let segment = CAShapeLayer()
        segment.anchorPoint = .zero
        segment.fillColor = nil
        segment.lineWidth = diameter
        segment.lineCap = .round
        segment.lineJoin = .round
        effectiveAppearance.performAsCurrentDrawingAppearance {
            segment.strokeColor = (erases ? Theme.NS.danger : Theme.NS.accent).cgColor
        }
        let path = CGMutablePath()
        path.move(to: p)
        // A round cap needs some length to show.
        path.addLine(to: CGPoint(x: p.x + 0.01, y: p.y))
        withoutAnimation {
            segment.path = path
            tint.addSublayer(segment)
        }
        return segment
    }

    private func extendStroke(to p: CGPoint, isLast: Bool = false) {
        guard var stroke = painting, let last = stroke.points.last else { return }
        // Points closer than this can't be told apart at the brush's size.
        let distance = last.distance(to: p)
        guard distance >= (isLast ? 0.01 : max(0.5, stroke.diameter / 20)) else { return }
        painting = nil
        if stroke.segmentPoints >= Self.segmentLimit {
            stroke.segment = addSegment(to: stroke.tint, from: last, diameter: stroke.diameter, erases: stroke.erases)
            stroke.segmentPoints = 1
        }
        if let path = stroke.segment.path?.mutableCopy() {
            path.addLine(to: p)
            withoutAnimation { stroke.segment.path = path }
        }
        stroke.points.append(p)
        stroke.segmentPoints += 1
        painting = stroke
    }

    private func finishStroke() {
        guard let stroke = painting else { return }
        painting = nil
        model.add(SelectionEdgeStroke(points: stroke.points, diameter: stroke.diameter, erases: stroke.erases))
        tints.append((model.strokesRevision, stroke.tint))
    }

    private func cancelStroke() {
        painting?.tint.removeFromSuperlayer()
        painting = nil
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        pointer = bounds.contains(p) ? p : nil
        updatePointer()
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        guard painting == nil, panAnchor == nil else { return }
        pointer = nil
        mark.hide()
        NSCursor.arrow.set()
    }
    override func cursorUpdate(with event: NSEvent) { updatePointer() }

    func diameterChanged(_ diameter: Double) { updatePointer() }

    /// The brush outline follows the pointer in place of the system cursor.
    private func updatePointer() {
        guard let pointer else { mark.hide(); return }
        let paints = isEnabled && brushReason == nil && !spaceHeld
        let width = CGFloat((painting?.diameter ?? model.diameter) * viewport.zoom)
        if paints, width >= CanvasStyle.minBrushOutline { mark.show(.circle(width), at: pointer) } else { mark.hide() }
        let cursor: NSCursor = if isEnabled, spaceHeld { panAnchor == nil ? .openHand : .closedHand }
            else if paints { width >= CanvasStyle.minBrushOutline ? CanvasCursors.blank : .crosshair } else { .arrow }
        if NSCursor.current !== cursor { cursor.set() }
    }

    // MARK: Keys

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard let window else { keyFocus.detach(); settle?.cancel(); return }
        keyFocus.attach(to: window)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return handleKey(event) ? nil : event
        }
    }

    override func keyDown(with event: NSEvent) { if !handleKey(event) { super.keyDown(with: event) } }
    override func keyUp(with event: NSEvent) { if !handleKey(event) { super.keyUp(with: event) } }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { handleKey(event) || super.performKeyEquivalent(with: event) }

    /// The brush and view keys work wherever the focus is, except in text: a number field keeps its typing and its Undo.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard isEnabled, let window, !TextResponder.isText(window.firstResponder) else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.type == .keyDown, painting != nil {
            // The stroke ends with the mouse. Escape drops it.
            if event.keyCode == KeyCode.escape { cancelStroke(); updatePointer() }
            return true
        }
        if event.keyCode == KeyCode.space, flags.isEmpty || event.type == .keyUp {
            guard spaceHeld || window.firstResponder === self || pointer != nil else { return false }
            spaceHeld = event.type == .keyDown
            if !spaceHeld { panAnchor = nil }
            updatePointer()
            return true
        }
        guard event.type == .keyDown else { return false }
        if flags.isEmpty, event.keyCode == KeyCode.leftBracket || event.keyCode == KeyCode.rightBracket {
            model.stepDiameter(up: event.keyCode == KeyCode.rightBracket)
            return true
        }
        guard flags.contains(.command), flags.isDisjoint(with: [.option, .control]),
              let key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        switch (key, flags.contains(.shift)) {
        case ("z", false): model.undo()
        case ("z", true): model.redo()
        case ("=", _), ("+", _): stepZoom(up: true)
        case ("-", false): stepZoom(up: false)
        case ("0", false): fit()
        case ("1", false): setZoom(1)
        default: return false
        }
        return true
    }
}
