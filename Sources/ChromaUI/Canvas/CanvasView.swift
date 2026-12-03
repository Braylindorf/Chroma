// SwiftUI wrapper for the canvas plus its rulers. The container lays out the optional rulers around the Metal
// canvas, turns ruler drags into guides, and keeps the grid layer, ruler units and guide style in step with the
// view (`syncRulers` runs on every viewport change; the rest follows Observation, never SwiftUI).
import AppKit
import ChromaCore
import SwiftUI

public struct CanvasView: NSViewRepresentable {
    let session: EditorSession
    public init(session: EditorSession) { self.session = session }

    public func makeNSView(context: Context) -> CanvasContainerView { CanvasContainerView(session: session) }

    public func updateNSView(_ v: CanvasContainerView, context: Context) {
        v.setRulersVisible(session.showRulers)
    }
}

public final class CanvasContainerView: NSView {
    let session: EditorSession
    let canvas: CanvasNSView
    private let topRuler = RulerView(axis: .horizontal)
    private let leftRuler = RulerView(axis: .vertical)
    private let corner = NSView()
    /// View ▸ Grid, under the tool overlay.
    let grid = GridOverlayView(frame: .zero)
    private var rulersVisible = false
    /// A guide being dragged out of a ruler (orientation, document position).
    private(set) var pendingGuide: (Guide.Orientation, Double)?
    private var guideDragSnapper = GuideDragSnapper()

    override public var isFlipped: Bool { true }

    init(session: EditorSession) {
        self.session = session
        canvas = CanvasNSView(session: session)
        super.init(frame: .zero)
        clipsToBounds = true
        canvas.container = self
        addSubview(canvas)
        for r in [topRuler, leftRuler] {
            r.isHidden = true
            addSubview(r)
            r.onDragBegan = { [weak self, weak r] e in if let r { self?.guideDrag(r, e, phase: 0) } }
            r.onDragMoved = { [weak self, weak r] e in if let r { self?.guideDrag(r, e, phase: 1) } }
            r.onDragEnded = { [weak self, weak r] e in if let r { self?.guideDrag(r, e, phase: 2) } }
        }
        corner.wantsLayer = true
        corner.isHidden = true
        addSubview(corner)
        grid.frame = canvas.bounds
        grid.autoresizingMask = [.width, .height]
        canvas.addSubview(grid, positioned: .below, relativeTo: canvas.overlay)
        setRulersVisible(session.showRulers)
        observe { [weak self] in
            guard let self else { return }
            _ = self.session.gridVisible
            _ = self.session.structureRevision
            let p = self.session.canvasPreferences
            _ = (p.grid, p.guides, p.rulerUnit)
        } changed: { [weak self] in self?.viewPreferencesChanged() }
        syncGuideAppearance()
    }

    /// Re-runs `changed` whenever something read in `read` changes (Observation, no SwiftUI).
    private func observe(_ read: @escaping @MainActor () -> Void, changed: @escaping @MainActor () -> Void) {
        withObservationTracking { read() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                changed()
                observe(read, changed: changed)
            }
        }
    }

    private func viewPreferencesChanged() {
        syncGuideAppearance()
        syncRulers()
    }

    private func syncGuideAppearance() {
        canvas.overlay.guideAppearance = session.canvasPreferences.guides
    }
    required init?(coder: NSCoder) { nil }

    func setRulersVisible(_ visible: Bool) {
        guard visible != rulersVisible else { return }
        rulersVisible = visible
        topRuler.isHidden = !visible
        leftRuler.isHidden = !visible
        corner.isHidden = !visible
        needsLayout = true
    }

    override public func layout() {
        super.layout()
        let t = rulersVisible ? CanvasStyle.rulerThickness : 0
        canvas.frame = NSRect(x: t, y: t, width: max(bounds.width - t, 1), height: max(bounds.height - t, 1))
        topRuler.frame = NSRect(x: t, y: 0, width: canvas.frame.width, height: t)
        leftRuler.frame = NSRect(x: 0, y: t, width: t, height: canvas.frame.height)
        corner.frame = NSRect(x: 0, y: 0, width: t, height: t)
        corner.layer?.backgroundColor = CanvasStyle.rulerBackground.cgColor
        syncRulers()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            corner.layer?.backgroundColor = CanvasStyle.rulerBackground.cgColor
        }
        topRuler.needsDisplay = true
        leftRuler.needsDisplay = true
    }

    /// Called by the canvas on every viewport change and layout: rulers and the grid follow the view.
    func syncRulers() {
        syncGrid()
        guard rulersVisible else { return }
        let size = session.document.size
        let unit = session.canvasPreferences.rulerUnit, resolution = session.document.resolution
        topRuler.units = .init(unit: unit, resolution: resolution, reference: Double(size.width))
        leftRuler.units = .init(unit: unit, resolution: resolution, reference: Double(size.height))
        for r in [topRuler, leftRuler] {
            r.canvasSize = canvas.bounds.size
            r.viewport = session.viewport
        }
    }

    private func syncGrid() {
        guard session.gridVisible, canvas.bounds.width > 1 else { grid.update(nil); return }
        let v = session.viewport, size = canvas.bounds.size
        grid.update(.init(transform: v.transform(viewSize: size), documentSize: session.document.size, viewSize: size,
                          zoom: v.zoom, pixelAspect: v.pixelAspect, resolution: session.document.resolution, settings: session.canvasPreferences.grid))
    }

    func updateRulerPointer(_ p: CGPoint?) {
        guard rulersVisible else { return }
        topRuler.pointer = p?.x
        leftRuler.pointer = p?.y
    }

    /// phase 0 = began, 1 = moved, 2 = ended.
    private func guideDrag(_ ruler: RulerView, _ e: NSEvent, phase: Int) {
        if phase == 0 { guideDragSnapper = GuideDragSnapper() }
        defer { if phase == 2 { guideDragSnapper = GuideDragSnapper() } }
        if let reason = session.newGuideUnavailableReason {
            if phase == 0 { session.showMessage(reason) }
            if pendingGuide != nil {
                pendingGuide = nil
                canvas.refreshOverlay()
            }
            return
        }
        let orientation: Guide.Orientation = ruler.axis == .horizontal ? .horizontal : .vertical
        let p = canvas.convert(e.locationInWindow, from: nil)
        let d = session.viewport.viewToDocument(p, viewSize: canvas.bounds.size)
        let pos = guideDragSnapper.position(orientation, at: d, modifiers: e.modifierFlags, in: session)
        switch phase {
        case 0, 1:
            pendingGuide = canvas.bounds.contains(p) ? (orientation, pos) : nil
        default:
            pendingGuide = nil
            if canvas.bounds.contains(p) {
                session.addGuide(orientation, at: pos)
            }
        }
        canvas.refreshOverlay()
    }
}
