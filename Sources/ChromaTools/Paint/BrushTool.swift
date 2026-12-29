import ChromaCore
import CoreGraphics
import Dispatch

@MainActor
final class BrushTool: Tool {
    let id: ToolID
    enum Rasterization { case automatic, synchronous, worker }

    private enum Stroke {
        case synchronous(BrushStroke)
        case worker(BrushWorker)

        var settings: BrushSettings {
            switch self {
            case .synchronous(let stroke): stroke.settings
            case .worker(let worker): worker.settings
            }
        }
    }

    private let rasterization: Rasterization
    private let cancelsBusyStroke: Bool
    private let queuesMaskStrokes: Bool
    private let allowsStraightDrag: Bool
    private let usesSourcePoint: Bool
    private let isMixer: Bool
    let mixerLoad: MixerBrushLoad?
    private var mixerStroke: (settings: MixerBrushOptions, loadOnly: Bool)?
    /// The foreground color this stroke lays down; nil for tools that take their color from the document.
    private var strokePaint: UsedPaint?
    private var structureRevision: Int?
    private var stroke: Stroke?
    private var destination: PaintDestination?
    private var publishedRevision: PaintDestination.Revision?
    private var dirty: IntRect?
    private var finishing = false
    var endpoint: BrushSample?
    private var pointer: BrushSample?
    private var optionHeld = false
    private var cloneSource: IntPoint?
    private var cloneOffset: IntPoint?
    private var strokeCloneOffset: IntPoint?
    private var airbrush: Task<Void, Never>?
    private var tailTask: Task<Void, Never>?
    private var tailRequest: (deadline: ContinuousClock.Instant, sample: BrushSample)?
    private var tailDirty: IntRect?
    private struct QueuedStroke {
        let start: ToolEvent
        var drags: [BrushSample] = []
        var end: ToolEvent?
    }
    private var queuedStrokes: [QueuedStroke] = []

    init(id: ToolID, rasterization: Rasterization = .automatic, queuesMaskStrokes: Bool = false) {
        self.id = id
        self.rasterization = rasterization
        self.queuesMaskStrokes = queuesMaskStrokes
        allowsStraightDrag = id == .brush || id == .pencil || id == .eraser
        isMixer = id == .mixerBrush
        mixerLoad = id == .mixerBrush ? MixerBrushLoad() : nil
        usesSourcePoint = id == .cloneStamp || id == .healingBrush
        switch id {
        case .healingBrush, .patternStamp, .colorReplacement, .backgroundEraser: cancelsBusyStroke = true
        default: cancelsBusyStroke = false
        }
    }

    isolated deinit {
        tailTask?.cancel()
        airbrush?.cancel()
        if case .worker(let worker) = stroke { worker.cancel() }
    }

