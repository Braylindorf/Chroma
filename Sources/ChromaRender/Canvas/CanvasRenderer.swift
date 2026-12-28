import AppKit
import ChromaCore
import MetalKit
import OSLog
import QuartzCore
import Synchronization

/// Draws a document into an MTKView using the supplied viewport. Input handling belongs to the view.
@MainActor
public final class CanvasRenderer: NSObject, MTKViewDelegate {
    public let compositor: Compositor
    public weak private(set) var view: MTKView?

    /// What to draw. Setting it schedules a redraw.
    public var document: Document? {
        get { currentDocument }
        set {
            replaceDocument(newValue)
            pendingPaint = nil
            requestRedraw()
        }
    }
    private var currentDocument: Document?
    private var requestsExtendedRange = false
    private(set) var exposureGain: Float = 1

    /// Sets an image-only gain in stops for a Float32 canvas.
    package func setExposure(_ stops: Double) {
        guard requestsExtendedRange, stops.isFinite else { return }
        let gain = exp2(Float(clamp(stops, -10, 10)))
        guard gain != exposureGain else { return }
        exposureGain = gain
        requestRedraw()
    }
    /// Document → view mapping in view points.
    public var viewport = Viewport() {
        didSet {
            guard viewport != oldValue else { return }
            resetPaintBuffers()
            viewportInput = nil
            lastViewportChange = CACurrentMediaTime()
            updateTarget(drawableSize: view?.drawableSize)
            requestRedraw()
        }
    }
    /// Selection to outline with animated marching ants (nil = none).
    public var selection: Selection? {
        didSet {
            guard oldValue?.revision != selection?.revision else { return }
            resetPaintBuffers()
            invalidatePreparation()
            if selection?.isEmpty != false {
                ants?.hide()
                antsFrame = nil
                antsGeometry = nil
                antsNeedsPresentation = false
            }
            updateAnimationState()
            requestRedraw()
        }
    }
    /// Draws a one-device-pixel grid between document pixels at zoom ≥ 800%.
    public var showsPixelGrid = true { didSet { requestRedraw() } }
    /// Color around the canvas (straight RGBA, display space).
    public var pasteboardColor = RGBA(white: 0.16) { didSet { requestRedraw() } }
    /// Called after each frame is committed (for FPS meters / tests).
    public var onFrameRendered: (() -> Void)?

    /// Display time (zero if dropped), productive input and viewport change, on the uptime clock.
    /// Only installed while the HUD or responsiveness probe is measuring this canvas.
    package var onPresentationResult: (@MainActor @Sendable (Double, Double?, Double) -> Void)?
    private var viewportInput: Double?
    private var pendingPaint: Double?
    private var preparedPaint: Double?
    private var lastPaintInput = -Double.infinity

    /// Called once the drawable containing this sample reaches the display.
    public var onTransformPresented: ((TransformPreview) -> Void)?
    /// Called once, when the next drawable this renderer submits reaches the display. A dropped
    /// drawable never calls it, so a host that waits on it needs its own fallback.
    public var onNextPresent: (@MainActor @Sendable () -> Void)?
    /// The editor's canvas controls palette, supplied by the host view.
    public var transformStyle: CanvasTransformStyle?
    /// The latest sample can replace earlier input while a frame is in flight.
    public var transformPreview: TransformPreview? {
        didSet {
            guard oldValue?.revision != transformPreview?.revision else { return }
            resetPaintBuffers()
            invalidatePreparation()
            requestRedraw()
        }
    }
    private var presentedTransformRevision: UInt64 = 0

