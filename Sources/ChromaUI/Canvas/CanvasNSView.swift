// The canvas: an MTKView that owns a `CanvasRenderer`, routes pointer, tablet, key and gesture input to the
// active tool, and draws tool overlays above the image.
//
// Performance rule: brush dabs reach the renderer through `session.onInvalidate` only. Nothing here
// writes observed session state per dab or per pointer move: the pointer goes to `session.pointerFeed`
// (AppKit readouts) and, throttled, to `session.pointerLocation` (`PointerPublisher`). Marching ants
// stop while the window is hidden. Handlers carry `input` signposts (see `PerfSignpost`).
import AppKit
import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
import MetalKit
import UniformTypeIdentifiers

public final class CanvasNSView: MTKView, CanvasHosting {
    let session: EditorSession
    private(set) var renderer: CanvasRenderer!
    let overlay = CanvasOverlayView(frame: .zero)
    /// Rulers and the guide drag preview live in the container.
    weak var container: CanvasContainerView?

    // Input state
    private var keyMonitor: Any?
    private var pointerMonitor: Any?
    private var spaceHeld = false
    private var panAnchor: CGPoint?
    /// Tool that received mouseDown; it gets the rest of the gesture even if modifiers change.
    private var dragTool: (any Tool)?
    private var gestureInput: CanvasGestureInput?
    private var sampledWithTemporaryTool = false
    /// Eyedropper while ⌥ is held with a painting tool.
    private var temporaryTool: ToolID?
    private var guideDrag: (id: UUID, orientation: Guide.Orientation)?
    private var guideDragSnapper = GuideDragSnapper()
    private var pointer: CGPoint?
    private var canvasCursor: NSCursor?
    private var lastDigit: (value: Int, time: TimeInterval)?
    private var mouseIsDown = false

    // View state
    private var didInitialFit = false
    private var animation: (from: Viewport, to: Viewport, start: CFTimeInterval, duration: Double)?
    private var displayLinkRef: CADisplayLink?
    private var animationToken = 0
    private var rotationSettle: DispatchWorkItem?
    /// Layer-derived marks can be reused while only the viewport changes.
    private var overlayArtboards: (revision: UInt64, marks: [CanvasOverlayView.ArtboardMark])?
    /// A tool change may still be awaiting its observation callback when the first pointer event arrives.
    private var overlayToolID: ToolID?
    private(set) var textEditor: InlineTextEditorController?
    /// The inline type editor's layer, if one is open (diagnostics and tests).
    var textEditorLayerID: LayerID? { textEditor?.layerID }
    private var lastSelectionRevision: UInt64?
    /// False while the window is detached, minimized or fully covered.
    private var windowVisible = false
    private var windowObservers: [NSObjectProtocol] = []
    /// Keeps keyboard focus on the canvas when nothing the user chose holds it.
    private lazy var keyFocus = CanvasKeyFocus(canvas: self) { [weak self] in self?.textEditor?.view ?? self }
    private lazy var pointerPublisher = PointerPublisher { [weak self] p in self?.session.pointerLocation = p }
    /// View ▸ Show Performance HUD.
    private var hud: PerformanceHUDView?
    /// The hovered layer's bounds outline (Move tool hover, Layers-panel hover).
    let hoverBounds = CanvasHoverBounds()

