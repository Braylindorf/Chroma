import ChromaCore
import CoreGraphics

@MainActor
public enum SelectionTools {
    /// Creates a tool in the selection, transform, crop, or navigation family.
    public static func make(_ id: ToolID) -> (any Tool)? {
        switch id {
        case .rectangularMarquee, .ellipticalMarquee: MarqueeTool(id: id)
        case .singleRowMarquee, .singleColumnMarquee: StripMarqueeTool(id: id)
        case .lasso, .polygonalLasso: LassoTool(id: id)
        case .magneticLasso: MagneticLassoTool()
        case .selectionBrush: SelectionBrushTool()
        case .objectSelection: ObjectSelectionTool()
        case .magicWand: WandTool()
        case .quickSelection: QuickSelectionTool()
        case .move: MoveTool()
        case .crop: CropTool()
        case .perspectiveCrop: PerspectiveCropTool()
        case .hand, .zoom: NavigationTool(id: id)
        case .rotateView: RotateViewTool()
        default: nil
        }
    }

    /// Selects the foreground instances in the visible image without switching tools.
    public static func selectSubject(in ctx: any ToolContext) {
        (ctx.tool(for: .objectSelection) as? ObjectSelectionTool)?.selectSubject(in: ctx)
    }

    /// Interrupts foreground analysis, including Select Subject while another tool is active.
    @discardableResult
    public static func cancelObjectAnalysis(in ctx: any ToolContext) -> Bool {
        guard let tool = ctx.pendingTool(for: .objectSelection) as? ObjectSelectionTool, tool.isAnalyzing else {
            return false
        }
        tool.cancelPending(ctx)
        return true
    }

    /// Whether the Move tool holds a pending Free Transform.
    public static func hasFreeTransform(_ ctx: any ToolContext) -> Bool {
        (ctx.pendingTool(for: .move) as? MoveTool)?.hasTransform ?? false
    }

    /// Advances the current transform handles to the sample shown by the canvas.
    public static func didPresentTransform(_ preview: TransformPreview, in ctx: any ToolContext) -> Bool {
        (ctx.tool(for: .move) as? MoveTool)?.didPresentTransform(preview) ?? false
    }

    /// Edit ▸ Free Transform (⌘T) switches to Move and starts a pending transform.
    public static func beginFreeTransform(_ ctx: any ToolContext) {
        if let reason = InkOperation.freeTransform.reason(mode: ctx.document.colorMode, depth: ctx.document.bitDepth) {
            ctx.showMessage(reason)
            return
        }
        if let move = ctx.tool(for: .move) as? MoveTool, move.hasTransform { return }
        ctx.selectTool(.move)
        guard let move = ctx.tool(for: .move) as? MoveTool else { return }
        move.beginTransform(ctx)
    }
}

public extension ToolModifiers {
    /// Space is a held chord for repositioning an in-progress marquee.
    static let space = ToolModifiers(rawValue: 1 << 4)
}

extension SelectionMode {
    init(starting modifiers: ToolModifiers, fallback: SelectionMode) {
        switch (modifiers.contains(.shift), modifiers.contains(.option)) {
        case (true, true): self = .intersect
        case (true, false): self = .add
        case (false, true): self = .subtract
        case (false, false): self = fallback
        }
    }
}

@MainActor
enum SelectionGesture {
    nonisolated static func combine(_ incoming: Selection, with base: Selection?, mode: SelectionMode) -> Selection? {
        guard let base else {
            // Nothing selected yet: replace/add give the new shape, subtract/intersect give nothing.
            return mode == .replace || mode == .add ? (incoming.isEmpty ? nil : incoming) : nil
        }
        if mode == .replace { return incoming.isEmpty ? nil : incoming }
        var result = base
        result.combine(incoming, mode: mode)
        return result.isEmpty ? nil : result
    }

    static func finish(_ selection: Selection?, in ctx: any ToolContext, name: String) {
        let previous = ctx.document.selection
        guard selection?.bounds != previous?.bounds || selection?.mask != previous?.mask else { return }
        publish(selection, in: ctx, name: name)
    }

    /// Records a known coverage change and schedules its display.
    static func publish(_ selection: Selection?, in ctx: any ToolContext, name: String) {
        let dirty = (ctx.document.selection?.bounds).union(selection?.bounds)
        ctx.document.selection = selection
        ctx.commit(name)
        // Only the marching ants change: redraw the area the old and new selections cover, not every layer.
        ctx.invalidate(dirty)
        ctx.invalidateOverlay()
    }

    /// Colors to match against: the composite, or the active layer read straight from its tiles. Nil (with
    /// a status message) when the active layer has no pixels to sample (a group or adjustment).
    static func colors(_ ctx: any ToolContext, allLayers: Bool) -> SelectionColors? {
        let exact = ctx.document.exact16BitEditingUnavailableReason != nil
        if exact { ctx.finishReleasedPaint() }
        let size = ctx.document.size
        guard !size.isEmpty else { return nil }
        if allLayers {
            guard exact else { return SelectionColors(ctx.compositeImage()) }
            do {
                guard let source = ctx.exactCompositeSource() else {
                    ctx.showMessage(ctx.document.exactCompositeReason ?? "Exact 16-bit composite sampling is unavailable.")
                    return nil
                }
                return SelectionColors(raster: try source(IntRect(size: size)), canvas: size)
            } catch {
                ctx.showMessage("Couldn’t sample the composite: \(error)")
                return nil
            }
        }
        guard let layer = ctx.document.activeLayer else { return nil }
        if case .solidColor(let color) = layer.content { return SelectionColors(fill: color, canvas: size, exact: exact) }
        guard let raster = layer.raster else {
            ctx.showMessage("“\(layer.name)” has no pixels to sample. Select a pixel layer or turn on Sample All Layers.")
            return nil
        }
        return SelectionColors(raster: raster, canvas: size)
    }
}

func closedPath(_ points: [CGPoint]) -> CGPath {
    let path = CGMutablePath()
    if !points.isEmpty {
        path.addLines(between: points)
        path.closeSubpath()
    }
    return path
}

func geometryLabel(_ size: CGSize, angle: Double? = nil) -> String {
    let dimensions = "W: \(Int(size.width.rounded())) px  H: \(Int(size.height.rounded())) px"
    return angle.map { dimensions + "  \(Int(($0 * 180 / .pi).rounded()))°" } ?? dimensions
}