    private let worker: CanvasPreparation
    private let workQueue = DispatchQueue(label: "Chroma canvas preparation", qos: .userInteractive)
    private let presentation = CanvasPresentation()
    // Opt-in until frame pacing and power have been checked on more displays.
    var overlapsPaint = ProcessInfo.processInfo.environment["CHROMA_PAINT_OVERLAP"] == "1"
    private lazy var acquisitionQueue = DispatchQueue(label: "Chroma paint drawable", qos: .userInteractive)
    private var paintWasQueued = false
    private var lastPaintPreparation: CFTimeInterval = 0
    private var waitingBuffer: CanvasPaintBuffer?
    private var paintBuffer: CanvasPaintBuffer?
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var prepared = PreparedCanvas()
    private var frame: CanvasFrame? { prepared.frame }
    private var presentedViewport: Viewport?
    private var target: CanvasTarget?
    private var frameReady = false
    private var liveEdit: (viewport: Viewport, target: CanvasTarget?)?
    private var pendingDirty: IntRect?
    private var hasPendingDirty = false
    private var needsPreparation = false
    private var preparationScheduled = false
    private var needsPresentation = false
    private(set) var preparing = false
    private var submitting = false
    private var presenting = false
    private var ants: CanvasAntsOverlay?
    var antsLayer: CALayer? { ants?.layer }
    private var antsGeometry: CanvasAntsGeometry?
    private var antsDrawableSize: IntSize = .zero
    private var antsFrame: CanvasFrame?
    private var antsNeedsPresentation = false
    private var presentationLink: CADisplayLink?
    private var antsTimer: Timer?
    private var antsPhaseOrigin = 0.0
    private var visible = false
    private struct Visibility: Equatable {
        var active = false
        var generation: UInt64 = 0
    }
    nonisolated private let preparationVisible = Mutex(Visibility())
    private var reducedQuality = false
    private var lastViewportChange = -Double.infinity
    private var settlingViewport = false
    private let gpuTiming = CanvasGPUTiming()

    /// Samples GPU command durations for the Performance HUD.
    public var tracksGPUTime = false
    /// Latest completed command-buffer durations, in milliseconds.
    public var canvasGPUMilliseconds: Double? { gpuTiming.canvasMilliseconds }
    public var refinementGPUMilliseconds: Double? { gpuTiming.refinementMilliseconds }
    nonisolated private static let logger = Logger(subsystem: "Chroma", category: "Canvas")
    nonisolated private static let overlaySignposts = OSSignposter(subsystem: "com.bsuite.chroma", category: "overlay")