    override public var isFlipped: Bool { true }
    override public var acceptsFirstResponder: Bool { true }
    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero, device: MetalContext.shared.device)
        renderer = CanvasRenderer(view: self)
        clipsToBounds = true
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Canvas")
        attach()
    }
    required init(coder: NSCoder) { fatalError("CanvasNSView is created in code") }

    // MARK: Session hookup

    private func attach() {
        session.canvasHost = self
        renderer.document = session.document
        renderer.setExposure(session.viewExposure)
        syncRendererSelection(session.document)
        renderer.showsPixelGrid = session.showPixelGrid
        session.onInvalidate = { [weak self] rect in self?.documentChanged(rect) }
        session.onOverlayInvalidate = { [weak self] in self?.refreshOverlay() }
        hoverBounds.onChange = { [weak self] in
            guard let self else { return }
            overlay.setHoverBounds(session.showExtras ? hoverBounds.rect : nil)
        }
        session.onSelectionPreview = { [weak self] in self?.syncSelectionPreview() }
        renderer.transformPreview = session.transformPreview
        renderer.transformStyle = CanvasStyle.transformStyle
        session.onTransformPreview = { [weak self] sample in
            guard let self else { return }
            let hadSample = renderer.transformPreview != nil
            renderer.transformPreview = sample
            if !hadSample && sample != nil { refreshOverlay() }
        }
        renderer.onTransformPresented = { [weak self] sample in
            guard let self, SelectionTools.didPresentTransform(sample, in: session) else { return }
            refreshOverlay()
        }
        showOpeningFill()
        observe { [weak self] in _ = self?.session.viewExposure } changed: { [weak self] in
            guard let self else { return }
            renderer.setExposure(session.viewExposure)
        }
        observe { [weak self] in _ = self?.session.viewport } changed: { [weak self] in self?.viewportChanged() }
        observe { [weak self] in _ = self?.session.textEditingLayerID } changed: { [weak self] in self?.syncTextEditor() }
        observe { [weak self] in _ = self?.session.app.activeToolID } changed: { [weak self] in self?.toolChanged() }
        observe { [weak self] in _ = self?.session.app.activeSession } changed: { [weak self] in self?.syncSelectionPreview() }
        observe { [weak self] in _ = self?.session.showExtras } changed: { [weak self] in
            guard let self else { return }
            syncRendererSelection(session.document)
            refreshOverlay()
            updateCursor()
        }
        observe { [weak self] in
            guard let self else { return }
            let marks = session.canvasMarkPreferences
            _ = (marks.showsSlices, marks.showsColorSamplers, marks.showsArtboardOutlines)
            _ = session.snapPreferences.settings.showsSmartGuides
        } changed: { [weak self] in self?.refreshOverlay() }
        observe { [weak self] in _ = self?.session.showPixelGrid } changed: { [weak self] in
            guard let self else { return }
            renderer.showsPixelGrid = session.showPixelGrid
        }
        observe { [weak self] in _ = self?.session.options } changed: { [weak self] in
            self?.textEditor?.typeStyleChanged()
            self?.refreshOverlay(); self?.updateCursor()
        }
        // The options bar's text color is the foreground color.
        observe { [weak self] in _ = self?.session.app.foregroundColor } changed: { [weak self] in
            self?.textEditor?.typeStyleChanged()
        }
        observe { [weak self] in _ = self?.session.structureRevision } changed: { [weak self] in self?.refreshOverlay() }
        observe { _ = PerformanceHUDSettings.shared.isVisible } changed: { [weak self] in self?.syncHUD() }
        observe {
            let prefs = MovePreferences.shared
            _ = (prefs.showsHoverBounds, prefs.showsLayersPanelHoverBounds)
        } changed: { [weak self] in self?.refreshOverlay() }
        observe { [weak self] in _ = self?.subtitle } changed: { [weak self] in self?.scheduleSubtitle() }
    }

    /// The canvas needs a moment to draw a new document's first frame. Until that frame is on screen the overlay
    /// fills the document with its background color, so it doesn't open as an empty pasteboard-colored rectangle.
    private func showOpeningFill() {
        guard let fill = session.openingFill else { return }
        session.openingFill = nil
        overlay.openingFill = fill
        renderer.onNextPresent = { [weak self] in self?.overlay.openingFill = nil }
        // A dropped first drawable never reports presentation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.overlay.openingFill = nil }
    }

    // MARK: Window subtitle

    /// A subtitle change lays out the titlebar and window. Defer the zoom and layer name update until input pauses.
    private var subtitle: String {
        StatusBarFormat.zoom(session.viewSummary.zoom) + (session.layerRows.activeLayerName.map { " · \($0)" } ?? "")
    }

    static let subtitleDelay = 0.5
    private var subtitleWork: DispatchWorkItem?

    private func scheduleSubtitle() {
        subtitleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.updateSubtitle() } }
        subtitleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.subtitleDelay, execute: work)
    }

    func updateSubtitle() {
        subtitleWork?.cancel()
        subtitleWork = nil
        guard let w = window else { return }
        let s = subtitle
        if w.subtitle != s { w.subtitle = s }
    }

    // MARK: Performance HUD

    /// The probe can sample display timing with the HUD hidden.
    var measuresPresentations = false {
        didSet { syncPresentationTiming() }
    }

    private func syncPresentationTiming() {
        if measuresPresentations || renderer.tracksGPUTime {
            renderer.onPresentationResult = { [weak self] time, input, viewportChangedAt in
                guard let self, session.canvasHost === self,
                      session.app.activeSession.map({ $0 === session }) ?? true else { return }
                MainThreadMonitor.shared.notePresent(at: time, input: input, viewportChangedAt: viewportChangedAt)
            }
        } else {
            renderer.onPresentationResult = nil
        }
    }

    private func syncHUD() {
        let wanted = PerformanceHUDSettings.shared.isVisible && window != nil
        if wanted, hud == nil {
            let h = PerformanceHUDView(frame: CGRect(origin: .zero, size: PerformanceHUDView.size))
            h.gpuTimes = { [weak renderer] in (renderer?.canvasGPUMilliseconds, renderer?.refinementGPUMilliseconds) }
            addSubview(h, positioned: .above, relativeTo: overlay)
            hud = h
            layoutHUD()
        } else if !wanted, let h = hud {
            h.setActive(false)
            h.removeFromSuperview()
            hud = nil
        }
        renderer.tracksGPUTime = wanted && windowVisible
        syncPresentationTiming()
        hud?.setActive(windowVisible)
    }

    private func layoutHUD() {
        guard let h = hud else { return }
        let m = Theme.space2
        h.frame = CGRect(x: bounds.maxX - PerformanceHUDView.size.width - m, y: m,
                         width: PerformanceHUDView.size.width, height: PerformanceHUDView.size.height)
    }

    /// Re-runs `changed` every time something read in `read` changes (Observation, no SwiftUI).
    private func observe(_ read: @escaping @MainActor () -> Void, changed: @escaping @MainActor () -> Void) {
        withObservationTracking { read() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                changed()
                observe(read, changed: changed)
            }
        }
    }

    private func documentChanged(_ rect: IntRect?) {
        let doc = session.canvasDocument
        let enteringFloat32 = doc.pixelFormat == .rgba32f && renderer.document?.pixelFormat != .rgba32f
        // A paint update can start preparing its snapshot inside updateDocument.
        syncRendererSelection(doc)
        renderer.updateDocument(doc, dirty: rect, paintTimestamp: session.canvasPaintTimestamp)
        if enteringFloat32 { renderer.setExposure(session.viewExposure) }
        // Undo or a command may have changed (or removed) the layer being typed into.
        textEditor?.documentDidChange()
        if rect == nil { refreshOverlay() }
    }

    /// A dialog's preview shows while its document is the one in front.
    private var selectionPreview: SelectionPreview? {
        session.app.activeSession.map { $0 === session } ?? true ? session.selectionPreview : nil
    }

    private func syncSelectionPreview() {
        overlay.selectionImage = selectionPreview?.image
        syncRendererSelection(session.document)
    }

    private func syncRendererSelection(_ doc: Document) {
        let selection = selectionPreview.map(\.edges) ?? (session.showExtras ? doc.selection : nil)
        let rev = selection?.revision
        guard rev != lastSelectionRevision else { return }
        lastSelectionRevision = rev
        renderer.selection = selection
    }

    private func observeWindowVisibility(_ w: NSWindow) {
        removeWindowObservers()
        let center = NotificationCenter.default
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            windowObservers.append(center.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.windowVisibilityChanged() }
            })
        }
        let pointerExits: [(Notification.Name, AnyObject?)] = [
            (NSWindow.didResignKeyNotification, w),
            (NSApplication.didResignActiveNotification, nil),
        ]
        for (name, object) in pointerExits {
            windowObservers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.endSpacePan()
                    self?.clearCanvasPointer()
                }
            })
        }
        windowObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncCanvasPointer() }
        })
        windowVisibilityChanged()
    }

    private func removeWindowObservers() {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.removeAll()
    }

    private func windowVisibilityChanged() {
        guard let w = window else { return }
        setWindowVisible(w.occlusionState.contains(.visible) && !w.isMiniaturized)
    }

    private func setWindowVisible(_ visible: Bool) {
        guard visible != windowVisible else { return }
        windowVisible = visible
        if !visible { clearCanvasPointer() }
        if session.canvasHost === self { session.isWindowVisible = visible }
        renderer.tracksGPUTime = hud != nil && visible
        syncPresentationTiming()
        renderer.setWindowVisible(visible)
        hud?.setActive(visible)
    }

    // MARK: Layout

    public var canvasSize: CGSize { bounds.size }

    override public func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else { return }
        if !didInitialFit {
            didInitialFit = true
            session.viewport = .fit(session.document.size, in: bounds.size,
                                    pixelAspect: session.document.pixelAspectRatio.ratio)
        }
        session.viewSize = bounds.size
        renderer.viewport = session.viewport
        textEditor?.updateLayout()
        refreshOverlay(force: true)
        container?.syncRulers()
        layoutHUD()
        syncCanvasPointer()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if session.canvasHost === self { session.canvasBackingScale = Double(window?.backingScaleFactor ?? 1) }
        syncHUD()
        updateSubtitle()
        if let w = window {
            observeWindowVisibility(w)
            installKeyMonitor()
            installPointerMonitor()
            updatePasteboardColor()
            keyFocus.attach(to: w)
        } else {
            keyFocus.detach()
            setWindowVisible(false)
            removeWindowObservers()
            removeKeyMonitor()
            session.canvasPicker?.end()
            session.selectionPreview = nil
            if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
            pointerMonitor = nil
            endSpacePan()
            clearCanvasPointer()
            stopAnimation()
        }
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if session.canvasHost === self { session.canvasBackingScale = Double(window?.backingScaleFactor ?? 1) }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updatePasteboardColor()
        refreshOverlay(force: true)
    }

    private func updatePasteboardColor() {
        let c = CanvasStyle.resolved(Theme.stage, in: effectiveAppearance)
        renderer.pasteboardColor = RGBA(r: Float(c.r), g: Float(c.g), b: Float(c.b))
    }

    // MARK: Viewport

    private func viewportChanged(timestamp: Double? = nil) {
        // Gesture handlers apply the viewport immediately. The queued observer can then skip that
        // same update, but must still pick up any newer change from a panel or another command.
        let viewport = session.viewport
        guard renderer.viewport != viewport else { return }
        renderer.updateViewport(viewport, timestamp: timestamp)
        textEditor?.updateLayout()
        refreshOverlay()
        container?.syncRulers()
    }

    /// Writes the viewport the user is driving directly (gestures): no animation.
    private func applyViewport(_ v: Viewport, timestamp: Double? = nil) {
        stopAnimation()
        if session.viewport != v { session.viewport = v }
        viewportChanged(timestamp: timestamp)
    }

    public func setViewport(_ v: Viewport, animated: Bool) {
        rotationSettle?.cancel()
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard animated, !reduce, window != nil else { applyViewport(v); return }
        animation = (session.viewport, v, CACurrentMediaTime(), Theme.dur2)
        // Display links pause while the window is hidden or occluded; land on the target regardless.
        animationToken &+= 1
        let token = animationToken
        DispatchQueue.main.asyncAfter(deadline: .now() + Theme.dur2 + 0.1) { [weak self] in
            guard let self, animationToken == token, let a = animation else { return }
            applyViewport(a.to)
        }
        if displayLinkRef == nil {
            let link = displayLink(target: self, selector: #selector(animationStep(_:)))
            link.add(to: .main, forMode: .common)
            displayLinkRef = link
        }
    }

    @objc private func animationStep(_ link: CADisplayLink) {
        guard let a = animation else { stopAnimation(); return }
        let t = min((CACurrentMediaTime() - a.start) / a.duration, 1)
        // Apply the exact target once so the overlay and renderer agree on the final frame.
        if t >= 1 { applyViewport(a.to); return }
        let k = AuroraEase.value(at: t)
        var v = a.to
        // Zoom interpolates in log space so each frame scales by the same ratio.
        v.zoom = exp(log(a.from.zoom) + (log(a.to.zoom) - log(a.from.zoom)) * k)
        v.center = CGPoint(x: a.from.center.x + (a.to.center.x - a.from.center.x) * k,
                           y: a.from.center.y + (a.to.center.y - a.from.center.y) * k)
        v.rotation = a.from.rotation + (a.to.rotation - a.from.rotation) * k
        session.viewport = v
        viewportChanged()
    }

    /// Ends any viewport animation where it is (the latest action owns the destination).
    private func stopAnimation() {
        animation = nil
        displayLinkRef?.invalidate()
        displayLinkRef = nil
    }

    // MARK: Overlay

    private var effectiveTool: any Tool { session.tool(for: temporaryTool ?? session.activeToolID) }

    func refreshOverlay(force: Bool = false) {
        let signpost = PerfSignpost.overlay.beginInterval("refreshOverlay", id: PerfSignpost.overlay.makeSignpostID())
        defer { PerfSignpost.overlay.endInterval("refreshOverlay", signpost) }
        var c = CanvasOverlayView.Content()
        c.transform = session.viewport.transform(viewSize: bounds.size)
        c.documentSize = session.document.size
        c.zoom = session.viewport.zoom
        let tool = effectiveTool
        var items = tool.overlay(session)
        if pointer == nil || session.canvasPicker != nil {
            // Pressure and eyedropper sampling outlines come from tool state, which outlives mouse exit.
            items.removeAll { if case .brushOutline = $0 { true } else { false } }
        }
        if tool.id == .move && session.transformPreview != nil {
            // The handles and their box travel in the Metal drawable. AppKit still draws the label.
            for case .label(let text, let anchor) in items {
                c.transformLabel = .init(text: text, anchor: anchor)
            }
        } else {
            c.items = items
        }
        let extras = session.showExtras
        let stale = tool.hasStaleState(session)
        // A vector mask being moved with its layer would show its outline where the drag began.
        let movesMask = session.document.isVectorMaskActive && tool.hasPendingState && !stale
            && (tool.id == .move || tool.id == .artboard)
        if extras, !PathTools.contains(tool.id), !movesMask, let path = session.document.activePath, !path.isEmpty {
            c.items.insert(.pathGeometry(path, selected: []), at: 0)
        }
        c.items += textEditor?.overlayItems ?? []
        if extras, session.snapPreferences.settings.showsSmartGuides {
            c.snap = textEditor?.snapFeedback ?? (stale ? nil : (tool as? any SnapFeedbackProviding)?.snapFeedback)
        }
        if session.guidesVisible { c.guides = session.document.guides }
        let marks = session.canvasMarkPreferences
        if tool.id == .slice || tool.id == .sliceSelect || (extras && marks.showsSlices) {
            c.slices = session.document.slices
        }
        if tool.id == .colorSampler || (extras && marks.showsColorSamplers) {
            c.samplers = session.document.colorSamplers
        }
        if tool.id == .artboard || (extras && marks.showsArtboardOutlines) {
            let revision = session.documentRevision
            if overlayArtboards?.revision != revision {
                let canvas = session.document.bounds
                let outlines: [CanvasOverlayView.ArtboardMark] = session.document.layers.compactMap { layer in
                    guard layer.isVisible, let board = layer.artboard else { return nil }
                    let rect = board.rect.intersection(canvas)
                    return rect.isEmpty ? nil : .init(name: layer.name, rect: rect)
                }
                overlayArtboards = (revision, outlines)
            }
            c.artboards = overlayArtboards?.marks ?? []
        }
        c.pendingGuide = container?.pendingGuide
        (c.brush, c.pointerCrosshair) = brushOutline()
        c.brushShape = tool.brushOutlineShape(session)
        if extras {
            hoverBounds.update(session, pointer: hoverPointer, canvasHover: canvasHoverAllowed)
            c.hoverBounds = hoverBounds.rect
        }
        overlayToolID = tool.id
        overlay.setContent(c, force: force)
    }

    /// Plain brush feedback changes just two shape layers. Leave guides, paths, the document edge
    /// and selection preview in place. A tool or view transition still needs a complete refresh.
    func updateBrushOutline(for id: ToolID) -> Bool {
        guard pointer != nil, id == overlayToolID, id == session.activeToolID, temporaryTool == nil,
              textEditor == nil, session.canvasPicker == nil, renderer.viewport == session.viewport else { return false }
        let tool = effectiveTool
        let items = tool.overlay(session)
        guard items.count == 1, case .brushOutline = items[0] else { return false }
        let (brush, crosshair) = brushOutline()
        overlay.setPointerMarks(brush: brush, shape: tool.brushOutlineShape(session), crosshair: crosshair)
        overlay.setBrushOutline(items[0])
        return true
    }

    // MARK: Hover bounds

    /// The pointer in document space, for the hover outline.
    private var hoverPointer: CGPoint? {
        pointer.map { session.viewport.viewToDocument($0, viewSize: bounds.size) }
    }

    /// Show Layer Bounds on Hover applies while the Move tool waits for a click: not during a drag, pan or
    /// guide drag, over a guide, while type is being edited or while a transform is pending.
    private var canvasHoverAllowed: Bool {
        pointer != nil && !mouseIsDown && !spaceHeld && panAnchor == nil && guideDrag == nil && textEditor == nil
            && effectiveTool.id == .move && session.pendingTool(for: .move) == nil && hoveredGuide == nil
            && session.canvasPicker == nil
    }

    /// Recomputes the hover outline after the pointer or gesture state changed; redraws only when it changed.
    private func updateHoverBounds() {
        if session.showExtras, hoverBounds.update(session, pointer: hoverPointer, canvasHover: canvasHoverAllowed) {
            overlay.setHoverBounds(hoverBounds.rect)
        }
    }

    /// Show Hover Bounds from Layers: the Layers panel reports the row under the pointer (nil when none).
    func setLayersPanelHover(_ id: LayerID?) {
        guard id != hoverBounds.layersPanelLayer else { return }
        hoverBounds.layersPanelLayer = id
        updateHoverBounds()
    }

    /// The brush outline (or tiny-brush crosshair) drawn at the pointer in place of the system cursor.
    private func brushOutline() -> ((center: CGPoint, diameter: CGFloat)?, CGPoint?) {
        guard let p = pointer, !spaceHeld, guideDrag == nil, hoveredGuide == nil, session.canvasPicker == nil,
              case .brush(let d) = effectiveTool.cursor(session) else { return (nil, nil) }
        let vd = CGFloat(d * session.viewport.zoom)
        if vd < CanvasStyle.minBrushOutline { return (nil, nil) }   // the system crosshair cursor shows instead
        return ((p, vd), nil)
    }

    /// Cheap redraw while only the pointer moved: just the old and new brush outline areas.
    private func pointerMoved(to p: CGPoint?) {
        pointer = p
        let (b, cross) = brushOutline()
        // The brush outline and crosshair are shape layers: moving them redraws nothing on the CPU.
        overlay.setPointerMarks(brush: b, shape: effectiveTool.brushOutlineShape(session), crosshair: cross)
        container?.updateRulerPointer(p)
    }

    // MARK: Cursor

    private var hoveredGuide: Guide? {
        guard let p = pointer, canDragGuides else { return nil }
        return guide(at: p)
    }

    private var canDragGuides: Bool {
        session.guidesVisible && !session.guidesLocked
            && (session.activeToolID == .move || NSEvent.modifierFlags.contains(.command))
    }

    /// Right-click on a guide (any tool): delete that guide, lock or unlock guides, clear them all.
    override public func menu(for event: NSEvent) -> NSMenu? {
        guard session.guidesVisible, !mouseIsDown, guideDrag == nil else { return super.menu(for: event) }
        let p = convert(event.locationInWindow, from: nil)
        guard let g = guide(at: p) else { return super.menu(for: event) }
        let session = session
        let menu = NSMenu()
        menu.autoenablesItems = false
        let locked = session.guidesLocked
        let delete = ActionMenuItem("Delete Guide", enabled: !locked) { [weak self] in
            session.removeGuide(g.id)
            self?.refreshOverlay(); self?.updateCursor()
        }
        if locked { delete.toolTip = "Guides are locked. Unlock them to delete one." }
        menu.addItem(delete)
        menu.addItem(ActionMenuItem(locked ? "Unlock Guides" : "Lock Guides") { [weak self] in
            session.guidesLocked.toggle()
            self?.updateCursor()
        })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Clear Guides") { [weak self] in
            session.clearGuides()
            self?.refreshOverlay(); self?.updateCursor()
        })
        return menu
    }

    private func guide(at viewPoint: CGPoint) -> Guide? {
        let t = session.viewport.transform(viewSize: bounds.size)
        let doc = viewPoint.applying(t.inverted())
        return session.document.guides.last { g in
            let stretch = g.orientation == .vertical ? session.viewport.pixelAspect : 1
            let slop = Double(CanvasStyle.guideHitSlop) / (session.viewport.zoom * stretch)
            return abs((g.orientation == .horizontal ? doc.y : doc.x) - g.position) <= slop
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas where t.owner === self { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect, .enabledDuringMouseDrag],
                                       owner: self, userInfo: nil))
    }

    override public func cursorUpdate(with event: NSEvent) {
        guard isCanvasHit(event.locationInWindow) else { clearCanvasPointer(); return }
        if pointer == nil { pointerMoved(to: convert(event.locationInWindow, from: nil)) }
        updateCursor()
    }

    func updateCursor() {
        guard let p = pointer, bounds.contains(p) else { return }
        // Set a changed cursor once to avoid registering its image again on ordinary pointer moves.
        let c = cursor()
        canvasCursor = c
        if NSCursor.current !== c { c.set() }
    }

    private func cursor() -> NSCursor {
        if spaceHeld { return panAnchor != nil ? .closedHand : .openHand }
        if let picker = session.canvasPicker { return picker.cursor }
        if let g = guideDrag ?? hoveredGuide.map({ ($0.id, $0.orientation) }) {
            return g.orientation == .horizontal ? .resizeUpDown : .resizeLeftRight
        }
        let tool = effectiveTool
        let point = pointer.map { session.viewport.viewToDocument($0, viewSize: bounds.size) }
        switch point.map({ tool.cursor(at: $0, session) }) ?? tool.cursor(session) {
        case .arrow, .move: return .arrow
        case .crosshair: return .crosshair
        case .hand: return .openHand
        case .closedHand: return .closedHand
        case .text: return .iBeam
        case .eyedropper: return CanvasCursors.eyedropper
        case .zoomIn: return CanvasCursors.zoomIn
        case .zoomOut: return CanvasCursors.zoomOut
        case .notAllowed: return .operationNotAllowed
        case .rotate: return CanvasCursors.rotate
        case .resizeHorizontal: return CanvasCursors.resizeHorizontal
        case .resizeVertical: return CanvasCursors.resizeVertical
        case .resizeDownRight: return CanvasCursors.resizeDownRight
        case .resizeUpRight: return CanvasCursors.resizeUpRight
        case .pen: return CanvasCursors.pen
        case .penAdd: return CanvasCursors.penAdd
        case .penDelete: return CanvasCursors.penDelete
        case .penClose: return CanvasCursors.penClose
        case .convertPoint: return CanvasCursors.convertPoint
        case .directSelection: return CanvasCursors.directSelection
        case .brush(let d):
            return CGFloat(d * session.viewport.zoom) < CanvasStyle.minBrushOutline ? .crosshair : CanvasCursors.blank
        case .none: return CanvasCursors.blank
        }
    }

    private func toolChanged() {
        if textEditor != nil, session.activeToolID != .text { endTextEditing(commit: true) }
        temporaryTool = nil
        refreshOverlay()
        updateCursor()
    }

    /// A `CanvasPicker` took the canvas from the tool, or gave it back.
    func pickerChanged() {
        updateTemporaryTool(NSEvent.modifierFlags)
        refreshOverlay()
        updateCursor()
    }

    // MARK: Events → ToolEvent

    private func toolEvent(_ e: NSEvent, stripOption: Bool = false) -> ToolEvent {
        let p = convert(e.locationInWindow, from: nil)
        var mods = Self.modifiers(e.modifierFlags)
        if stripOption { mods.remove(.option) }
        if gestureInput?.tool == .rectangularMarquee || gestureInput?.tool == .ellipticalMarquee,
           CGEventSource.keyState(.combinedSessionState, key: 49) { mods.insert(.space) }
        let tablet = e.type == .tabletPoint || e.subtype == .tabletPoint
        let clicks = switch e.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp: e.clickCount
        default: 0
        }
        // AppKit's y is positive when the pen leans away from the person, toward the top of the view.
        let tilt = tablet ? Self.documentTilt(CGPoint(x: e.tilt.x, y: -e.tilt.y), in: session.viewport) : .zero
        return ToolEvent(location: session.viewport.viewToDocument(p, viewSize: bounds.size), viewLocation: p,
                         pressure: tablet ? e.pressure : 1, tilt: tilt, modifiers: mods, clickCount: clicks,
                         timestamp: e.timestamp, isTablet: tablet)
    }

    /// A lean in view space (y down) as a lean in document space: the direction that looks the same on a turned or
    /// stretched canvas, and just as far over.
    static func documentTilt(_ tilt: CGPoint, in viewport: Viewport) -> CGPoint {
        guard tilt != .zero else { return .zero }
        var lean = tilt.applying(CGAffineTransform(rotationAngle: -viewport.rotation))
        lean.x /= viewport.pixelAspect
        return lean * (tilt.length / lean.length)
    }

    static func modifiers(_ f: NSEvent.ModifierFlags) -> ToolModifiers {
        var m: ToolModifiers = []
        if f.contains(.shift) { m.insert(.shift) }
        if f.contains(.option) { m.insert(.option) }
        if f.contains(.command) { m.insert(.command) }
        if f.contains(.control) { m.insert(.control) }
        return m
    }

    // MARK: Mouse

    override public func mouseDown(with e: NSEvent) {
        if !spaceHeld, session.canvasPicker?.takesMouse(e, in: self) == true { return }
        let signpost = PerfSignpost.input.beginInterval("mouseDown", id: PerfSignpost.input.makeSignpostID())
        defer { PerfSignpost.input.endInterval("mouseDown", signpost) }
        window?.makeFirstResponder(self)
        stopAnimation()
        rotationSettle?.cancel()
        SelectionTools.cancelObjectAnalysis(in: session)
        updateTemporaryTool(e.modifierFlags)
        mouseIsDown = true
        let p = convert(e.locationInWindow, from: nil)
        pointerMoved(to: isCanvasHit(e.locationInWindow) ? p : nil)
        updateHoverBounds()
        if spaceHeld {
            // Space-⌘-click zooms in, Space-⌥-click zooms out, plain Space drags the view.
            if e.modifierFlags.contains(.command) { zoomStep(up: true, at: p); return }
            if e.modifierFlags.contains(.option) { zoomStep(up: false, at: p); return }
            panAnchor = p
            updateCursor()
            return
        }
        if canDragGuides, let g = guide(at: p) {
            guideDrag = (g.id, g.orientation)
            guideDragSnapper = GuideDragSnapper()
            updateCursor()
            return
        }
        let tool = effectiveTool
        if session.menuFacts.exact16Reason != nil, let reason = session.toolUnavailableReason(tool.id) {
            session.showMessage(reason)
            return
        }
        session.discardUnfinishedLayers(sparing: session.activeToolID)
        // Moving the view waits for nothing.
        if ![.hand, .zoom, .rotateView].contains(tool.id) {
            // Letting go of ⌥ doesn't end the Eyedropper's work, and this press can paint with its color.
            session.finishColorSamples()
            SelectionTools.finishMatches(in: session, sparing: tool.id)
        }
        // High-rate input while drawing: deliver every pointer sample instead of coalescing.
        NSEvent.isMouseCoalescingEnabled = false
        dragTool = tool
        sampledWithTemporaryTool = temporaryTool != nil
        var event = toolEvent(e, stripOption: sampledWithTemporaryTool)
        if let format = session.document.inkFormat, ![.hand, .zoom, .rotateView].contains(tool.id) {
            gestureInput = CanvasGestureInput(tool: tool.id, format: format, context: session)
        } else { gestureInput = nil }
        event.input = gestureInput
        tool.mouseDown(event, session)
        afterToolEvent()
        if tool.id == .contentAwareMove { updateCursor() }
    }

    override public func mouseDragged(with e: NSEvent) {
        if session.canvasPicker?.takesMouse(e, in: self) == true { return }
        let signpost = PerfSignpost.input.beginInterval("mouseDragged", id: PerfSignpost.input.makeSignpostID())
        defer { PerfSignpost.input.endInterval("mouseDragged", signpost) }
        let p = convert(e.locationInWindow, from: nil)
        let overCanvas = isCanvasHit(e.locationInWindow)
        if !overCanvas { clearCanvasPointer() }
        if let a = panAnchor {
            var v = session.viewport
            v.pan(by: CGPoint(x: p.x - a.x, y: p.y - a.y))
            panAnchor = p
            applyViewport(v, timestamp: e.timestamp)
            return
        }
        if let g = guideDrag {
            session.moveGuide(g.id, to: guidePosition(g.orientation, p, e.modifierFlags), commit: false)
            refreshOverlay()
            return
        }
        guard let tool = dragTool else { return }
        if overCanvas { pointerMoved(to: p); updateCursor() }
        var event = toolEvent(e, stripOption: sampledWithTemporaryTool)
        event.input = gestureInput
        tool.mouseDragged(event, session)
        afterToolEvent()
    }

    override public func mouseUp(with e: NSEvent) {
        if session.canvasPicker?.takesMouse(e, in: self) == true { return }
        let signpost = PerfSignpost.input.beginInterval("mouseUp", id: PerfSignpost.input.makeSignpostID())
        defer { PerfSignpost.input.endInterval("mouseUp", signpost) }
        mouseIsDown = false
        NSEvent.isMouseCoalescingEnabled = true
        let p = convert(e.locationInWindow, from: nil)
        let overCanvas = isCanvasHit(e.locationInWindow)
        if overCanvas { pointerMoved(to: p) } else { clearCanvasPointer() }
        if panAnchor != nil {
            panAnchor = nil
            updateCursor()
            return
        }
        if let g = guideDrag {
            guideDrag = nil
            defer { guideDragSnapper = GuideDragSnapper() }
            // Dropping a guide back outside the canvas removes it, like dragging it onto a ruler.
            if bounds.contains(p) { session.moveGuide(g.id, to: guidePosition(g.orientation, p, e.modifierFlags), commit: true) }
            else { session.removeGuide(g.id) }
            refreshOverlay(); updateCursor()
            return
        }
        guard let tool = dragTool else { return }
        dragTool = nil
        var event = toolEvent(e, stripOption: sampledWithTemporaryTool)
        event.input = gestureInput
        tool.mouseUp(event, session)
        gestureInput = nil
        if overCanvas { publishPointer(p) }
        afterToolEvent()
        // ⌥ may have been released during the gesture.
        updateTemporaryTool(NSEvent.modifierFlags)
        updateHoverBounds()
        if tool.id == .contentAwareMove { updateCursor() }
    }

    override public func mouseMoved(with e: NSEvent) {
        let signpost = PerfSignpost.input.beginInterval("mouseMoved", id: PerfSignpost.input.makeSignpostID())
        defer { PerfSignpost.input.endInterval("mouseMoved", signpost) }
        guard isCanvasHit(e.locationInWindow) else { clearCanvasPointer(); return }
        pointerHovered(at: convert(e.locationInWindow, from: nil))
        if session.canvasPicker == nil { effectiveTool.mouseMoved(toolEvent(e, stripOption: temporaryTool != nil), session) }
        updateCursor()
    }

    /// The pointer moved over the canvas to `p` (view space) with no button down: the part of `mouseMoved`
    /// after its hit test, apart from the tool's own handler and the cursor. Tests and benchmarks call it directly.
    func pointerHovered(at p: CGPoint) {
        pointerMoved(to: p)
        publishPointer(p)
        updateHoverBounds()
    }

    override public func mouseEntered(with e: NSEvent) { mouseMoved(with: e) }

    override public func mouseExited(with e: NSEvent) { clearCanvasPointer() }

    private func clearCanvasPointer() {
        guard pointer != nil else { return }
        pointerMoved(to: nil)
        if session.canvasPicker == nil { effectiveTool.mouseExited(session) }
        refreshOverlay()
        session.pointerFeed.update(nil, documentSize: session.document.size)
        pointerPublisher.submit(nil)
        if NSCursor.current === canvasCursor { NSCursor.arrow.set() }
        canvasCursor = nil
    }

    private func isCanvasHit(_ locationInWindow: CGPoint) -> Bool {
        guard let w = window, w.isKeyWindow, windowVisible, !isHiddenOrHasHiddenAncestor,
              visibleRect.contains(convert(locationInWindow, from: nil)),
              let content = w.contentView else { return false }
        let point = content.superview?.convert(locationInWindow, from: nil) ?? locationInWindow
        return content.hitTest(point) === self
    }

    private func syncCanvasPointer() {
        guard let w = window, w.isKeyWindow,
              NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == w.windowNumber,
              isCanvasHit(w.mouseLocationOutsideOfEventStream) else { clearCanvasPointer(); return }
        let point = convert(w.mouseLocationOutsideOfEventStream, from: nil)
        pointerMoved(to: point)
        publishPointer(point)
        refreshOverlay()
        updateCursor()
    }

    private func installPointerMonitor() {
        guard pointerMonitor == nil else { return }
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .leftMouseDown,
                                                                     .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self else { return event }
            // A sibling panel can win the hit test while the tracking rect still contains the cursor.
            if pointer != nil, event.window !== window || !isCanvasHit(event.locationInWindow) {
                clearCanvasPointer()
            }
            if event.type != .mouseMoved, event.type != .mouseEntered { pressInWindow(event) }
            return event
        }
    }

    private func publishPointer(_ p: CGPoint) {
        let d = session.viewport.viewToDocument(p, viewSize: bounds.size)
        session.pointerFeed.update(d, documentSize: session.document.size)
        pointerPublisher.submit(d)
    }

    private func guidePosition(_ o: Guide.Orientation, _ p: CGPoint, _ flags: NSEvent.ModifierFlags) -> Double {
        let d = session.viewport.viewToDocument(p, viewSize: bounds.size)
        return guideDragSnapper.position(o, at: d, modifiers: flags, in: session)
    }

    /// Tools may change the viewport or the selection; keep the view in step.
    private func afterToolEvent() {
        viewportChanged()
    }

    override public func tabletPoint(with e: NSEvent) {
        // Pen samples between drags arrive here on some tablets; treat them as drags while pressed.
        if mouseIsDown { mouseDragged(with: e) }
    }

    // MARK: Gestures

    override public func magnify(with e: NSEvent) {
        let anchor = convert(e.locationInWindow, from: nil)
        var v = session.viewport
        v.zoom(to: v.zoom * (1 + e.magnification), anchor: anchor, viewSize: bounds.size)
        applyViewport(v, timestamp: e.timestamp)
    }

    override public func rotate(with e: NSEvent) {
        let anchor = convert(e.locationInWindow, from: nil)
        var v = session.viewport
        // Trackpad rotation is counter-clockwise positive; view space is y-down.
        v.rotate(to: v.rotation - Double(e.rotation) * .pi / 180, anchor: anchor, viewSize: bounds.size)
        applyViewport(v, timestamp: e.timestamp)
        rotationSettle?.cancel()
        let angle = v.rotation
        let level = (angle / (2 * .pi)).rounded() * (2 * .pi)
        guard angle != 0, abs(angle - level) < .pi / 360 else { return }
        // Accumulate the gesture normally, then straighten small incidental tilts when it settles.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window != nil, self.session.viewport.rotation == angle else { return }
                var settled = self.session.viewport
                settled.rotate(to: 0, anchor: anchor, viewSize: self.bounds.size)
                self.applyViewport(settled)
            }
        }
        rotationSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Theme.dur1, execute: work)
    }

    override public func smartMagnify(with e: NSEvent) {
        // Two-finger double tap toggles between fit and 100%.
        let anchor = convert(e.locationInWindow, from: nil)
        if abs(session.viewSummary.zoom - 1) < 0.001 {
            session.fitOnScreen()
        } else {
            session.setDisplayZoom(1, anchor: anchor)
        }
    }

    override public func scrollWheel(with e: NSEvent) {
        let signpost = PerfSignpost.input.beginInterval("scrollWheel", id: PerfSignpost.input.makeSignpostID())
        defer { PerfSignpost.input.endInterval("scrollWheel", signpost) }
        let anchor = convert(e.locationInWindow, from: nil)
        var v = session.viewport
        if e.modifierFlags.contains(.option) || e.modifierFlags.contains(.command) {
            let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 8
            v.zoom(to: v.zoom * pow(1.01, Double(dy)), anchor: anchor, viewSize: bounds.size)
        } else {
            let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
            var d = CGPoint(x: e.scrollingDeltaX * k, y: e.scrollingDeltaY * k)
            // Shift + mouse wheel scrolls sideways.
            if !e.hasPreciseScrollingDeltas, e.modifierFlags.contains(.shift), d.x == 0 { d = CGPoint(x: d.y, y: 0) }
            v.pan(by: d)
        }
        applyViewport(v, timestamp: e.timestamp)
        if let p = pointer { publishPointer(p) }
    }

    private func zoomStep(up: Bool, at anchor: CGPoint) {
        session.stepZoom(up: up, anchor: anchor)
    }

    // MARK: Keys

    /// Keys the router didn't use (e.g. a letter with no tool) end here quietly instead of beeping.
    override public func keyDown(with event: NSEvent) {}

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
            // Local monitors run on the main thread.
            guard let self, e.window === self.window else { return e }
            if DockTabDrag.takesEscape, e.keyCode == KeyCode.escape { return e }
            return self.handleKey(e) ? nil : e
        }
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
    }

    /// True when a text field (or the inline type editor) should receive typing instead of shortcuts.
    private var textInputHasFocus: Bool {
        if session.textEditingLayerID != nil { return true }
        guard let r = window?.firstResponder else { return false }
        if r is NSText { return true }
        if let v = r as? NSView, v !== self, v is NSTextInputClient { return true }
        return false
    }

    /// The canvas, or nothing in particular, has keyboard focus (not a panel control).
    private var canvasHasFocus: Bool {
        guard let w = window else { return false }
        #if DEBUG
        if Self.selfTestIgnoresKeyWindow { return true }
        #endif
        let r = w.firstResponder
        return r === self || r === w || r == nil
    }

    #if DEBUG
    /// Self-test only: route keys even when another app holds focus.
    static var selfTestIgnoresKeyWindow = false
    #endif

    private func endSpacePan() {
        guard spaceHeld else { return }
        spaceHeld = false
        panAnchor = nil
        mouseIsDown = false
    }

    func handleKey(_ e: NSEvent) -> Bool {
        let signpost = PerfSignpost.input.beginInterval("key", id: PerfSignpost.input.makeSignpostID())
        defer { PerfSignpost.input.endInterval("key", signpost) }
        // A canvas that took the press owns its release even if focus or modifiers changed.
        if e.type == .keyUp, e.keyCode == KeyCode.space, spaceHeld {
            endSpacePan()
            refreshOverlay()
            updateCursor()
            return true
        }
        if session.canvasPicker?.takesKey(e) == true { return true }
        var isKey = window?.isKeyWindow == true
        #if DEBUG
        if Self.selfTestIgnoresKeyWindow { isKey = true }
        #endif
        guard isKey, window?.attachedSheet == nil else { return false }
        if e.type == .flagsChanged {
            guard session.canvasPicker == nil else { return false }
            updateTemporaryTool(e.modifierFlags)
            effectiveTool.modifiersChanged(Self.modifiers(e.modifierFlags), session)
            updateCursor()
            refreshOverlay()
            return false
        }
        if textInputHasFocus { return false }
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if e.keyCode == KeyCode.space, !flags.contains(.control) {
            guard canvasHasFocus || pointerIsOverCanvas else { return false }
            if e.type == .keyDown, !spaceHeld, !mouseIsDown {
                spaceHeld = true
                refreshOverlay(); updateCursor()
            }
            return true
        }
        // Other ⌘ / ⌃ combinations belong to the menus.
        guard e.type == .keyDown, !flags.contains(.command), !flags.contains(.control) else { return false }
        let mods = Self.modifiers(flags)
        let tool = session.activeTool

        // Keys the tool sees first: Return, Escape, Delete, arrows (canvas focus only, so panels keep their keys).
        if let key = specialKey(e) {
            guard canvasHasFocus else { return false }
            if key == .escape,
               SelectionTools.cancelObjectAnalysis(in: session) || SelectionTools.cancelMatch(in: session)
                || ContentAwareTools.cancelFill(in: session)
                || session.cancelRunningConversion() { return true }
            if key == .tab {
                if mods.contains(.shift) { session.dockHidden.toggle() } else { session.panelsHidden.toggle() }
                return true
            }
            // Holding ⌥ with a paint tool samples through the Eyedropper, which holds the swatches from before the press.
            if key == .escape, let dragTool, dragTool.id == .eyedropper, dragTool.keyDown(key, modifiers: mods, session) {
                refreshOverlay()
                updateCursor()
                return true
            }
            let input = session.document.inkFormat.map { CanvasGestureInput(tool: tool.id, format: $0, context: session) }
            return applyCanvasKey(key, mods, tool, input: input)
        }

        guard let chars = e.charactersIgnoringModifiers?.lowercased(), let ch = chars.first else { return false }
        if tool.hasPendingState, tool.keyDown(.character(String(ch)), modifiers: mods, session) { return true }

        switch e.keyCode {
        case KeyCode.leftBracket:
            flags.contains(.shift) ? session.stepBrushHardness(up: false) : session.stepBrushSize(up: false); return true
        case KeyCode.rightBracket:
            flags.contains(.shift) ? session.stepBrushHardness(up: true) : session.stepBrushSize(up: true); return true
        default: break
        }
        if let digit = KeyCode.digit(e.keyCode), !flags.contains(.option) {
            quickOpacity(digit, flow: flags.contains(.shift), time: ProcessInfo.processInfo.systemUptime)
            return true
        }
        switch ch {
        case "x" where !flags.contains(.shift): session.swapPaintColors(); return true
        case "d" where !flags.contains(.shift): session.resetPaintColors(); return true
        default: break
        }
        if selectToolForShortcut(ch, cycle: flags.contains(.shift)) { return true }
        return false
    }

    private func applyCanvasKey(_ key: ToolKey, _ modifiers: ToolModifiers, _ tool: any Tool, input: CanvasGestureInput?) -> Bool {
        if let input {
            guard input.isValid(in: session.document) else { return false }
        }
        if tool.keyDown(key, modifiers: modifiers, input: input, session) {
            refreshOverlay()
            updateCursor()
            return true
        }
        switch key {
        case .escape where tool.hasPendingState: tool.cancelPending(session); return true
        case .return where tool.hasPendingState: session.endPendingToolEdits(); return true
        case .delete: return session.deleteSelectedPixelsIfPossible()
        default: return false
        }
    }

    private var pointerIsOverCanvas: Bool {
        guard let w = window else { return false }
        return isCanvasHit(w.mouseLocationOutsideOfEventStream)
    }

    private func specialKey(_ e: NSEvent) -> ToolKey? {
        switch e.keyCode {
        case KeyCode.return, KeyCode.enter: .return
        case KeyCode.escape: .escape
        case KeyCode.delete, KeyCode.forwardDelete: .delete
        case KeyCode.tab: .tab
        case KeyCode.left: .left
        case KeyCode.right: .right
        case KeyCode.up: .up
        case KeyCode.down: .down
        default: nil
        }
    }

    private func selectToolForShortcut(_ ch: Character, cycle: Bool) -> Bool {
        session.selectTool(forShortcut: ch, cycle: cycle)
    }

    /// 1 = 10% … 0 = 100%; two digits typed quickly set an exact value (4, 5 → 45%). Shift sets flow.
    private func quickOpacity(_ digit: Int, flow: Bool, time: TimeInterval) {
        var value = digit == 0 ? 1.0 : Double(digit) / 10
        if let last = lastDigit, time - last.time < 0.6 {
            value = Double(last.value * 10 + digit) / 100
            if last.value == 0 && digit == 0 { value = 1 }
            lastDigit = nil
        } else {
            lastDigit = (digit, time)
        }
        session.setQuickOpacity(max(value, 0.01), flow: flow)
    }

    /// ⌥ with a painting tool samples color (Eyedropper) until released.
    private func updateTemporaryTool(_ flags: NSEvent.ModifierFlags) {
        guard !mouseIsDown else { return }
        let painting: Set<ToolID> = [.brush, .pencil, .colorReplacement, .backgroundEraser, .paintBucket, .gradient]
        let want: ToolID? = flags.contains(.option) && !flags.contains(.command) && painting.contains(session.activeToolID) ? .eyedropper : nil
        if want != temporaryTool {
            temporaryTool = want
            refreshOverlay()
            updateCursor()
        }
    }

    // MARK: Inline text editing

    private func syncTextEditor() {
        let id = session.textEditingLayerID
        if let editor = textEditor, editor.layerID != id {
            textEditor = nil
            editor.end(commit: true)
        }
        if let id, textEditor == nil {
            textEditor = InlineTextEditorController(session: session, layerID: id, hostView: self)
            textEditor?.updateLayout()
        }
    }

    /// A press anywhere in the window before it reaches the view under it. A press outside the text field being
    /// edited (a layer rename, a panel or options-bar field) commits that field, because AppKit only ends field
    /// editing when another view takes focus, and empty dock space, rows and buttons don't. Pressing the dock,
    /// the tool palette or the status bar also commits the open type edit first, so the press then acts on the
    /// committed document (a layer row selects its layer after the text is committed). See `TextEditingClicks`.
    func pressInWindow(_ event: NSEvent) {
        guard let w = window, event.window === w else { return }
        TextEditingClicks.endFieldEditing(outside: event.locationInWindow, in: w, restingFocus: textEditor?.view ?? self)
        guard textEditor != nil,
              TextEditingClicks.endsEditing(at: event.locationInWindow, in: w, canvasArea: container ?? self) else { return }
        endTextEditing(commit: true)
    }

    /// Ends inline editing now (menu commands that change the layer first close the editor).
    func endTextEditing(commit: Bool) {
        guard let editor = textEditor else { return }
        textEditor = nil
        editor.end(commit: commit)
        if session.textEditingLayerID != nil { session.textEditingLayerID = nil }
    }

    // MARK: Drag and drop (image file → new layer)

    private func imageURLs(_ info: any NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { url in
            guard let t = UTType(filenameExtension: url.pathExtension) else { return false }
            return t.conforms(to: .image) || t.conforms(to: DocumentIO.chromaType)
        }
    }

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !imageURLs(sender).isEmpty else { return [] }
        // No drop follows a refusal, so this is where the person learns why.
        if let reason = session.availability.placeImages { session.showMessage(reason); return [] }
        return .copy
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = imageURLs(sender)
        guard !urls.isEmpty else { return false }
        if let reason = session.availability.placeImages { session.showMessage(reason); return false }
        let p = convert(sender.draggingLocation, from: nil)
        let docPoint = session.viewport.viewToDocument(p, viewSize: bounds.size)
        session.placeImages(at: urls, centeredAt: docPoint)
        return true
    }
}

