import ChromaCore
import CoreGraphics

package extension ToolContext {
    func allowsNewSelection() -> Bool {
        guard let reason = ImageOps.newMaskReason(document.size) else { return true }
        showMessage(reason)
        return false
    }
}

@MainActor
public enum SelectionTools {
    package static func finishSubmittedCrop(in ctx: any ToolContext) {
        (ctx.pendingTool(for: .crop) as? CropTool)?.finishSubmittedCrop(ctx)
        (ctx.pendingTool(for: .perspectiveCrop) as? PerspectiveCropTool)?.finishSubmittedCrop(ctx)
    }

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

    /// Select ▸ Grow and Similar: matches the visible image with the Magic Wand's tolerance, without switching tools.
    public static func matchSelection(similar: Bool, in ctx: any ToolContext) {
        (ctx.tool(for: .magicWand) as? WandTool)?.matchSelection(similar: similar, in: ctx)
    }

    /// Finishes a Magic Wand, Grow, Similar or Quick Selection match that still runs, so what comes next works with the
    /// selection it makes. `tool` keeps its own work.
    public static func finishMatches(in ctx: any ToolContext, sparing tool: ToolID? = nil) {
        for id in [ToolID.magicWand, .quickSelection] where id != tool { ctx.pendingTool(for: id)?.commitPending(ctx) }
    }

    /// Before Undo, Redo and a jump in the history: a released click or stroke that is still being matched is a step like
    /// any other, so it finishes. Undo drops one that is alone instead of waiting for it.
    public static func finishMatchesForHistory(in ctx: any ToolContext, undoing: Bool) {
        if let wand = ctx.pendingTool(for: .magicWand) as? WandTool, !undoing || wand.hasSeveralEdits { wand.commitPending(ctx) }
        (ctx.pendingTool(for: .quickSelection) as? QuickSelectionTool)?.finishReleased(undoing: undoing, ctx)
    }

    /// Whether the pointer is making a selection or dragging selected pixels, or Object Selection is still looking for its
    /// object. Finishing any of these can leave nothing selected.
    package static func isWorkingOnSelection(in ctx: any ToolContext) -> Bool {
        ToolID.allCases.contains { id in
            switch ctx.pendingTool(for: id) {
            case let tool as any QueuedSelectionTool: tool.hasLiveSelection
            case let tool as QuickSelectionTool: tool.isStroking
            case is ObjectSelectionTool: true
            case let tool as MoveTool: tool.isDraggingSelection(ctx)
            default: false
            }
        }
    }