    public init(view: MTKView, compositor: Compositor = Compositor()) {
        self.compositor = compositor
        self.view = view
        worker = CanvasPreparation(compositor: compositor)
        super.init()
        view.device = compositor.context.device
        view.colorPixelFormat = .rgba16Float
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.isPaused = true
        view.delegate = self
        if let layer = view.layer as? CAMetalLayer {
            // Keep one back buffer. A third queued image can put the pen another refresh behind.
            layer.maximumDrawableCount = 2
            layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            layer.wantsExtendedDynamicRangeContent = false
            ants = CanvasAntsOverlay(device: compositor.context.device, parent: layer)
            if let space = layer.colorspace { ants?.setColorSpace(space) }
        }
        updatePowerPolicy()
        for name in [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(powerStateChanged), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        memoryPressure = Self.makeMemoryPressureSource(purging: compositor, on: workQueue)
    }

    /// Purges the compositor's caches on the preparation queue, which owns them. Built outside the main
    /// actor: a handler closure formed in `init` would inherit main-actor isolation and trap when the
    /// source fires on `queue`.
    nonisolated private static func makeMemoryPressureSource(
        purging compositor: Compositor, on queue: DispatchQueue
    ) -> DispatchSourceMemoryPressure {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        source.setEventHandler { [weak compositor] in
            guard let compositor else { return }
            compositor.purgeCaches()
            compositor.context.layerTextures.removeAll()
            compositor.context.displayOverview.purge()
            compositor.context.metal4Frames?.purgeIdleSlots()
        }
        source.resume()
        return source
    }

    isolated deinit {
        presentationLink?.invalidate()
        antsTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// Suspends presentation, refinement and selection animation while the view is covered or detached.
    public func setWindowVisible(_ visible: Bool) {
        guard self.visible != visible else { return }
        self.visible = visible
        preparationVisible.withLock {
            $0.active = visible
            $0.generation &+= 1
        }
        updateExtendedRangeRequest()
        if visible {
            updateTarget(drawableSize: view?.drawableSize)
            requestRedraw()
        } else {
            presentationLink?.invalidate()
            presentationLink = nil
            resetPaintBuffers()
            viewportInput = nil
            preparedPaint = nil
            pendingPaint = nil
            lastPaintInput = -Double.infinity
            ants?.hide()
            antsFrame = nil
            antsGeometry = nil
            antsNeedsPresentation = false
        }
        updateAnimationState()
    }

    /// Supplies the document snapshot and damage from the same edit in one update.
    public func updateDocument(_ document: Document, dirty: IntRect?) {
        updateDocument(document, dirty: dirty, paintTimestamp: nil)
    }

    package func updateDocument(_ document: Document, dirty: IntRect?, paintTimestamp: Double?) {
        replaceDocument(document)
        pendingPaint = paintTimestamp
        invalidate(dirty)
    }

    package func updateViewport(_ next: Viewport, timestamp: Double?) {
        guard next != viewport else { return }
        let wasIdle = CACurrentMediaTime() - lastViewportChange >= Self.settleDelay
        viewport = next
        viewportInput = timestamp
        // Reproject the first pan or zoom step from the existing texture. Continued motion
        // stays display-paced, including any refinement needed for the new zoom level.
        if wasIdle, !preparing, !hasPendingDirty, frame != nil, let view { draw(in: view) }
    }

    private func replaceDocument(_ document: Document?) {
        let previous = currentDocument
        currentDocument = document
        let extended = document?.pixelFormat == .rgba32f && document?.colorMode != .cmyk
        let rangeChanged = requestsExtendedRange != extended
        requestsExtendedRange = extended
        invalidatePreparation()
        if previous?.bounds != document?.bounds { updateTarget(drawableSize: view?.drawableSize) }
        if rangeChanged || Self.changesDisplayEncoding(from: previous, to: document) {
            // A queued frame belongs to the previous display encoding.
            resetPaintBuffers()
            preparationVisible.withLock { $0.generation &+= 1 }
            prepared = PreparedCanvas()
            frameReady = false
            preparedPaint = nil
            antsFrame = nil
            liveEdit = nil
        }
        if rangeChanged || previous?.colorProfile.digest != document?.colorProfile.digest || previous?.colorMode != document?.colorMode {
            let standard = document?.presentationColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
            let extended = document.flatMap(CanvasExtendedProfile.init)
            (view?.layer as? CAMetalLayer)?.colorspace = extended?.colorSpace ?? standard
            ants?.setColorSpace(standard)
        }
        if rangeChanged { updateExtendedRangeRequest() }
    }

    /// Whether a frame made for `previous` would show the same samples in the wrong colors. An ink document's frames
    /// are proofed through its press profile.
    static func changesDisplayEncoding(from previous: Document?, to document: Document?) -> Bool {
        (previous?.colorMode == .cmyk) != (document?.colorMode == .cmyk)
            || previous?.colorProfile.digest != document?.colorProfile.digest
            || previous?.cmykProfile?.digest != document?.cmykProfile?.digest
    }

    private func updateExtendedRangeRequest() {
        (view?.layer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent = visible && requestsExtendedRange
    }

    /// Marks a document-space region as changed. Nil requests a complete recomposite.
    public func invalidate(_ rect: IntRect?) {
        if hasPendingDirty {
            if let rect, let pendingDirty { self.pendingDirty = pendingDirty.union(rect) }
            else { pendingDirty = nil }
        } else {
            pendingDirty = rect
            hasPendingDirty = true
        }
        invalidatePreparation()
        let startsAfterPause = pendingPaint.map { $0 > 0 && $0 - lastPaintInput >= Self.settleDelay } ?? false
        if let pendingPaint { lastPaintInput = pendingPaint }
        if pendingPaint != nil || smallEdit(pendingDirty), presentedViewport == viewport, !frameReady, !settlingViewport {
            // The preparation callback can draw this revision as soon as its pixels are ready.
            // Leave the display link asleep while the worker is catching up with dabs.
            schedulePreparation(startPaintNow: startsAfterPause)
        } else {
            requestRedraw()
        }
    }

    /// The document color space used to tag the drawable.
    public func setColorSpace(_ space: CGColorSpace) {
        resetPaintBuffers()
        (view?.layer as? CAMetalLayer)?.colorspace = space
        ants?.setColorSpace(space)
        requestRedraw()
    }

    private func requestRedraw() {
        needsPresentation = true
        guard visible else { return }
        schedulePreparation()
        if presentationLink == nil, let view {
            let target = CanvasDisplayLinkTarget { [weak self] _ in self?.presentationTick() }
            let link = view.displayLink(target: target, selector: #selector(CanvasDisplayLinkTarget.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            presentationLink = link
        }
        presentationLink?.isPaused = false
    }

    private func presentationTick() {
        guard let view, visible else { return }
        guard view.bounds.width > 1, view.bounds.height > 1,
              view.drawableSize.width > 0, view.drawableSize.height > 0 else {
            presentationLink?.isPaused = true
            return
        }
        if settlingViewport, CACurrentMediaTime() - lastViewportChange >= Self.settleDelay {
            updateTarget(drawableSize: view.drawableSize)
            schedulePreparation()
        }
        let canReuse = !preparing && !needsPreparation || presentedViewport != viewport
        if !presenting, frameReady || (needsPresentation && frame != nil && canReuse) {
            draw(in: view)
        } else if antsNeedsPresentation, !presenting {
            drawAnts()
        }
        // Waiting for the worker or a GPU completion takes no display-link wakeups.
        if !settlingViewport, !frameReady, !antsNeedsPresentation,
           !needsPresentation || presenting || preparing {
            presentationLink?.isPaused = true
        }
    }

    /// Changed input gets its own retry even if it arrives between refinement slices.
    private func invalidatePreparation() {
        needsPreparation = true
        prepared.resetRetry()
    }

    private func resetPaintBuffers() {
        paintWasQueued = false
        lastPaintPreparation = 0
        waitingBuffer = nil
        paintBuffer = nil
    }

    private func schedulePreparation(startPaintNow: Bool = false, afterPaint: Bool = false) {
        guard visible, needsPreparation, !submitting, !preparing, !frameReady, !preparationScheduled else { return }
        if let buffer = waitingBuffer {
            // Either a newer edit or the drawable arrived first. Snapshot once, with
            // all damage accumulated since the last frame, including a possible lift.
            waitingBuffer = nil
            if let view, view.bounds.width > 1, view.bounds.height > 1 {
                // Keep this on the main actor through preparation and any outstanding
                // GPU completion so a resize or a pan can discard it immediately.
                paintBuffer = buffer
                prepareFrame(pixelFormat: view.colorPixelFormat)
            }
            return
        }
        // A fresh edit still needs time to render. Use the previous preparation as
        // the minimum age for coalescing, without a timer or a fixed refresh rate.
        if afterPaint, paintWasQueued, let input = pendingPaint, input > 0, smallEdit(pendingDirty),
           CACurrentMediaTime() - input >= lastPaintPreparation,
           !settlingViewport, !reducedQuality, frame?.isFinal == true, presentedViewport == viewport,
           selection == nil, transformPreview == nil, let view, view.bounds.width > 1, view.bounds.height > 1,
           let layer = view.layer as? CAMetalLayer {
            // Only overlap after two consecutive paint submissions left another edit
            // queued. Never reserve a drawable speculatively between strokes.
            waitingBuffer = CanvasPaintBuffer(queue: acquisitionQueue, surface: CanvasDrawableSurface(layer: layer)) {
                [weak self] buffer in
                guard let self, self.waitingBuffer === buffer else { return }
                self.schedulePreparation()
            }
            return
        }
        // Start the first paint after a pause while the main actor finishes the
        // pointer event or commit. Continuous strokes keep coalescing as usual.
        if startPaintNow, let view, view.bounds.width > 1, view.bounds.height > 1 {
            prepareFrame(pixelFormat: view.colorPixelFormat)
            return
        }
        preparationScheduled = true
        // Coalesce document, selection and dirty-rect setters from the same input event.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.preparationScheduled = false
            guard self.visible, self.needsPreparation, !self.submitting, !self.preparing, !self.frameReady,
                  let view = self.view, view.bounds.width > 1, view.bounds.height > 1 else { return }
            self.prepareFrame(pixelFormat: view.colorPixelFormat)
        }
    }

    @objc nonisolated private func accessibilityChanged() {
        Task { @MainActor [weak self] in
            self?.updateAnimationState()
            self?.requestRedraw()
        }
    }

    @objc nonisolated private func powerStateChanged() {
        Task { @MainActor [weak self] in self?.updatePowerPolicy() }
    }

    private static let settleDelay = 0.1

    private func updatePowerPolicy() {
        let info = ProcessInfo.processInfo
        let override = info.environment["CHROMA_CANVAS_REDUCED_QUALITY"]
        let reduced = override.map { $0 == "1" }
            ?? (info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical)
        guard reduced != reducedQuality else { return }
        resetPaintBuffers()
        reducedQuality = reduced
        updateTarget(drawableSize: view?.drawableSize)
        updateAnimationState()
        requestRedraw()
    }

    private var antsInterval: TimeInterval { reducedQuality ? 1.0 / 6 : 1.0 / 12 }

    private var antsPhase: Double {
        guard let antsTimer else { return 0 }
        return floor((CACurrentMediaTime() - antsPhaseOrigin) / antsTimer.timeInterval)
    }

    private func updateAnimationState() {
        let animate = visible && antsGeometry != nil && selection?.isEmpty == false
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animate {
            antsTimer?.invalidate()
            antsTimer = nil
            return
        }
        let interval = antsInterval
        guard antsTimer?.timeInterval != interval else { return }
        antsTimer?.invalidate()
        // Selection can sample at its own cadence even when the display link delivers
        // at 60 Hz. The half-step centers ordinary timer jitter within a dash phase.
        antsPhaseOrigin = CACurrentMediaTime() - interval * 0.5
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.drawAnts() }
        }
        timer.tolerance = interval * 0.125
        RunLoop.main.add(timer, forMode: .common)
        antsTimer = timer
    }

    private func drawAnts() {
        guard visible, !presenting, let view else { return }
        guard let draw = prepareAnts(viewSize: view.bounds.size, viewport: presentedViewport ?? viewport) else { return }
        let context = compositor.context
        let visibility = preparationVisible.withLock { $0 }
        workQueue.async { [weak self] in
            let signpost = Self.overlaySignposts.beginInterval("Marching Ants")
            defer { Self.overlaySignposts.endInterval("Marching Ants", signpost) }
            guard self?.preparationVisible.withLock({ $0 == visibility }) == true,
                  let command = try? context.makeFrameCommand(label: "Chroma ants overlay"), draw.encode(on: command) == .encoded,
                  self?.preparationVisible.withLock({ $0 == visibility }) == true else {
                self?.finishStandaloneAnts(draw, didRender: false)
                return
            }
            command.commit { [weak self] completion in
                self?.finishStandaloneAnts(draw, didRender: completion.error == nil)
            }
        }
    }

    nonisolated private func finishStandaloneAnts(_ draw: CanvasAntsDraw, didRender: Bool) {
        if draw.revealsLayer {
            Task { @MainActor in self.finishAnts(draw, didRender: didRender) }
        } else {
            draw.feedback.complete(didRender: didRender)
        }
    }

    private func prepareAnts(viewSize: CGSize, viewport: Viewport) -> CanvasAntsDraw? {
        guard let ants, let frame = antsFrame, let geometry = antsGeometry else {
            antsNeedsPresentation = false
            ants?.hide()
            return nil
        }
        switch ants.prepare(frame: frame, geometry: geometry, viewport: viewport, viewSize: viewSize,
                            drawableSize: antsDrawableSize, phase: antsPhase) {
        case .unchanged: antsNeedsPresentation = false
        case .busy: antsNeedsPresentation = true
        case .draw(let draw):
            antsNeedsPresentation = false
            return draw
        }
        return nil
    }

    private func finishAnts(_ draw: CanvasAntsDraw, didRender: Bool) {
        ants?.complete(draw, didRender: didRender)
        if visible, antsGeometry != nil, !didRender { antsNeedsPresentation = true }
        if antsNeedsPresentation { presentationLink?.isPaused = false }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        resetPaintBuffers()
        // The worker acquires drawables from the layer directly and never calls `MTKView.draw()`, which is
        // what normally resizes the layer. Without this, every frame after a resize is rejected for its size.
        if size.width > 0, size.height > 0,
           let layer = view.layer as? CAMetalLayer, layer.drawableSize != size {
            layer.drawableSize = size
        }
        updateTarget(drawableSize: size)
        requestRedraw()
    }

    private func updateTarget(drawableSize: CGSize?) {
        settlingViewport = reducedQuality && CACurrentMediaTime() - lastViewportChange < Self.settleDelay
        let next = document.flatMap { document in
            view.map {
                let target = CanvasTarget.covering(document.bounds, viewport: viewport, viewSize: $0.bounds.size,
                                                   drawableSize: drawableSize ?? $0.drawableSize)
                return settlingViewport ? target.coarser : target
            }
        }
        if next != target {
            resetPaintBuffers()
            target = next
            invalidatePreparation()
        }
    }

    public func draw(in view: MTKView) {
        guard visible, !presenting, !submitting else { return }
        if needsPreparation && !frameReady {
            schedulePreparation()
        }
        let canReuse = !preparing && !needsPreparation || presentedViewport != viewport
        guard frameReady || (needsPresentation && frame != nil && canReuse) else { return }
        if let sample = frame?.transform, transformPreview?.source.id != sample.source.id {
            resetPaintBuffers()
            frameReady = false
            needsPreparation = true
            schedulePreparation()
            return
        }

        guard let layer = view.layer as? CAMetalLayer else { return }
        let viewSize = view.bounds.size
        let size = IntSize(width: Int(view.drawableSize.width), height: Int(view.drawableSize.height))
        guard size.width > 0, size.height > 0 else { return }
        antsDrawableSize = size
        antsGeometry = selection?.isEmpty == false ? frame?.edges.flatMap {
            CanvasAntsGeometry(edges: $0, viewport: viewport, viewSize: viewSize, drawableSize: size)
        } : nil
        antsFrame = antsGeometry == nil ? nil : frame
        updateAnimationState()
        let ants = prepareAnts(viewSize: viewSize, viewport: viewport)
        let draw = CanvasDraw(surface: CanvasDrawableSurface(layer: layer), paintBuffer: paintBuffer,
                              frame: frame, viewport: viewport,
                              viewSize: viewSize, drawableSize: size, pasteboard: pasteboardColor.premultiplied,
                              displaysGrid: showsPixelGrid, ants: ants, transformStyle: transformStyle,
                              exposureGain: exposureGain)
        let lastViewport = presentedViewport
        submitting = true
        presenting = true
        presentedViewport = viewport
        paintBuffer = nil
        frameReady = false
        liveEdit = nil
        needsPresentation = false
        let timings = tracksGPUTime ? gpuTiming : nil
        let context = compositor.context
        let visibility = preparationVisible.withLock { $0 }
        let firstPresent = onNextPresent
        onNextPresent = nil
        let measured = onPresentationResult
        let viewportChangedAt = lastViewportChange
        let paint = preparedPaint
        let gesture = viewportInput
        preparedPaint = nil
        viewportInput = nil
        let sample = draw.frame?.transform
        let onPresented: (@Sendable (Double) -> Void)?
        if sample != nil || firstPresent != nil || measured != nil {
            onPresented = { [weak self] time in
                Task { @MainActor in
                    if time > 0 {
                        firstPresent?()
                        if let sample { self?.transformDidPresent(sample) }
                    }
                    if let measured, let self, self.preparationVisible.withLock({ $0 == visibility }) {
                        measured(time, paint ?? gesture, viewportChangedAt)
                    }
                }
            }
        } else { onPresented = nil }
        workQueue.async { [weak self, presentation] in
            let submitted = presentation.submit(draw, context: context,
                isVisible: { self?.preparationVisible.withLock({ $0 == visibility }) == true },
                onPresented: onPresented
            ) { [weak self] completion, antsEncoded in
                timings?.recordCanvas(completion)
                if let error = completion.error {
                    Self.logger.error("Canvas draw failed: \(error, privacy: .public)")
                }
                Task { @MainActor in
                    guard let self else { return }
                    if let ants { self.finishAnts(ants, didRender: antsEncoded && completion.error == nil) }
                    self.presenting = false
                    self.presentLiveEdit()
                    if self.needsPresentation || self.antsNeedsPresentation { self.presentationLink?.isPaused = false }
                }
            }
            Task { @MainActor in
                guard let self else { return }
                self.submitting = false
                if submitted {
                    self.onFrameRendered?()
                    let queued = self.overlapsPaint && paint != nil && self.pendingPaint != nil
                    self.schedulePreparation(afterPaint: queued)
                    self.paintWasQueued = queued
                } else {
                    self.resetPaintBuffers()
                    if let ants { self.finishAnts(ants, didRender: false) }
                    if self.onNextPresent == nil { self.onNextPresent = firstPresent }
                    self.presenting = false
                    self.presentedViewport = lastViewport
                    if self.preparationVisible.withLock({ $0 == visibility }) {
                        self.frameReady = true
                        self.preparedPaint = paint
                        if self.viewport == draw.viewport, self.viewportInput == nil { self.viewportInput = gesture }
                    }
                    self.requestRedraw()
                }
            }
        }
    }

    private func transformDidPresent(_ sample: TransformPreview) {
        guard transformPreview?.source.id == sample.source.id,
              sample.revision > presentedTransformRevision else { return }
        presentedTransformRevision = sample.revision
        onTransformPresented?(sample)
    }

    private func smallEdit(_ dirty: IntRect?) -> Bool {
        dirty.map { !$0.isEmpty && $0.area <= Tile.size * Tile.size } ?? false
    }

    private func presentLiveEdit() {
        guard visible, !presenting, frameReady, let liveEdit, let view,
              liveEdit.viewport == viewport, liveEdit.target == target, presentedViewport == viewport else { return }
        draw(in: view)
    }

    private func prepareFrame(pixelFormat: MTLPixelFormat) {
        preparing = true
        needsPreparation = false
        let document = document
        let visibility = preparationVisible.withLock { $0 }
        let dirty = hasPendingDirty ? pendingDirty ?? document?.bounds : nil
        // Large brushes also bypass the display tick. This only changes scheduling, never
        // the damage threshold used for coarse-level updates in CanvasPreparation.
        let paint = pendingPaint
        let paintStart = paint != nil && overlapsPaint ? CACurrentMediaTime() : nil
        pendingPaint = nil
        let isLiveEdit = paint != nil || smallEdit(dirty)
        let selection = selection
        let transform = transformPreview
        let target = target
        let viewport = viewport
        let viewSize = view?.bounds.size ?? .zero
        let reducedQuality = reducedQuality
        let timings = tracksGPUTime ? gpuTiming : nil
        hasPendingDirty = false
        pendingDirty = nil
        workQueue.async { [weak self, worker] in
            // Preserve the dirty region if the window becomes covered before this slice starts.
            guard self?.preparationVisible.withLock({ $0.active }) == true else {
                Task { @MainActor in
                    guard let self else { return }
                    self.preparing = false
                    if let dirty { self.invalidate(dirty) }
                    else {
                        self.needsPreparation = true
                        self.requestRedraw()
                    }
                }
                return
            }
            let result = Result {
                try worker.prepare(document, dirty: dirty, selection: selection, pixelFormat: pixelFormat,
                                   target: target, viewport: viewport, viewSize: viewSize,
                                   reducedQuality: reducedQuality, timings: timings, transform: transform)
            }
            if case .failure(let error) = result {
                Self.logger.error("Canvas preparation failed: \(String(describing: error), privacy: .public)")
            }
            Task { @MainActor in
                guard let self else { return }
                self.preparing = false
                guard self.preparationVisible.withLock({ $0 == visibility }) else {
                    self.needsPreparation = true
                    self.schedulePreparation()
                    return
                }
                guard self.prepared.accept(result, pending: self.needsPreparation) else {
                    self.resetPaintBuffers()
                    // Composite checkpoints may be gone. Rebuild the entire target on the next attempt.
                    self.hasPendingDirty = true
                    self.pendingDirty = nil
                    if self.prepared.retry { self.needsPreparation = true }
                    if !self.needsPreparation { self.needsPresentation = false }
                    self.schedulePreparation()
                    return
                }
                self.frameReady = true
                self.preparedPaint = paint
                if let paintStart { self.lastPaintPreparation = CACurrentMediaTime() - paintStart }
                if self.frame?.isFinal == false { self.needsPreparation = true }
                // A prepared dab can outlive the previous GPU submission. Keep it eligible
                // for an immediate draw when that submission's completion clears the slot.
                self.liveEdit = isLiveEdit && self.frame != nil ? (viewport, target) : nil
                self.presentLiveEdit()
                if self.frameReady { self.requestRedraw() }
            }
        }
    }
}

struct PreparedCanvas {
    private(set) var frame: CanvasFrame?
    private(set) var retry = false