/// Virtual key codes used by the canvas (layout-independent physical keys).
enum KeyCode {
    static let space: UInt16 = 49
    static let tab: UInt16 = 48
    static let `return`: UInt16 = 36
    static let enter: UInt16 = 76
    static let escape: UInt16 = 53
    static let delete: UInt16 = 51
    static let forwardDelete: UInt16 = 117
    static let left: UInt16 = 123
    static let right: UInt16 = 124
    static let down: UInt16 = 125
    static let up: UInt16 = 126
    static let leftBracket: UInt16 = 33
    static let rightBracket: UInt16 = 30
    private static let digits: [UInt16: Int] = [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9]
    static func digit(_ code: UInt16) -> Int? { digits[code] }
}

/// Custom cursors built from SF Symbols with a light halo so they read on any pixels.
@MainActor
enum CanvasCursors {
    static let blank = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    static let eyedropper = symbolCursor("eyedropper", hotSpot: CGPoint(x: 2, y: 18))
    static let zoomIn = symbolCursor("plus.magnifyingglass", hotSpot: CGPoint(x: 8, y: 8))
    static let zoomOut = symbolCursor("minus.magnifyingglass", hotSpot: CGPoint(x: 8, y: 8))

    static let rotate = symbolCursor("rotate.right", hotSpot: CGPoint(x: 10, y: 10))
    static let resizeHorizontal = NSCursor.frameResize(position: .right, directions: .all)
    static let resizeVertical = NSCursor.frameResize(position: .bottom, directions: .all)
    static let resizeDownRight = NSCursor.frameResize(position: .bottomRight, directions: .all)
    static let resizeUpRight = NSCursor.frameResize(position: .topRight, directions: .all)