    /// Cancels the newest Magic Wand click, Grow or Similar, even while another tool is active.
    @discardableResult
    public static func cancelMatch(in ctx: any ToolContext) -> Bool {
        ctx.pendingTool(for: .magicWand)?.keyDown(.escape, modifiers: [], ctx) ?? false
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

    /// The tool holding the open transform box: Move, or a path tool.
    private static func transformHost(_ ctx: any ToolContext) -> (any TransformHost)? {
        for id in [.move] + PathTools.ids {
            if let host = ctx.pendingTool(for: id) as? any TransformHost, host.openBox != nil { return host }
        }
        return nil
    }

    /// Disclosure changes the layer list without changing what an open transform acts on.
    package static func groupDisclosureDidChange(from previous: Int, in ctx: any ToolContext, update: (inout Document) -> Void) {
        transformHost(ctx)?.groupDisclosureDidChange(from: previous, to: ctx.structureRevision, update: update)
    }

    /// Whether a transform of layers has been applied with Return and its pixels are still being made.
    package static func isApplyingTransform(in ctx: any ToolContext) -> Bool {
        (ctx.pendingTool(for: .move) as? MoveTool)?.isApplyingTransform ?? false
    }

    /// Whether a Free Transform of layers or of a path is pending.
    public static func hasFreeTransform(_ ctx: any ToolContext) -> Bool { transformHost(ctx) != nil }

    /// What applying the open box would do, with a number still in its field taken in.
    package static func openTransform(in ctx: any ToolContext) -> OpenTransform { transformHost(ctx)?.openTransform(ctx) ?? .nothing }

    /// Applies the open box as one step. Nothing else that is pending ends with it.
    package static func applyOpenTransform(in ctx: any ToolContext) { transformHost(ctx)?.commitPending(ctx) }

    /// Advances the current transform handles to the sample shown by the canvas.
    public static func didPresentTransform(_ preview: TransformPreview, in ctx: any ToolContext) -> Bool {
        (ctx.tool(for: .move) as? MoveTool)?.didPresentTransform(preview) ?? false
    }

    /// The default manipulation of the open bounds, if there is one.
    public static func freeTransformMode(_ ctx: any ToolContext) -> TransformMode? {
        transformHost(ctx)?.openBox?.mode
    }

    /// The open box as numbers, for the options bar. It belongs to the tool and stays the same from box to box.
    public static func transformReadout(_ ctx: any ToolContext) -> TransformReadout? {
        transformHost(ctx)?.readout
    }

    /// Changes one number of the box it was entered for (`TransformReadout.box`). Another box ignores it.
    public static func enterTransformNumber(_ value: Double, for field: TransformField, box: UInt64, in ctx: any ToolContext) {
        transformHost(ctx)?.enter(value, for: field, box: box, ctx)
    }

    /// Reports a number being typed for a box, or nil once its field has put the old one back. Whatever happens to the
    /// box next takes it in first.
    public static func typeTransformNumber(_ value: Double?, for field: TransformField, box: UInt64, in ctx: any ToolContext) {
        transformHost(ctx)?.typing(value, for: field, box: box)
    }

    /// Puts the reference point on a corner, an edge or the middle of the open box.
    public static func setTransformReference(_ anchor: Anchor, box: UInt64, in ctx: any ToolContext) {
        transformHost(ctx)?.setReference(anchor, box: box, ctx)
    }

    /// Bends the open box by a preset, puts its grid back to rest, or leaves the grid as it is to be dragged.
    public static func setWarpStyle(_ style: WarpStyle, box: UInt64, in ctx: any ToolContext) {
        transformHost(ctx)?.setWarpStyle(style, box: box, ctx)
    }

    /// Edit ▸ Free Transform (⌘T) on layers switches to Move and starts a pending transform.
    public static func beginFreeTransform(_ ctx: any ToolContext) {
        beginFreeTransform(ctx, mode: nil)
    }

    /// Opens the transform bounds or changes how the next drag manipulates the open bounds.
    public static func beginFreeTransform(_ ctx: any ToolContext, mode: TransformMode?) {
        ctx.finishReleasedPaint()
        finishMatches(in: ctx)
        if let reason = layerTransformReason(in: ctx.document, mode: mode) {
            ctx.showMessage(reason)
            return
        }
        ctx.selectTool(.move)
        (ctx.tool(for: .move) as? MoveTool)?.beginTransform(ctx, mode: mode)
    }

    /// Shared menu, dispatch and tool reasons that do not need to read pixels.
    public static func layerTransformReason(in doc: Document, mode: TransformMode? = nil) -> String? {
        TransformTarget(mode).reason(in: doc)
    }

    /// Availability for a right-angle turn or the geometry of a previously committed transform.
    public static func repeatTransformReason(_ transform: TransformRepeat, in doc: Document,
                                             hardSelection: Bool? = nil) -> String? {
        let hard = doc.colorMode == .cmyk && transform.target == .permutation
            ? hardSelection ?? doc.selection?.isHardEdged : nil
        return transform.target.reason(in: doc, hardSelection: hard)
    }

    /// Flips retain their canvas-centered geometry and group behavior.
    public static func flipLayerReason(in doc: Document) -> String? {
        TransformTarget.canvasFlip.reason(in: doc)
    }

    /// A discrete turn changes the pending box when one is open.
    @discardableResult
    public static func turnOpenTransform(_ turn: LayerTurn, in ctx: any ToolContext) -> Bool {
        transformHost(ctx)?.turnTransform(turn, in: ctx) ?? false
    }

    /// Applies a transform as one history step. The caller resolves pending edits before applying it.
    public static func applyLayerTransform(_ operation: TransformRepeat, named name: String, in ctx: any ToolContext) {
        let doc = ctx.document
        let layers: TransformLayers
        do {
            let hard = doc.colorMode == .cmyk && operation.target == .permutation ? doc.selection?.isHardEdged : nil
            layers = try TransformLayers(doc, target: operation.target, hardSelection: hard)
        } catch {
            ctx.showMessage(error.reason)
            return
        }
        let selection = layers.selectionLayer == nil ? nil : doc.selection
        let regions = layers.members.map { $0.bounds(forCommand: true) }
        let bounds = layers.box(regions)
        guard let source = selection?.bounds ?? bounds, !source.isEmpty,
              selection == nil || bounds?.intersects(source) == true else {
            ctx.showMessage(selection == nil ? "The selected layers have no content to transform." : "The selection has no movable pixels.")
            return
        }
        let quad = operation.quad(in: source)
        guard let mapping = ImageMapping(source: source, quad: quad) else {
            ctx.showMessage("The transform does not fit these bounds.")
            return
        }
        if operation.warp != nil, let refusal = layers.warpRefusal(selection == nil ? regions : [], in: source) {
            ctx.showMessage(refusal.reason)
            return
        }
        if mapping.integerTranslation == .zero, operation.warp == nil { return }
        let canPermute = operation.warp == nil && PixelPermutation(mapping) != nil && selection?.isHardEdged != false
        var lifted: LiftedPixels?
        if let selection, let layer = layers.selectionLayer, !canPermute {
            let format = layer.raster?.surface.format ?? doc.pixelFormat
            guard let pixels = LiftedPixels(layer: layer, selection: selection, format: format) else {
                ctx.showMessage("The selection has no movable pixels.")
                return
            }
            lifted = pixels
        }
        let transform = FreeTransform(base: doc, layers: layers, source: source, lifted: lifted,
                                      regions: regions, preparePreview: false)
        if transform.apply(quad, warp: operation.warp ?? Warp(), in: ctx, interpolation: operation.interpolation, selection: selection,
                           preferPermutation: canPermute) {
            ctx.commitTransform(name, repeating: operation, exact: transform.appliedPermutation)
        }
    }

    /// Mirrors the selected layers around the canvas center and records a repeatable flip.
    public static func flipActiveLayer(in ctx: any ToolContext, horizontal: Bool) {
        let doc = ctx.document
        if let reason = flipLayerReason(in: doc) {
            ctx.showMessage(reason)
            return
        }
        guard let result = ImageOps.flippingLayers(doc, horizontal: horizontal) else {
            ctx.showMessage("The flip exceeds the supported raster or mask dimensions.")
            return
        }
        ctx.document = result
        ctx.commitTransform(horizontal ? "Flip Horizontal" : "Flip Vertical", repeating: .flip(horizontal: horizontal), exact: true)
        ctx.invalidate(nil)
        ctx.invalidateOverlay()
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

    /// Canvases up to this many pixels are matched inside the event, so a click answers at once. Larger ones go to the
    /// selection worker.
    nonisolated static let inlineColorArea = 512 * 512

    /// Colors to match against: the composite, or the active layer read straight from its tiles. The returned work builds
    /// them on the thread that calls it. Nil (with a status message) when the active layer has no pixels to sample (a
    /// group or adjustment).
    static func colors(_ ctx: any ToolContext, allLayers: Bool) -> (@Sendable () throws -> SelectionColors)? {
        let exact = ctx.document.exact16BitEditingUnavailableReason != nil
        if exact { ctx.finishReleasedPaint() }
        let size = ctx.document.size
        guard ctx.allowsNewSelection() else { return nil }
        if allLayers {
            guard exact else {
                let source: @Sendable () -> PixelBuffer
                if size.area <= inlineColorArea {
                    let image = ctx.compositeImage()
                    source = { image }
                } else {
                    source = ctx.paintCompositeSource()
                }
                return {
                    let image = source()
                    guard image.size == size else { throw SelectionSampleError(reason: "the image couldn’t be drawn") }
                    return SelectionColors(image)
                }
            }
            guard let source = ctx.exactCompositeSource() else {
                ctx.showMessage(ctx.document.exactCompositeReason ?? "Exact 16-bit composite sampling is unavailable.")
                return nil
            }
            return {
                do { return SelectionColors(raster: try source(IntRect(size: size)), canvas: size) }
                catch { throw SelectionSampleError(reason: "\(error)") }
            }
        }
        guard let layer = ctx.document.activeLayer else { return nil }
        let bounds = ctx.document.bounds
        if case .solidColor(let color) = layer.content { return { SelectionColors(fill: color, canvas: size, exact: exact) } }
        if case .gradientFill(let fill) = layer.content {
            let format: PixelFormat = exact ? .rgba16u : .rgba8
            return { SelectionColors(raster: fill.raster(in: bounds, for: layer, format: format), canvas: size) }
        }
        if case .patternFill(let fill) = layer.content {
            return { SelectionColors(raster: fill.raster(in: bounds, format: exact ? .rgba16u : .rgba8), canvas: size) }
        }
        guard let raster = layer.raster else {
            ctx.showMessage("“\(layer.name)” has no pixels to sample. Select a pixel layer or turn on Sample All Layers.")
            return nil
        }
        return { SelectionColors(raster: raster, canvas: size) }
    }
}

struct SelectionSampleError: Error, CustomStringConvertible {
    let reason: String
    var description: String { "Couldn’t sample the composite: \(reason)" }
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