    mutating func resetRetry() { retry = false }

    /// A new request already queued during preparation gets its own attempt and one retry.
    /// A successful nil frame clears the document. A failure leaves the last frame visible.
    mutating func accept(_ result: Result<CanvasFrame?, any Error>, pending: Bool = false) -> Bool {
        switch result {
        case .success(let next):
            frame = next
            // A cold restart can show another coarse frame before the same fine allocation fails.
            if pending || next?.isFinal != false { retry = false }
            return true
        case .failure:
            retry = !pending && !retry
            return false
        }
    }
}

/// NSView display links retain their Objective-C targets.
@MainActor
private final class CanvasDisplayLinkTarget: NSObject {
    let action: (CADisplayLink) -> Void

    init(_ action: @escaping (CADisplayLink) -> Void) { self.action = action }

    @objc func tick(_ link: CADisplayLink) { action(link) }
}

/// The onscreen and benchmark draw use the same shader, uniforms and draw call.
func encodeCanvasFrame(_ frame: CanvasFrame?, into pass: MTLRenderPassDescriptor, command: FrameCommand,
                       viewport: Viewport, viewSize: CGSize, drawableSize: IntSize, pasteboard: SIMD4<Float>,
                       displaysGrid: Bool, transformStyle: CanvasTransformStyle? = nil,
                       exposureGain: Float = 1) -> Bool {
    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
    defer { encoder.endEncoding() }
    if let frame {
        var uniforms = CanvasUniformsCPU(viewport: viewport, viewSize: viewSize, drawableSize: drawableSize,
            documentSize: frame.documentSize, pasteboard: pasteboard, selectionBounds: .zero,
            displaysGrid: displaysGrid, phase: 0, imageRect: frame.target.samplingRect,
            overviewRect: frame.overview?.target.samplingRect ?? .zero, linearP3: frame.displaysLinearP3,
            exposureGain: exposureGain, exposureGamma: frame.exposureGamma)
        do {
            try encoder.drawQuad(pipeline: frame.pipeline, uniforms: &uniforms,
                                 texture: frame.image, overview: frame.overview?.texture ?? frame.image, display: frame.displayKernel)
            if let transform = frame.transform, transform.showsHandles, let pipeline = frame.transformPipeline, let transformStyle {
                try encodeTransformHandles(transform, style: transformStyle, viewport: viewport, viewSize: viewSize,
                                           encoder: encoder, pipeline: pipeline)
            }
        } catch { return false }
    }
    return true
}

/// Mirrors the shader's column-aligned matrix and subsequent members.
struct CanvasUniformsCPU {
    var viewToDoc: simd_float3x3
    var docSize: SIMD2<Float>
    var pointsPerDocumentPixel: SIMD2<Float>
    var pasteboard: SIMD4<Float>
    var selectionRect: SIMD4<Float>
    var zoom: Float
    var phase: Float
    var showGrid: UInt32
    var exposureGain: Float
    var imageRect: SIMD4<Float>
    var overviewRect: SIMD4<Float>
    var checker: SIMD2<Float>
    var exposureGamma: Float

