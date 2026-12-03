import ChromaCore
import CoreGraphics
import Dispatch
import simd

public extension CMYKSample {
    /// Source-over for normal paint. Transparency lock interpolates straight inks while holding coverage fixed.
    func painted(with source: Self, coverage: Float, format: CMYKFormat, locked: Bool, erase: Bool) -> Self {
        guard coverage > 0 else { return self }
        if erase {
            guard !locked, alpha > 0 else { return self }
            let a = UInt16((Float(alpha) * (1-clamp(coverage, 0, 1))).rounded())
            return a == 0 ? .clear : Self(ink: ink, alpha: a)
        }
        guard source.alpha > 0 else { return self }
        if locked {
            guard alpha > 0 else { return self }
            let mix = coverage * Float(source.alpha) / Float(format.maximum)
            let inks = SIMD4<Float>(ink) + (SIMD4<Float>(source.ink) - SIMD4<Float>(ink))*mix
            return Self(ink: SIMD4<UInt16>(clamping: SIMD4<Int32>(inks.rounded(.toNearestOrAwayFromZero))), alpha: alpha)
        }
        var result = AssociatedInks(self, format: format)
        result.composite(AssociatedInks(source, format: format), opacity: coverage)
        let output = result.quantized(to: format)
        return output.alpha == 0 && alpha == 0 ? self : output
    }
}

@MainActor
final class CMYKBrush: Tool {
    let id: ToolID
    private let maskBrush: BrushTool
    init(_ id: ToolID) {
        self.id = id
        maskBrush = BrushTool(id: id)
    }
    private final class Gesture {
        let worker: CMYKBrushStroke
        /// The recipe the stroke lays down; nil for the eraser.
        let ink: PaintInk?
        var sample: CMYKSampleJob?
        var finishing = false
        var changed = false
        var publishedRevision: UInt64

        init(_ worker: CMYKBrushStroke, ink: PaintInk?, sample: CMYKSampleJob?, revision: UInt64) {
            self.worker = worker
            self.ink = ink
            self.sample = sample
            publishedRevision = revision
        }
    }
    private var strokes: [Gesture] = []
    var pendingPaintLayer: LayerID? { maskBrush.targetLayer ?? strokes.last?.worker.layer }
    var hasPendingState: Bool { !strokes.isEmpty || maskBrush.hasPendingState }

    func mouseMoved(_ e: ToolEvent, _ ctx: any ToolContext) { maskBrush.mouseMoved(e, ctx) }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { maskBrush.cursor(ctx) }
    func overlay(_ ctx: any ToolContext) -> [OverlayItem] { maskBrush.overlay(ctx) }
    func deactivate(_ ctx: any ToolContext) {
        commitPending(ctx)
        maskBrush.deactivate(ctx)
    }
    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {
        maskBrush.resolvePendingPaint(ctx, includeInProgress: false)
        // Finish every released stroke in order. A live stroke remains available to Escape or Undo.
        while let first = strokes.first, first.finishing {
            first.worker.drain()
            publish(ctx)
        }
    }

    func mouseDown(_ event: ToolEvent, _ ctx: any ToolContext) {
        if let active = strokes.last, !active.finishing { cancelLast(ctx) }
        maskBrush.resolvePendingPaint(ctx, includeInProgress: false)
        if maskBrush.hasPendingState { maskBrush.cancelPending(ctx) }
        let doc = event.inputDocument(ctx.document)
        let options = (event.input?.options ?? ctx.options).paint
        var settings = id == .pencil ? options.pencil : id == .eraser ? options.eraser : options.brush
        guard settings.blendMode == .normal, !settings.airbrush else {
            ctx.showMessage("CMYK painting requires Normal mode with airbrush off.")
            return
        }
        if (event.input?.target ?? ctx.paintTarget) == .mask {
            guard doc.activeLayer?.mask != nil else { return }
            commitPending(ctx)
            maskBrush.mouseDown(event, ctx)
            return
        }
        guard let layer = doc.activeLayer, layer.canPaint, doc.isEffectivelyVisible(layer.id),
              let base = layer.inkRaster else {
            ctx.showMessage("Choose a visible, unlocked CMYK pixel layer.")
            return
        }
        mouseMoved(event, ctx)
        if id == .eraser, layer.locks.contains(.transparency) { ctx.showMessage("Transparency is locked."); return }
        let aliased = id == .pencil || id == .eraser && options.eraserMode == .pencil
        let block = id == .eraser && options.eraserMode == .block
        if aliased || block { settings.hardness = 1 }
        if block { settings.angle = 0 }
        let start = BrushSample(event)
        let selection = doc.selection
        let bounds = selection.map { ctx.document.bounds.intersection($0.bounds ?? .zero) } ?? ctx.document.bounds
        guard !bounds.isEmpty else { return }
        let ink = event.input?.ink ?? ctx.paintInk(format: base.format)
        if id != .eraser { ink.pending?.heldForFirstDab = true }
        let sample = id == .eraser ? nil : ink.pending
        let source = ink.stored
        guard id == .eraser || source.alpha > 0 || sample != nil else { return }
        let previous = strokes.last?.worker.layer == layer.id ? strokes.last?.worker : nil
        let worker = CMYKBrushStroke(layer: layer.id, base: base, bounds: bounds, selection: selection,
                                 source: source, locked: layer.locks.contains(.transparency), erase: id == .eraser,
                                 settings: settings, shape: aliased ? .aliased : block ? .square : .ellipse,
                                 start: start, deferred: ctx.supportsDeferredBrushCommit &&
                                     (settings.diameter >= 64 || ctx.document.bounds.area >= 1_000_000),
                                 predecessor: previous, sampledSource: sample)
        strokes.append(Gesture(worker, ink: id == .eraser ? nil : ink, sample: sample, revision: base.revision))
        submit(.start(lineTo: nil), ctx)
    }

