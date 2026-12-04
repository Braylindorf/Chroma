import ChromaCore
import CoreGraphics

public extension ToolID {
    /// Why this tool can't be chosen in a document of `mode` and `depth`, or nil when it can. The palette, the
    /// shortcut keys and `EditorSession.setActiveTool` all ask this one function.
    func unavailableReason(mode: ColorMode, depth: BitDepth, exact16Reason: String? = nil) -> String? {
        if !isBuilt { return "\(displayName) isn't built yet." }
        if PathTools.contains(self) { return nil }
        if let exact16Reason {
            switch self {
            case .brush, .pencil, .eraser, .patternStamp, .gradient, .paintBucket, .backgroundEraser, .magicEraser: return nil
            case .dodge, .burn, .sponge, .cloneStamp, .blur, .sharpen: return nil
            case .healingBrush, .spotHealing, .smudge, .mixerBrush: return nil
            case .redEye, .colorReplacement: break
            case .move: return nil
            case .crop, .perspectiveCrop, .colorSampler, .eyedropper: return nil
            case .artboard, .slice, .sliceSelect: return nil
            case .text, .rectangle, .ellipse, .polygon, .line: return nil
            case .hand, .zoom, .rotateView, .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee,
                 .lasso, .polygonalLasso, .ruler, .magicWand, .quickSelection, .selectionBrush, .magneticLasso,
                 .objectSelection, .remove, .patch, .contentAwareMove: return nil
            default: return exact16Reason
            }
        }
        if mode == .grayscale || mode == .bitmap {
            switch self {
            case .redEye, .colorReplacement: return "\(displayName) requires a color document."
            default: break
            }
        }
        guard mode == .cmyk else { return nil }
        guard depth == .eight || depth == .sixteen else { return "CMYK requires 8 or 16 bits per channel." }
        switch self {
        case .brush, .pencil, .eraser, .eyedropper, .paintBucket, .move, .hand, .zoom, .rotateView,
             .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee,
             .lasso, .polygonalLasso, .magneticLasso, .selectionBrush, .objectSelection: return nil
        case .remove, .patch, .contentAwareMove: return "\(displayName) requires a non-CMYK document."
        case .crop: return InkOperation.crop.reason(mode: mode, depth: depth)
        // Annotation tools only mark up the document; samplers read real inks (`Document.mergedInks`).
        case .colorSampler, .ruler, .slice, .sliceSelect: return nil
        case .artboard: return "Artboards require an RGB-backed document."
        default: return "\(displayName) has no native CMYK implementation."
        }
    }
}

public extension ToolFactory {
    static func makeCMYK(_ id: ToolID) -> any Tool {
        if PathTools.contains(id) { return make(id) }
        return switch id {
        case .brush, .pencil, .eraser: CMYKBrush(id)
        case .eyedropper: CMYKEyedropper()
        case .paintBucket: CMYKBucket()
        case .move: CMYKMove()
        case .hand, .zoom, .rotateView, .rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee,
             .lasso, .polygonalLasso, .magneticLasso, .selectionBrush, .objectSelection: make(id)
        case .crop, .colorSampler, .ruler, .slice, .sliceSelect: make(id)
        case .remove, .patch, .contentAwareMove: UnavailableInkTool(id)
        default: UnavailableInkTool(id)
        }
    }
}

@MainActor private final class UnavailableInkTool: Tool {
    let id: ToolID
    init(_ id: ToolID) { self.id = id }
    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        ctx.showMessage(id.unavailableReason(mode: .cmyk, depth: ctx.document.bitDepth) ?? "Unavailable in CMYK.")
    }
}