    var hasPendingState: Bool { stroke != nil }
    var targetLayer: LayerID? { destination?.id }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        if (cancelsBusyStroke || isMixer || queuesMaskStrokes), finishing {
            mouseMoved(event, ctx)
            queuedStrokes.append(QueuedStroke(start: event))
            return
        }
        if finishing { commitPending(ctx) }
        else if hasPendingState { cancelPending(ctx) }
        mouseMoved(event, ctx)
        beginStroke(event, ctx)
    }

    private func beginStroke(_ event: ToolEvent, _ ctx: any ToolContext) {
        guard event.input?.isValid(in: ctx.document) ?? true else { return }
        let exact16Paint = id == .brush || id == .pencil || id == .eraser || id == .backgroundEraser
            || id == .dodge || id == .burn || id == .sponge || id == .colorReplacement || id == .cloneStamp
            || id == .blur || id == .sharpen
            || id == .healingBrush || id == .spotHealing
            || id == .smudge || id == .mixerBrush || id == .patternStamp
        if cancelsBusyStroke || isMixer {
            ctx.finishReleasedPaint()
            if let reason = id.unavailableReason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth) {
                ctx.showMessage(reason)
                return
            }
        }
        if usesSourcePoint, event.modifiers.contains(.option) {
            guard ctx.document.bounds.contains(event.pixel) else { return }
            cloneSource = event.pixel
            cloneOffset = nil
            ctx.invalidateOverlay()
            return
        }

        let loadOnly = isMixer && event.modifiers.contains(.option)
        if loadOnly, !ctx.document.bounds.contains(event.pixel) {
            ctx.showMessage("Option-click inside the canvas to load the brush.")
            return
        }
        guard let destination = PaintDestination(ctx, input: event.input, allowsExact16: exact16Paint),
              loadOnly || !destination.selectionBounds.isEmpty else { return }
        let options = (event.input?.options ?? ctx.options).paint
        let (settings, shape) = options.tip(for: id)
        let sample = BrushSample(event)
        let anchor = !loadOnly && event.modifiers.contains(.shift) ? endpoint ?? sample : sample
        guard let ink = makeInk(ctx, options: options, destination: destination, anchor: anchor,
                                input: event.input, loadOnly: loadOnly) else { return }
        self.destination = destination
        strokePaint = paintsForeground ? .color(event.input?.foreground ?? ctx.foregroundColor) : nil
        if isMixer { mixerStroke = (options.mixerBrush, loadOnly) }
        if cancelsBusyStroke || isMixer { structureRevision = ctx.structureRevision }
        publishedRevision = destination.initialRevision
        if shouldUseWorker(settings, destination: destination, ink: ink, ctx: ctx),
           let layer = ctx.document.layer(destination.id) {
            stroke = .worker(BrushWorker(destination: destination, settings: settings, start: anchor,
                                         shape: shape, ink: ink, layer: layer))
        } else {
            stroke = .synchronous(BrushStroke(destination: destination, settings: settings, start: anchor,
                                             shape: shape, ink: ink))
        }
        process(.start(lineTo: anchor.hasSamePathPoint(as: sample) ? nil : sample), ctx, timestamp: sample.timestamp)
        startAirbrush(ctx, enabled: settings.airbrush)
    }

    private var paintsForeground: Bool {
        switch id {
        case .brush, .pencil, .colorReplacement: true
        case .mixerBrush: if case .foreground? = mixerLoad?.source { true } else { false }
        default: false
        }
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) {
        let previous = pointer
        mouseMoved(event, ctx)
        let sample = BrushSample(event, allowsStraightDrag: allowsStraightDrag)
        if let index = queuedStrokes.indices.last, queuedStrokes[index].end == nil {
            queuedStrokes[index].drags.append(sample)
        } else if !finishing, mixerStroke?.loadOnly != true {
            process(.drag(sample), ctx)
            if id == .brush, previous?.hasSamePathPoint(as: sample) != true || sample.constrainsLine {
                scheduleTail(sample, ctx)
            }
        }
    }

    /// Extends a generated path stroke along an already flattened segment.
    func extendPath(to sample: ToolEvent, _ ctx: any ToolContext) {
        process(.pathLine(BrushSample(sample)), ctx)
    }

    /// Starts a disconnected contour while retaining this stroke's accumulated coverage.
    func breakPath(from end: ToolEvent, to next: ToolEvent, _ ctx: any ToolContext) {
        process(.pathBreak(end: BrushSample(end), next: BrushSample(next)), ctx)
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        mouseMoved(event, ctx)
        if let index = queuedStrokes.indices.last, queuedStrokes[index].end == nil {
            queuedStrokes[index].end = event
            return
        }
        endStroke(event, ctx)
    }

    private func endStroke(_ event: ToolEvent, _ ctx: any ToolContext) {
        let sample = BrushSample(event, allowsStraightDrag: allowsStraightDrag)
        finishStroke(.finish(mixerStroke?.loadOnly == true ? nil : sample,
                            usePreviousPressure: event.isTablet && sample.pressure == 0),
                     wait: !ctx.supportsDeferredBrushCommit, ctx)
    }

    func mouseMoved(_ event: ToolEvent, _ ctx: any ToolContext) {
        pointer = BrushSample(event)
        optionHeld = event.modifiers.contains(.option)
        // Source points, the sampling crosshair and the mixer load cursor can change along with the tip.
        if usesSourcePoint || id == .backgroundEraser || isMixer { ctx.invalidateOverlay() }
        else { ctx.invalidateBrushOutline(for: id) }
    }

    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {
        optionHeld = modifiers.contains(.option)
        if usesSourcePoint || isMixer { ctx.invalidateOverlay() }
    }

    func cursor(_ ctx: any ToolContext) -> ToolCursor {
        if (usesSourcePoint || isMixer) && optionHeld { return .crosshair }
        return .brush(diameter: clamp(ctx.options.paint.tip(for: id).settings.diameter, 1, 5_000))
    }

    func brushOutlineShape(_ ctx: any ToolContext) -> BrushOutlineShape {
        let (options, shape) = ctx.options.paint.tip(for: id)
        let settings = stroke?.settings ?? options
        let diameter = pointer.map { BrushPath.diameter(settings, $0) } ?? settings.diameter
        switch shape {
        case .square: return BrushOutlineShape(isSquare: true)
        case .aliased where diameter <= 1: return .circle
        case .ellipse, .aliased:
            let pose = BrushTipPose(settings, tilt: pointer?.tilt ?? .zero)
            return pose.roundness == 1 ? .circle : BrushOutlineShape(angle: pose.angle, roundness: pose.roundness)
        }
    }

    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let pointer else { return [] }
        var items: [OverlayItem] = []
        let settings = stroke?.settings ?? ctx.options.paint.tip(for: id).settings
        if !(usesSourcePoint || isMixer) || !optionHeld {
            items.append(.brushOutline(center: pointer.position, diameter: BrushPath.diameter(settings, pointer)))
        }
        if id == .backgroundEraser { items.append(.crosshair(pointer.position)) }
        if usesSourcePoint, let source = cloneSource {
            let aligned = id == .healingBrush ? ctx.options.paint.healingBrushAligned : ctx.options.paint.cloneAligned
            let delta = strokeCloneOffset ?? (aligned ? cloneOffset : nil)
            let point = optionHeld ? source : delta.map { $0 + pointer.position.intPoint } ?? source
            items.append(.crosshair(point.cgPoint + CGPoint(x: 0.5, y: 0.5)))
        }
        return items
    }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard hasPendingState else { return false }
        if key == .return, isMixer { resolvePendingPaint(ctx, includeInProgress: true); return true }
        guard key == .escape else { return false }
        cancelPending(ctx)
        return true
    }

    func deactivate(_ ctx: any ToolContext) {
        if cancelsBusyStroke || isMixer { resolvePendingPaint(ctx, includeInProgress: true) }
        else { commitPending(ctx) }
        pointer = nil
        optionHeld = false
    }

    func finishSubmittedPaint(_ ctx: any ToolContext) {
        // Only revision-bound brushes need to discard a stroke still under the pointer.
        resolvePendingPaint(ctx, includeInProgress: cancelsBusyStroke || isMixer)
    }

    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        if cancelsBusyStroke || isMixer {
            if includeInProgress {
                // Draining can start another queued stroke. Stop at the first one without a release.
                while finishing { finishStroke(.finish(nil, usePreviousPressure: false), wait: true, ctx) }
                if hasPendingState { discardStroke(ctx) }
            } else if !isMixer, finishing, case .worker(let worker) = stroke {
                // History takes completed results only. Pending mixer work is always cancelled.
                publish(worker, ctx)
            }
        } else if queuesMaskStrokes {
            while finishing { finishStroke(.finish(nil, usePreviousPressure: false), wait: true, ctx) }
            if includeInProgress { commitPending(ctx) }
        } else if finishing || includeInProgress {
            commitPending(ctx)
        }
    }

    func commitPending(_ ctx: any ToolContext) {
        while hasPendingState {
            finishStroke(.finish(nil, usePreviousPressure: false), wait: true, ctx)
        }
    }

    private func finishStroke(_ input: BrushStroke.Input, wait: Bool, _ ctx: any ToolContext) {
        guard let stroke, validate(ctx) else { return }
        if wait, case .worker(let worker) = stroke { worker.beginDraining() }
        if !finishing {
            finishing = true
            airbrush?.cancel()
            tailTask?.cancel()
            tailRequest = nil
            process(input, ctx)
        }
        switch stroke {
        case .synchronous(let stroke):
            if hasPendingState {
                completeStroke(at: stroke.endpoint, residue: isMixer ? stroke.mixerResidue : nil,
                               exactDidChange: stroke.exactDidChange, ctx)
            }
        case .worker(let worker):
            if wait {
                worker.drain()
                publish(worker, ctx)
            }
        }
    }

    private func completeStroke(at latest: BrushSample, residue: MixerBrushInk.Residue?,
                                exactDidChange: Bool?, _ ctx: any ToolContext) {
        let shouldCommit = exactDidChange ?? (dirty != nil)
        if exactDidChange == false, let destination, let publishedRevision, let dirty {
            destination.restorePreview(ctx, revision: publishedRevision, dirty: dirty)
        }
        if let mixerStroke, let mixerLoad {
            guard let residue else {
                discardStroke(ctx)
                ctx.showMessage("Couldn’t sample color for the Mixer Brush.")
                return
            }
            if mixerStroke.loadOnly {
                mixerLoad.source = .pigment(residue.load)
                mixerLoad.pickup = .zero
            } else {
                let settings = mixerStroke.settings
                mixerLoad.pickup = settings.cleanAfterStroke ? .zero : residue.pickup
                if settings.loadAfterStroke { mixerLoad.source = .foreground }
                else { mixerLoad.source = .pigment(settings.cleanAfterStroke ? .zero : residue.load) }
            }
        }
        if shouldCommit {
            endpoint = latest
            if usesSourcePoint {
                let aligned = id == .healingBrush ? ctx.options.paint.healingBrushAligned : ctx.options.paint.cloneAligned
                if aligned { cloneOffset = strokeCloneOffset }
            }
        }
        if shouldCommit, let destination, destination.isMask {
            ctx.document.updateLayer(destination.id) { $0.mask?.settlePaintTiles() }
        }
        let paint = strokePaint
        resetStroke(ctx)
        if shouldCommit {
            if let paint { ctx.commit("\(id.displayName) Tool", painting: paint) } else { ctx.commit("\(id.displayName) Tool") }
        }
        ctx.invalidateOverlay()
        startQueuedStroke(ctx)
    }

    private func startQueuedStroke(_ ctx: any ToolContext) {
        while !hasPendingState, !queuedStrokes.isEmpty {
            let next = queuedStrokes.removeFirst()
            beginStroke(next.start, ctx)
            if mixerStroke?.loadOnly != true {
                for sample in next.drags { process(.drag(sample), ctx) }
            }
            if let end = next.end { endStroke(end, ctx) }
        }
    }

    func cancelPending(_ ctx: any ToolContext) {
        guard hasPendingState else { return }
        if queuesMaskStrokes {
            resolvePendingPaint(ctx, includeInProgress: false)
            if hasPendingState { discardStroke(ctx) }
        } else if finishing && !cancelsBusyStroke && !isMixer {
            commitPending(ctx)
        } else {
            discardStroke(ctx)
        }
    }

    private func discardStroke(_ ctx: any ToolContext) {
        if cancelsBusyStroke || isMixer || queuesMaskStrokes { queuedStrokes.removeAll() }
        if let destination, let publishedRevision, let dirty {
            destination.restorePreview(ctx, revision: publishedRevision, dirty: dirty)
        }
        resetStroke(ctx)
        ctx.invalidateOverlay()
    }

    private func validate(_ ctx: any ToolContext) -> Bool {
        guard let destination, let publishedRevision else { return false }
        guard structureRevision.map({ $0 == ctx.structureRevision }) ?? true,
              destination.isCurrent(ctx, revision: publishedRevision) else {
            discardStroke(ctx)
            return false
        }
        return true
    }

    private func resetStroke(_ ctx: any ToolContext) {
        tailTask?.cancel()
        tailTask = nil
        tailRequest = nil
        if let tailDirty { ctx.invalidate(tailDirty) }
        tailDirty = nil
        airbrush?.cancel()
        airbrush = nil
        if case .worker(let worker) = stroke { worker.cancel() }
        stroke = nil
        mixerStroke = nil
        strokePaint = nil
        destination = nil
        strokeCloneOffset = nil
        publishedRevision = nil
        structureRevision = nil
        dirty = nil
        finishing = false
    }

    /// One sleeper per burst. Continuous motion moves the deadline without enqueuing
    /// raster work, starting new tasks or dropping any input from the actual stroke.
    private func scheduleTail(_ sample: BrushSample, _ ctx: any ToolContext) {
        guard !sample.constrainsLine, let stroke, !stroke.settings.airbrush, stroke.settings.diameter <= 256,
              destination?.isMask == false, ctx.document.colorMode == .rgb, ctx.supportsBrushPreview else {
            tailRequest = nil
            return
        }
        tailRequest = (.now + .milliseconds(18), sample)
        guard tailTask == nil else { return }
        tailTask = Task { [weak self, weak ctx] in
            while let (deadline, sample) = self?.tailRequest {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self, let ctx, !Task.isCancelled else { return }
                guard deadline == tailRequest?.deadline else { continue }
                tailTask = nil
                guard let destination, validate(ctx) else { return }
                switch self.stroke {
                case .synchronous(let stroke):
                    if let layer = ctx.document.layer(destination.id),
                       let tail = stroke.previewTail(to: sample, in: layer) {
                        showTail(tail, ctx)
                    }
                case .worker(let worker):
                    worker.previewTail(to: sample, deadline: deadline) { [weak self, weak ctx, weak worker] in
                        guard let self, let ctx, let worker else { return }
                        self.publish(worker, ctx)
                    }
                case nil: break
                }
                return
            }
            self?.tailTask = nil
        }
    }

    private func showTail(_ tail: BrushStroke.Tail, _ ctx: any ToolContext) {
        guard let destination, let tailRequest else { return }
        let rect = tailDirty.map { $0.union(tail.dirty) } ?? tail.dirty
        tailDirty = tail.dirty
        ctx.previewBrush(tail.raster, layer: destination.id, dirty: rect, timestamp: tailRequest.sample.timestamp)
    }

    private func invalidatePaint(_ rect: IntRect, timestamp: Double, _ ctx: any ToolContext) {
        dirty = dirty.union(rect)
        let damage = tailDirty.map { $0.union(rect) } ?? rect
        tailDirty = nil
        ctx.invalidatePaint(damage, timestamp: timestamp)
    }

    private func process(_ input: BrushStroke.Input, _ ctx: any ToolContext, timestamp downTimestamp: Double = 0) {
        guard let destination, validate(ctx) else { return }
        let timestamp: Double = switch input {
        case .start: downTimestamp
        case .drag(let sample): sample.timestamp
        case .finish(let sample, _): sample?.timestamp ?? 0
        case .pathLine, .pathBreak, .repeatDab: 0
        }
        switch stroke {
        case .synchronous(let stroke):
            stroke.accept(input)
            guard stroke.hasDabs || (input.isFinal && stroke.needsExactFinalization) else { return }
            var dirty: IntRect?
            ctx.document.updateLayer(destination.id) { layer in
                dirty = stroke.apply(to: &layer)
                if input.isFinal {
                    stroke.finalizeExactPreview(in: &layer) { _, region in dirty = dirty.union(region) }
                }
                publishedRevision = destination.revision(of: layer)
            }
            if let dirty { invalidatePaint(dirty, timestamp: timestamp, ctx) }
            if let failure = stroke.failure { discardFailedStroke(failure, ctx) }
        case .worker(let worker):
            worker.submit(input, timestamp: timestamp) { [weak self, weak ctx, weak worker] in
                guard let self, let ctx, let worker else { return }
                self.publish(worker, ctx)
            }
        case nil:
            break
        }
    }

    private func publish(_ worker: BrushWorker, _ ctx: any ToolContext) {
        guard case .worker(let active) = stroke, active === worker, let destination, validate(ctx) else { return }
        let updates = worker.takeUpdates()
        if let failure = updates.failure { discardFailedStroke(failure, ctx); return }
        if let batch = updates.batch {
            ctx.document.updateLayer(destination.id) { layer in
                batch.apply(to: &layer)
                publishedRevision = destination.revision(of: layer)
            }
            invalidatePaint(batch.dirty, timestamp: batch.timestamp, ctx)
        }
        if let tail = updates.tail, tail.deadline == tailRequest?.deadline {
            showTail(tail.pixels, ctx)
        }
        if let finishedAt = updates.finishedAt {
            completeStroke(at: finishedAt, residue: isMixer ? worker.mixerResidue() : nil,
                           exactDidChange: updates.exactDidChange, ctx)
        }
    }

    private func discardFailedStroke(_ message: String, _ ctx: any ToolContext) {
        discardStroke(ctx)
        ctx.showMessage(message)
    }

    private func shouldUseWorker(_ settings: BrushSettings, destination: PaintDestination, ink: BrushStroke.Ink,
                                 ctx: any ToolContext) -> Bool {
        switch rasterization {
        case .synchronous: return false
        case .worker: return true
        case .automatic:
            if cancelsBusyStroke || isMixer { return true }
            if case .deferred = ink { return true }
            if case .bounded = ink, ctx.supportsDeferredBrushCommit { return true }
            if ctx.supportsDeferredBrushCommit &&
                (destination.isMask || destination.bounds.area >= 1_000_000 || id == .spotHealing) { return true }
            // Mask storage is dense. A published snapshot can make the next dab copy the whole mask.
            if destination.isMask && ctx.document.pixelFormat == .rgba16f { return false }
            if destination.isMask || destination.selection != nil { return settings.diameter >= 200 }
            switch id {
            case .smudge, .blur, .sharpen, .spotHealing, .cloneStamp: return settings.diameter >= 120
            default: return settings.diameter > 200
            }
        }
    }

    private func startAirbrush(_ ctx: any ToolContext, enabled: Bool) {
        guard enabled else { return }
        airbrush = Task { @MainActor [weak self, weak ctx] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
                guard let self, let ctx, self.hasPendingState else { return }
                self.process(.repeatDab, ctx)
            }
        }
    }

    private func makeInk(_ ctx: any ToolContext, options: PaintOptions, destination: PaintDestination,
                         anchor: BrushSample, input: CanvasGestureInput?, loadOnly: Bool) -> BrushStroke.Ink? {
        func ink(_ merged: Bool, make: @escaping @Sendable (PaintImage) -> BrushStroke.Ink) -> BrushStroke.Ink {
            guard merged, !destination.isMask else { return make(destination.original) }
            let size = ctx.document.size, sample = ctx.paintCompositeRegions()
            return .deferred { make(.composite(PaintComposite(size: size, sample: sample))) }
        }
        func pigment(_ color: RGBA) -> SIMD4<Float> {
            let pixel = (destination.exact16Gray?.constrain(color) ?? color).premultiplied
            return destination.isMask ? grayPaint(pixel) : pixel
        }
        let float32 = destination.usesFloat32RGB
        switch id {
        case .brush, .pencil:
            return .fixed(.paint(pigment(input?.foreground ?? ctx.foregroundColor)))
        case .mixerBrush:
            guard let mixerLoad else { return nil }
            let foreground = input?.foreground ?? ctx.foregroundColor
            let load = mixerLoad.pigment(foreground: foreground)
            let settings = options.mixerBrush
            let samplesMerged = settings.sampleAllLayers && !destination.isMask && (loadOnly || settings.wet > 0)
            if destination.original.usesExact16Storage {
                func projected(_ pixel: SIMD4<Float>) -> SIMD4<Float> {
                    if destination.isMask { return grayPaint(pixel) }
                    guard let gray = destination.exact16Gray else { return pixel }
                    return gray.constrain(RGBA(premultiplied: pixel)).premultiplied
                }
                let mixer = MixerBrushInk(settings: settings, load: projected(load), pickup: projected(mixerLoad.pickup),
                                          loadOnly: loadOnly, merged: nil)
                let samples = preciseSamples(samplesMerged, for: destination, in: ctx)
                let smudge = SmudgeInk(strength: 0, fingerColor: nil, merged: nil, initial: destination.original,
                                      mixer: .reservoir(mixer), preciseMerged: samples)
                return .bounded(.smudge(smudge))
            }
            let merged = samplesMerged && !float32 ? ctx.retouchCompositeSource() : nil
            let samples = float32 ? preciseSamples(samplesMerged, for: destination, in: ctx) : nil
            let pickup = mixerLoad.pickup
            let mixer = MixerBrushInk(settings: settings, load: destination.isMask ? grayPaint(load) : load,
                                      pickup: destination.isMask ? grayPaint(pickup) : pickup, loadOnly: loadOnly, merged: merged)
            return .smudge(SmudgeInk(strength: 0, fingerColor: nil, merged: nil, initial: destination.original,
                                     mixer: .reservoir(mixer), preciseMerged: samples))
        case .eraser:
            if destination.isMask || destination.preserveTransparency {
                return .fixed(.paint(pigment(input?.background ?? ctx.backgroundColor)))
            }
            return .fixed(.erase)
        case .cloneStamp:
            guard let cloneSource else {
                ctx.showMessage("Option-click to set the clone source.")
                return nil
            }
            let offset = (options.cloneAligned ? cloneOffset : nil) ?? (cloneSource - anchor.position.intPoint)
            strokeCloneOffset = offset
            let exact = destination.original.usesExact16Storage
            if options.cloneSampleAllLayers && !destination.isMask {
                if exact || float32 {
                    let samples = Exact16CompositeSamples(bounds: destination.bounds, sample: ctx.contentAwareCompositeSource())
                    let clone = BrushStroke.Ink.preciseClone(samples, offset: offset)
                    return exact ? .bounded(clone) : clone
                }
                return ink(true) { .fixed(.clone($0, offset, destination.bounds)) }
            }
            let layer = ctx.committedDocument.layer(destination.id)
            let source = destination.isMask
                ? layer?.mask.map(PaintImage.mask) : layer?.raster.map(PaintImage.raster)
            let clone = BrushStroke.Ink.fixed(.clone(source ?? .empty, offset, destination.bounds))
            return exact ? .bounded(clone) : clone
        case .spotHealing:
            if destination.original.usesExact16Storage || float32 {
                let samples = preciseSamples(options.healingSampleAllLayers, for: destination, in: ctx)
                let healing = BrushStroke.Ink.preciseHeal(samples, donor: nil, mode: .normal)
                return float32 ? healing : .bounded(healing)
            }
            return ink(options.healingSampleAllLayers) { .heal($0) }
        case .healingBrush:
            guard let cloneSource else {
                ctx.showMessage("Option-click to define a source point.")
                return nil
            }
            let offset = (options.healingBrushAligned ? cloneOffset : nil) ?? (cloneSource - anchor.position.intPoint)
            strokeCloneOffset = offset
            if destination.original.usesExact16Storage {
                let samples = preciseSamples(options.healingBrushSampleAllLayers, for: destination, in: ctx)
                return .bounded(.preciseHeal(samples, donor: offset, mode: options.healingBrushMode))
            }
            if float32, let samples = preciseSamples(options.healingBrushSampleAllLayers, for: destination, in: ctx) {
                return .preciseHeal(samples, donor: offset, mode: options.healingBrushMode)
            }
            let merged = options.healingBrushSampleAllLayers && !destination.isMask ? ctx.retouchCompositeSource() : nil
            return .healWithSource(HealingBrushInk(donor: offset, mode: options.healingBrushMode, merged: merged))
        case .patternStamp:
            guard let pattern = ctx.paintPattern, !pattern.isEmpty else {
                ctx.showMessage("Choose a pattern to stamp.")
                return nil
            }
            let origin: IntPoint = options.patternStampAligned ? .zero : anchor.position.intPoint
            if float32 {
                return .fixed(.pattern { x, y in
                    pattern.floatPremultipliedPixel(atX: x - origin.x, y: y - origin.y)
                })
            }
            if destination.original.usesExact16Storage {
                return .bounded(.fixed(.pattern { x, y in
                    pattern.exactPremultipliedPixel(atX: x - origin.x, y: y - origin.y)
                }))
            }
            return .fixed(.pattern { x, y in pattern.premultipliedPixel(atX: x - origin.x, y: y - origin.y) })
        case .colorReplacement, .backgroundEraser:
            if let reason = id.brushTargetUnavailableReason(isMask: destination.isMask,
                                                            preservesTransparency: destination.preserveTransparency) {
                ctx.showMessage(reason)
                return nil
            }
            let erase = id == .backgroundEraser
            let foreground = ColorMatch.straightRGB(pigment(input?.foreground ?? ctx.foregroundColor))
            let background = ColorMatch.straightRGB(pigment(input?.background ?? ctx.backgroundColor))
            let effect: DabInk = if erase {
                destination.isMask ? .paint(SIMD4(0, 0, 0, 1)) : .erase
            } else {
                SampledBrushInk.replacement(foreground, mode: options.colorReplacementMode, extended: float32)
            }
            let sampled = BrushStroke.Ink.sampled(SampledBrushInk(
                settings: erase ? options.backgroundEraser : options.colorReplacement,
                start: anchor.position.intPoint, background: background, foreground: foreground,
                protectsForeground: erase && options.backgroundEraserProtectForeground,
                antialias: !erase && options.colorReplacementAntiAlias, ink: effect))
            return !erase && destination.original.usesExact16Storage ? .bounded(sampled) : sampled
        case .blur, .sharpen, .smudge:
            let strength = Float(clamp(options.retouchStrength, 0, 1))
            guard strength > 0 else { return nil }
            if id == .smudge {
                let finger: SIMD4<Float>? = options.smudgeFingerPainting ? pigment(ctx.foregroundColor) : nil
                if destination.original.usesExact16Storage {
                    let samples = preciseSamples(options.retouchSampleAllLayers, for: destination, in: ctx)
                    return .bounded(.smudge(SmudgeInk(strength: strength, fingerColor: finger, merged: nil,
                                                     initial: destination.original, preciseMerged: samples)))
                }
                if float32 {
                    let samples = preciseSamples(options.retouchSampleAllLayers, for: destination, in: ctx)
                    return .smudge(SmudgeInk(strength: strength, fingerColor: finger, merged: nil,
                                            initial: destination.original, preciseMerged: samples))
                }
                if options.retouchSampleAllLayers, !destination.isMask {
                    return ink(true) {
                        .smudge(SmudgeInk(strength: strength, fingerColor: finger, merged: $0, initial: destination.original))
                    }
                }
                return .smudge(SmudgeInk(strength: strength, fingerColor: finger, merged: nil, initial: destination.original))
            }
            let sharpen = id == .sharpen
            if destination.original.usesExact16Storage || float32 {
                let samples = preciseSamples(options.retouchSampleAllLayers, for: destination, in: ctx)
                let blur = BrushStroke.Ink.preciseBlur(samples, strength: strength, sharpen: sharpen)
                return float32 ? blur : .bounded(blur)
            }
            return ink(options.retouchSampleAllLayers) { .blur($0, strength: strength, sharpen: sharpen) }
        case .dodge, .burn, .sponge:
            let exposure = Float(clamp(options.toningExposure, 0, 1))
            guard exposure > 0 else { return nil }
            let exact = destination.original.usesExact16Storage
            let effect = RetouchInk.tone(id, range: options.toneRange, exposure: exposure, sponge: options.spongeMode,
                                        cacheTransfer: exact && !destination.isMask && id != .sponge,
                                        extended: float32)
            return exact ? .bounded(.fixed(effect)) : .fixed(effect)
        default:
            return nil
        }
    }

    private func preciseSamples(_ merged: Bool, for destination: PaintDestination,
                                in ctx: any ToolContext) -> Exact16CompositeSamples? {
        guard merged, !destination.isMask else { return nil }
        return Exact16CompositeSamples(bounds: destination.bounds, sample: ctx.contentAwareCompositeSource())
    }
}

extension ToolID {
    func brushTargetUnavailableReason(isMask: Bool, preservesTransparency: Bool) -> String? {
        if self == .backgroundEraser, preservesTransparency { return "Unlock layer transparency to erase." }
        if self == .colorReplacement, isMask { return "Color Replacement requires a pixel target." }
        return nil
    }
}