    func mouseDragged(_ event: ToolEvent, _ ctx: any ToolContext) {
        if maskBrush.hasPendingState { maskBrush.mouseDragged(event, ctx); return }
        mouseMoved(event, ctx)
        if strokes.last?.finishing == false { submit(.drag(BrushSample(event)), ctx) }
    }

    func mouseUp(_ event: ToolEvent, _ ctx: any ToolContext) {
        if maskBrush.hasPendingState { maskBrush.mouseUp(event, ctx); return }
        mouseMoved(event, ctx)
        guard let active = strokes.last, !active.finishing else { return }
        active.finishing = true
        let end = BrushSample(event)
        submit(.finish(end, usePreviousPressure: event.isTablet && end.pressure == 0), ctx)
    }

    private func submit(_ input: CMYKBrushStroke.Input, _ ctx: any ToolContext) {
        strokes.last?.worker.submit(input) { [weak self, weak ctx] in
            guard let self, let ctx else { return }
            publish(ctx)
        }
    }

    private func releaseSample(_ gesture: Gesture, _ ctx: any ToolContext) {
        guard let sample = gesture.sample else { return }
        gesture.sample = nil
        (ctx.tool(for: .eyedropper) as? CMYKEyedropper)?.release(sample, ctx)
    }

    private func publish(_ ctx: any ToolContext) {
        while let first = strokes.first {
            let worker = first.worker
            guard ctx.document.layer(worker.layer)?.inkRaster?.revision == first.publishedRevision else {
                for gesture in strokes {
                    gesture.worker.cancel()
                    releaseSample(gesture, ctx)
                }
                strokes.removeAll()
                return
            }
            let update = worker.takeUpdate()
            if let raster = update.raster, let dirty = update.dirty {
                ctx.document.updateLayer(worker.layer) { $0.content = .inks(raster) }
                first.publishedRevision = raster.revision
                first.changed = true
                ctx.invalidate(dirty)
            }
            if update.started { releaseSample(first, ctx) }
            guard update.finished else { return }
            strokes.removeFirst()
            if first.changed {
                // The stroke painted with this recipe, so a pending area sample has its value by now.
                if let ink = first.ink { ctx.commit("\(id.displayName) Tool", painting: .ink(ink.resolved())) }
                else { ctx.commit("\(id.displayName) Tool") }
            }
            if strokes.first?.worker.layer == worker.layer { strokes.first?.publishedRevision = first.publishedRevision }
        }
    }

    func commitPending(_ ctx: any ToolContext) {
        if maskBrush.hasPendingState { maskBrush.commitPending(ctx); return }
        guard let last = strokes.last else { return }
        if !last.finishing {
            last.finishing = true
            submit(.finish(nil, usePreviousPressure: false), ctx)
        }
        last.worker.drain()
        publish(ctx)
    }

    private func cancelLast(_ ctx: any ToolContext) {
        guard let last = strokes.popLast() else { return }
        last.worker.cancel()
        if last.changed { ctx.revert() }
        releaseSample(last, ctx)
    }

    func cancelPending(_ ctx: any ToolContext) {
        if maskBrush.hasPendingState { maskBrush.cancelPending(ctx); return }
        cancelLast(ctx)
    }
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        if maskBrush.hasPendingState { maskBrush.cancelPending(ctx) } else { cancelPending(ctx) }
        return true
    }
    func resolvePendingBeforeCommand(removing ids: Set<LayerID>, _ ctx: any ToolContext) {
        if pendingPaintLayer.map(ids.contains) == true { cancelPending(ctx) }
        else { commitPending(ctx) }
    }
}
