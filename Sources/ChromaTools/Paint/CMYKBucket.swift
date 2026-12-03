import ChromaCore
import Dispatch

/// Exact five-code flood. A run frontier and one byte per visited pixel bound memory on wide fills.
@MainActor final class CMYKBucket: Tool {
    let id: ToolID = .paintBucket
    private var worker: AreaPaintWorker<IntPoint, CMYKRaster?>?
    private var layerID: LayerID?
    private var revision: UInt64 = 0
    private var dirty = IntRect.zero
    private var ink: PaintInk?
    var hasPendingState: Bool { worker != nil }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        let d = e.inputDocument(ctx.document), paint = (e.input?.options ?? ctx.options).paint
        guard let l = d.activeLayer, l.canPaint, d.isEffectivelyVisible(l.id), let original = l.inkRaster, (e.input?.target ?? ctx.paintTarget) == .pixels else {
            ctx.showMessage("Choose an unlocked CMYK pixel layer."); return
        }
        guard paint.fillBlendMode == .normal, paint.fillTolerance == 0, !paint.fillSampleAllLayers, !paint.fillAntiAlias else {
            ctx.showMessage("CMYK bucket requires Normal mode, zero tolerance, current layer and anti-alias off.")
            return
        }
        let area = (d.selection?.bounds ?? d.bounds).intersection(d.bounds)
        let locked = l.locks.contains(.transparency), opacity = Float(clamp(paint.fillOpacity, 0, 1))
        guard area.contains(e.pixel), d.selectionCoverage(e.pixel.x,e.pixel.y) > 0, opacity > 0 else { return }
        let ink = e.input?.ink ?? ctx.paintInk(format: original.format)
        let match = original.sample(at: e.pixel)
        let selection = d.selection, contiguous = paint.fillContiguous
        let render: @Sendable (IntPoint) -> CMYKRaster? = { seed in
            let sample = ink.resolved()
            guard match.painted(with: sample, coverage: opacity, format: original.format, locked: locked, erase: false) != match else { return nil }
            var result = original
            if original.tiles.isEmpty, selection == nil {
                let uniform = CMYKSample.clear.painted(with: sample, coverage: opacity, format: original.format, locked: locked, erase: false)
                result.fill(area, with: uniform)
                return result
            }
            let coverage = contiguous ? Self.flood(original, selection: selection, seed: seed, inside: area, match: match) : nil
            result.edit(area) { p, old in
                guard old == match, coverage?[p.x-area.x, p.y-area.y] != 0 else { return old }
                return old.painted(with: sample, coverage: opacity * (selection?.coverage(p.x,p.y) ?? 1),
                                   format: original.format, locked: locked, erase: false)
            }
            return result
        }
        layerID = l.id
        revision = original.revision
        dirty = area
        self.ink = ink
        if (area.area > 4096 || ink.pending != nil), ctx.supportsDeferredBrushCommit {
            worker = AreaPaintWorker(render: render, notify: { [weak self, weak ctx] in
                guard let self, let ctx, let result = worker?.takeResult() else { return }
                apply(result, ctx)
            })
            worker?.submit(e.pixel)
        } else { apply(render(e.pixel), ctx) }
    }

    nonisolated private static func flood(_ raster: CMYKRaster, selection: Selection?, seed: IntPoint,
                                          inside area: IntRect, match: CMYKSample) -> GrayBuffer {
        var mask = GrayBuffer(size: area.size)
        func available(_ x: Int, _ y: Int) -> Bool {
            mask[x-area.x,y-area.y] == 0 && (selection?.coverage(x,y) ?? 1) > 0 && raster.sample(at: .init(x: x,y: y)) == match
        }
        func grow(_ x: Int, _ y: Int) -> IntRect? {
            guard available(x,y) else { return nil }
            var left = x, right = x
            while left > area.minX && available(left-1,y) { left -= 1 }
            while right < area.maxX-1 && available(right+1,y) { right += 1 }
            for i in left...right { mask[i-area.x,y-area.y] = 255 }
            return IntRect(x: left,y: y,width: right-left+1,height: 1)
        }
        var runs = grow(seed.x, seed.y).map { [$0] } ?? []
        while let r = runs.popLast() {
            for y in [r.y-1,r.y+1] where y >= area.minY && y < area.maxY {
                var x = r.x
                while x < r.maxX {
                    if let next = grow(x,y) { runs.append(next); x = next.maxX }
                    else { x += 1 }
                }
            }
        }
        return mask
    }

    private func apply(_ raster: CMYKRaster?, _ ctx: any ToolContext) {
        worker = nil
        guard let raster, let id = layerID, ctx.document.layer(id)?.inkRaster?.revision == revision else { return }
        ctx.document.updateLayer(id) { $0.content = .inks(raster) }
        ctx.invalidate(dirty)
        if let ink { ctx.commit("Paint Bucket", painting: .ink(ink.resolved())) } else { ctx.commit("Paint Bucket") }
    }

    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) { commitPending(ctx) }
    func commitPending(_ ctx: any ToolContext) {
        worker?.drain()
        if let result = worker?.takeResult() { apply(result, ctx) }
    }
    func cancelPending(_ ctx: any ToolContext) { worker?.cancel(); worker = nil }
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        guard key == .escape && hasPendingState else { return false }
        cancelPending(ctx)
        return true
    }
}