    static let pen = symbolCursor("pencil.tip", hotSpot: CGPoint(x: 5, y: 15))
    static let penAdd = symbolCursor("pencil.tip.crop.circle.badge.plus", hotSpot: CGPoint(x: 5, y: 15))
    static let penDelete = symbolCursor("pencil.tip.crop.circle.badge.minus", hotSpot: CGPoint(x: 5, y: 15))
    static let penClose = symbolCursor("pencil.tip.crop.circle", hotSpot: CGPoint(x: 5, y: 15))
    static let convertPoint = symbolCursor("angle", hotSpot: CGPoint(x: 3, y: 13))
    static let directSelection = symbolCursor("cursorarrow", hotSpot: CGPoint(x: 5, y: 3))

    private static func symbolCursor(_ name: String, hotSpot: CGPoint) -> NSCursor {
        let size = NSSize(width: 20, height: 20)
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return .crosshair
        }
        let image = NSImage(size: size, flipped: false) { rect in
            func tinted(_ color: NSColor) -> NSImage {
                let img = NSImage(size: symbol.size, flipped: false) { r in
                    symbol.draw(in: r)
                    color.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                return img
            }
            let s = symbol.size
            let origin = CGPoint(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2)
            let halo = tinted(.white)
            for dx in [-1.0, 0, 1] { for dy in [-1.0, 0, 1] where dx != 0 || dy != 0 {
                halo.draw(at: CGPoint(x: origin.x + dx, y: origin.y + dy), from: .zero, operation: .sourceOver, fraction: 1)
            } }
            tinted(.black).draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        return NSCursor(image: image, hotSpot: hotSpot)
    }
}
