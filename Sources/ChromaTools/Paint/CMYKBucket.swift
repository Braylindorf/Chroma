import ChromaCore
import Dispatch

/// Matches native plates or a layer mask and publishes one fill from an immutable snapshot.
@MainActor final class CMYKBucket: Tool {
    let id: ToolID = .paintBucket
    private var pending: Fill?
    var hasPendingState: Bool { pending != nil }

    private enum Edit: Sendable {
        case inks(CMYKRaster, IntRect, CMYKSample)
        case mask(AreaPaintResult, RGBA)
    }

    @MainActor
    private final class Fill {
        let layer: Layer
        let format: CMYKFormat
        let bounds: IntRect
        let mask: PaintDestination?
        var worker: AreaPaintWorker<IntPoint, Edit?>?

        init(layer: Layer, format: CMYKFormat, bounds: IntRect, mask: PaintDestination?) {
            self.layer = layer
            self.format = format
            self.bounds = bounds
            self.mask = mask
        }

        isolated deinit { worker?.cancel() }
    }

    func cursor(_ ctx: any ToolContext) -> ToolCursor { .crosshair }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        commitPending(ctx)
        ctx.finishReleasedPaint()
        guard e.input?.isValid(in: ctx.document) ?? true else { return }
        let doc = e.inputDocument(ctx.document)
        let options = (e.input?.options ?? ctx.options).paint
        guard let format = doc.inkFormat else { return }
        let isMask = (e.input?.target ?? ctx.paintTarget) == .mask
        guard let layer = doc.activeLayer else { ctx.showMessage("Select a layer first."); return }
        let destination: PaintDestination?
        if isMask {
            guard layer.mask != nil else { ctx.showMessage("Select a layer mask to fill."); return }
            guard let mask = PaintDestination(ctx, input: e.input, allowsExact16: true) else { return }
            destination = mask
        } else {
            guard layer.canPaint, doc.isEffectivelyVisible(layer.id), layer.inkRaster != nil else {
                ctx.showMessage("Choose a visible, unlocked CMYK pixel layer.")
                return
            }
            destination = nil
        }
        let area = PaintDestination.paintBounds(in: doc)
        let opacity = Float(clamp(options.fillOpacity, 0, 1))
        guard opacity > 0, area.contains(e.pixel), doc.selectionCoverage(e.pixel.x, e.pixel.y) > 0 else { return }
        let fill = Fill(layer: layer, format: format, bounds: doc.bounds, mask: destination)
        let render: @Sendable (IntPoint) -> Edit?
        let deferred: Bool
        if let destination, let mask = layer.mask {
            let paint = e.input?.foreground ?? ctx.foregroundColor
            render = { seed in
                let flood = FloodFill(area: area, selection: destination.selection, seed: seed,
                                      tolerance: Float(clamp(options.fillTolerance, 0, 255)) / 255)
                let reference = Int(mask.code(atDocument: seed))
                let coverage = flood.coverage(contiguous: options.fillContiguous, antialias: options.fillAntiAlias) { x, y in
                    let point = IntPoint(x: x + area.x, y: y + area.y)
                    return Float(abs(Int(mask.code(atDocument: point)) - reference)) / 65535
                }
                guard let hit = coverage.nonZeroBounds() else { return nil }
                var edited = layer
                let dirty = destination.render(into: &edited, in: hit.offset(by: area.origin),
                                               mode: options.fillBlendMode, opacity: opacity) { x, y in
                    paint.premultiplied * coverage.value(x - area.x, y - area.y)
                }
                guard dirty != nil else { return nil }
                return .mask(AreaPaintResult(destination: destination, layer: edited, dirty: dirty), paint)
            }
            deferred = true
        } else if let raster = layer.inkRaster {
            let ink = e.input?.ink ?? ctx.paintInk(format: format)
            let locked = layer.locks.contains(.transparency)
            render = { seed in
                let source = ink.resolved()
                guard source.alpha > 0 else { return nil }
                var result = raster
                if !options.fillSampleAllLayers, raster.tiles.isEmpty, doc.selection == nil {
                    let uniform = CMYKSample.clear.painted(with: source, coverage: opacity, format: format, locked: locked, erase: false)
                    guard uniform != .clear else { return nil }
                    result.fill(area, with: uniform)
                    return .inks(result, area, source)
                }
                let coverage = CMYKFillCoverage.make(in: doc, raster: raster, area: area, seed: seed, options: options)
                guard let hit = coverage.nonZeroBounds() else { return nil }
                let dirty = hit.offset(by: area.origin)
                result.paintFill(dirty, sample: source, opacity: opacity, selection: doc.selection, locked: locked,
                                 erase: false, coverage: { x, y in coverage.value(x - area.x, y - area.y) })
                guard result.revision != raster.revision else { return nil }
                return .inks(result, dirty, source)
            }
            deferred = area.area > 4096 || options.fillSampleAllLayers || ink.pending != nil
        } else {
            return
        }
        if deferred && ctx.supportsDeferredBrushCommit {
            pending = fill
            fill.worker = AreaPaintWorker(render: render, notify: { [weak self, weak fill, weak ctx] in
                guard let self, let fill, let ctx else { return }
                publish(fill, ctx)
            })
            fill.worker?.submit(e.pixel)
        } else if let result = render(e.pixel) {
            apply(result, to: fill, ctx)
        }
    }

    private func publish(_ fill: Fill, _ ctx: any ToolContext) {
        guard pending === fill, let result = fill.worker?.takeResult() else { return }
        pending = nil
        if let result { apply(result, to: fill, ctx) }
    }

    private func apply(_ edit: Edit, to fill: Fill, _ ctx: any ToolContext) {
        let doc = ctx.document
        let id = fill.layer.id
        guard doc.inkFormat == fill.format, doc.bounds == fill.bounds else { return }
        switch edit {
        case .inks(let raster, let dirty, let source):
            guard let live = doc.layer(id), let current = live.inkRaster, let original = fill.layer.inkRaster,
                  current.revision == original.revision, current.offset == original.offset,
                  live.canPaint, live.locks.contains(.transparency) == fill.layer.locks.contains(.transparency),
                  doc.isEffectivelyVisible(id) else { return }
            ctx.document.updateLayer(id) { $0.content = .inks(raster) }
            ctx.invalidate(dirty)
            ctx.commit("Paint Bucket", painting: .ink(source))
        case .mask(let result, let paint):
            guard let mask = fill.mask, mask.isCurrent(ctx, revision: mask.initialRevision), let dirty = result.dirty else { return }
            ctx.document.updateLayer(id) { result.image.apply(to: &$0) }
            ctx.invalidate(dirty)
            ctx.commit("Paint Bucket", painting: .color(paint))
        }
    }

    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) { commitPending(ctx) }

    func commitPending(_ ctx: any ToolContext) {
        guard let pending else { return }
        pending.worker?.drain()
        publish(pending, ctx)
    }

    func cancelPending(_ ctx: any ToolContext) { pending = nil }

    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape, hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }
}