@MainActor private final class CMYKMove: Tool {
    let id: ToolID = .move
    private struct Gesture {
        let start: IntPoint
        let layer: Layer
        let raster: CMYKRaster
        let selection: Selection?
        var delta = IntPoint.zero
    }
    private var gesture: Gesture?
    var hasPendingState: Bool { gesture != nil }
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .move }

    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {
        ctx.finishReleasedPaint()
        commitPending(ctx)
        let doc = e.inputDocument(ctx.document)
        guard let layer = doc.activeLayer, let raster = layer.inkRaster, !layer.locks.contains(.position)
        else { ctx.showMessage("Choose a position-unlocked CMYK pixel layer."); return }
        if doc.selection != nil, layer.locks.contains(.pixels) || layer.locks.contains(.transparency) {
            ctx.showMessage("Unlock pixels and transparency to move selected ink."); return
        }
        gesture = Gesture(start: e.pixel, layer: layer, raster: raster, selection: doc.selection)
    }
    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {
        guard var g = gesture else { return }
        let delta = e.pixel - g.start
        guard delta != g.delta else { return }
        g.delta = delta
        gesture = g
        if g.selection == nil {
            ctx.document.updateLayer(g.layer.id) { layer in
                layer.withInks { $0.offset = g.raster.offset + delta }
                layer.vectorMask = g.layer.vectorMask
                VectorMaskGeometry.translate(&layer, by: delta, linkedOnly: true)
                if let mask = g.layer.mask, mask.isLinked { layer.mask?.origin = mask.origin + delta }
            }
            ctx.invalidate(nil)
        } else { ctx.invalidateOverlay() }
    }
    func overlay(_ ctx: any ToolContext) -> [OverlayItem] {
        guard let g = gesture, let r = g.selection?.bounds, g.delta != .zero else { return [] }
        return [.rect(r.offset(by: g.delta).cgRect, .dashed)]
    }
    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) { mouseDragged(e, ctx); commitPending(ctx) }
    func commitPending(_ ctx: any ToolContext) {
        guard let g = gesture else { return }
        gesture = nil
        guard g.delta != .zero else { return }
        if let selection = g.selection, let from = selection.bounds {
            let to = from.offset(by: g.delta)
            var moved = g.raster
            moved.edit(from) { p, pixel in
                let weight = selection.coverage(p.x,p.y)
                guard weight > 0 else { return pixel }
                return pixel.painted(with: .clear, coverage: weight, format: g.raster.format, locked: false, erase: true)
            }
            moved.edit(to) { p, pixel in
                let source = p - g.delta
                let weight = selection.coverage(source.x,source.y)
                guard weight > 0 else { return pixel }
                let sample = g.raster.sample(at: source)
                if weight == 1, pixel.alpha == 0 { return sample }
                guard sample.alpha > 0 else { return pixel }
                return pixel.painted(with: sample, coverage: weight, format: g.raster.format, locked: false, erase: false)
            }
            ctx.document.updateLayer(g.layer.id) { $0.content = .inks(moved) }
            let clipped = to.intersection(ctx.document.bounds)
            var mask = GrayBuffer(size: ctx.document.size)
            for y in clipped.minY..<clipped.maxY {
                for x in clipped.minX..<clipped.maxX { mask[x,y] = selection.mask[x-g.delta.x,y-g.delta.y] }
            }
            let next = Selection(mask: mask, nonZeroWithin: clipped)
            ctx.document.selection = next.isEmpty ? nil : next
        }
        ctx.commit(g.selection == nil ? "Move Layer" : "Move Selection")
        ctx.invalidate(nil)
    }
    func cancelPending(_ ctx: any ToolContext) {
        guard gesture != nil else { return }
        gesture = nil
        ctx.revert()
    }
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool {
        keyDown(key, modifiers: modifiers, input: nil, ctx)
    }
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, input: CanvasGestureInput?, _ ctx: any ToolContext) -> Bool {
        if key == .escape, hasPendingState { cancelPending(ctx); return true }
        if key == .return, hasPendingState { commitPending(ctx); return true }
        guard !hasPendingState else { return false }
        let step = modifiers.contains(.shift) ? 10 : 1
        let delta: CGPoint
        switch key {
        case .up: delta = CGPoint(x: 0, y: -step)
        case .down: delta = CGPoint(x: 0, y: step)
        case .left: delta = CGPoint(x: -step, y: 0)
        case .right: delta = CGPoint(x: step, y: 0)
        default: return false
        }
        var down = ToolEvent(location: .zero), up = ToolEvent(location: delta)
        down.input = input
        up.input = input
        mouseDown(down, ctx)
        mouseUp(up, ctx)
        return true
    }
}