    init(viewport: Viewport, viewSize: CGSize, drawableSize: IntSize, documentSize: IntSize,
         pasteboard: SIMD4<Float>, selectionBounds: IntRect, displaysGrid: Bool, phase: Double,
         imageRect: IntRect? = nil, overviewRect: IntRect = .zero, drawableOrigin: IntPoint = .zero,
         linearP3: Bool = false, exposureGain: Float = 1, exposureGamma: Float = 1) {
        self.exposureGain = exposureGain
        self.exposureGamma = exposureGamma
        let x = viewSize.width / CGFloat(max(drawableSize.width, 1))
        let y = viewSize.height / CGFloat(max(drawableSize.height, 1))
        var transform = viewport.transform(viewSize: viewSize)
        // At exact integer magnification an off-grid pan would blend adjacent source pixels.
        // Align the origin in drawable pixels while leaving the logical viewport and input coordinates intact.
        if viewport.rotation == 0, x > 0, y > 0 {
            let sx = transform.a / x, sy = transform.d / y
            if sx.rounded() >= 1, sy.rounded() >= 1,
               abs(sx - sx.rounded()) < 1e-6, abs(sy - sy.rounded()) < 1e-6 {
                transform.tx = (transform.tx / x).rounded() * x
                transform.ty = (transform.ty / y).rounded() * y
            }
        }
        let inverse = transform.inverted()
        let m = CGAffineTransform(a: x, b: 0, c: 0, d: y,
                                  tx: CGFloat(drawableOrigin.x) * x, ty: CGFloat(drawableOrigin.y) * y)
            .concatenating(inverse)
        viewToDoc = simd_float3x3(columns: (SIMD3(Float(m.a), Float(m.b), 0),
                                            SIMD3(Float(m.c), Float(m.d), 0),
                                            SIMD3(Float(m.tx), Float(m.ty), 1)))
        docSize = SIMD2(Float(documentSize.width), Float(documentSize.height))
        pointsPerDocumentPixel = SIMD2(Float(viewport.zoom * viewport.pixelAspect), Float(viewport.zoom))
        func linear(_ encoded: Float) -> Float {
            encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
        }
        checker = linearP3 ? SIMD2(linear(0.74), linear(0.88)) : SIMD2(0.74, 0.88)
        self.pasteboard = linearP3 ? SIMD4(linear(pasteboard.x), linear(pasteboard.y), linear(pasteboard.z), pasteboard.w) : pasteboard
        selectionRect = SIMD4(Float(selectionBounds.x), Float(selectionBounds.y),
                              Float(selectionBounds.width), Float(selectionBounds.height))
        let region = imageRect ?? IntRect(size: documentSize)
        self.imageRect = SIMD4(Float(region.x), Float(region.y), Float(region.width), Float(region.height))
        self.overviewRect = SIMD4(Float(overviewRect.x), Float(overviewRect.y), Float(overviewRect.width), Float(overviewRect.height))
        zoom = Float(viewport.zoom)
        self.phase = Float(phase.truncatingRemainder(dividingBy: 8))
        showGrid = displaysGrid && viewport.zoom >= 8 ? 1 : 0
    }
}
