import ChromaCore
import CoreGraphics
import Synchronization

/// Conversion and painting commands shared by the Pen options and the Paths panel.
public enum PathOps {
    /// Rasterizes with nonzero winding, then feathers and combines the coverage with the prior selection.
    public static func selection(from path: VectorPath, canvas: IntSize, feather: Double, antiAlias: Bool,
                                 combining base: Selection?, mode: SelectionMode) -> Selection? {
        let mask = SelectionOps.rasterize(path.cgPath, canvas: canvas, antiAlias: antiAlias, feather: feather, rule: .winding)
        return SelectionGesture.combine(mask, with: base?.size == canvas ? base : nil, mode: mode)
    }

    /// Traces the 50% coverage edge, simplifying it to the requested tolerance in document pixels.
    public static func path(from selection: Selection, tolerance: Double) -> VectorPath {
        var subpaths: [Subpath] = []
        var points: [CGPoint] = []
        let error = tolerance.isFinite ? clamp(tolerance, 0.2, 10) : 2
        SelectionOps.outline(selection).applyWithBlock { element in
            switch element.pointee.type {
            case .moveToPoint, .addLineToPoint:
                points.append(element.pointee.points[0])
            case .closeSubpath:
                defer { points.removeAll(keepingCapacity: true) }
                guard let first = points.first, points.count > 2 else { return }
                let winding = contourWinding(points, mask: selection.mask)
                var reduced = PathFit.simplify(points + [first], tolerance: error)
                reduced.removeLast()
                if reduced.count < 3 { reduced = points }
                if winding < 0 { reduced.reverse() }
                subpaths.append(Subpath(anchors: reduced.map { PathAnchor($0) }, isClosed: true))
            default: break
            }
        }
        return VectorPath(name: "Work Path", subpaths: subpaths)
    }

    /// Fills path coverage on the active pixels or mask, clipped by the current pixel selection.
    @MainActor public static func fill(_ path: VectorPath, in ctx: any ToolContext, color: RGBA, opacity: Double,
                                      blendMode: BlendMode) {
        ctx.finishReleasedPaint()
        if let reason = fillUnavailableReason(in: ctx.document, target: ctx.paintTarget) { ctx.showMessage(reason); return }
        guard opacity.isFinite, opacity > 0, color.a > 0, let layer = ctx.document.activeLayer else { return }
        if usesExactPaint(layer, target: ctx.paintTarget) {
            fillExactPath(path.cgPath, in: ctx, layer: layer, color: color, opacity: Float(min(opacity, 1)), blendMode: blendMode)
            return
        }
        guard var area = selection(from: path, canvas: ctx.document.size, feather: 0,
                                   antiAlias: true, combining: nil, mode: .replace) else { return }
        if let base = ctx.document.selection { area.combine(base, mode: .intersect) }
        guard let dirty = area.bounds else { return }
        let canvas = ctx.document.size
        let color = ctx.document.constrainColor(color)
        let strength = Float(min(opacity, 1))
        if ctx.paintTarget == .mask, layer.mask != nil {
            guard let destination = PaintDestination(ctx, selection: area, allowsExact16: true) else { return }
            let pigment = color.premultiplied
            var changed: IntRect?
            ctx.document.updateLayer(layer.id) {
                changed = destination.render(into: &$0, in: dirty, mode: blendMode, opacity: strength) { _, _ in pigment }
            }
            guard let changed else { return }
            ctx.commit("Fill Path", painting: .color(color))
            ctx.invalidate(changed)
            return
        }
        let preserveTransparency = layer.locks.contains(.transparency)
        let originalRevision = layer.raster?.surface.storageRevision
        ctx.document.updateLayer(layer.id) { layer in
            layer.withPixels {
                PixelOps.fill(&$0, canvas: canvas, selection: area, color: color, opacity: strength,
                              blendMode: blendMode, preserveTransparency: preserveTransparency)
            }
        }
        guard ctx.document.layer(layer.id)?.raster?.surface.storageRevision != originalRevision else { return }
        ctx.commit("Fill Path", painting: .color(color))
        ctx.invalidate(dirty)
    }

    @MainActor private static func fillExactPath(_ path: CGPath, in ctx: any ToolContext, layer: Layer, color: RGBA,
                                                opacity: Float, blendMode: BlendMode) {
        guard let destination = PaintDestination(ctx, allowsExact16: true) else { return }
        let bounds = path.boundingBoxOfPath.insetBy(dx: -1, dy: -1).intersection(destination.selectionBounds.cgRect)
        guard !bounds.isEmpty, !bounds.isNull else { return }
        let area = IntRect(enclosing: bounds)
        let pigment = ctx.document.constrainColor(color).premultiplied
        var result = layer
        var dirty: IntRect?
        for y in stride(from: area.minY, to: area.maxY, by: Tile.size) {
            for x in stride(from: area.minX, to: area.maxX, by: Tile.size) {
                let band = IntRect(x: x, y: y, width: min(Tile.size, area.maxX - x), height: min(Tile.size, area.maxY - y))
                guard let coverage = Exact16VectorRasterizer.drawBand(band, colorSpace: .init(name: CGColorSpace.sRGB)
                        ?? CGColorSpaceCreateDeviceRGB(), { context in
                    context.addPath(path)
                    context.setFillColor(gray: 1, alpha: 1)
                    context.fillPath(using: .winding)
                }) else { return }
                let changed = coverage.withUnsafeBufferPointer { mask in
                    destination.render(into: &result, in: band, mode: blendMode, opacity: opacity) { px, py in
                        pigment * mask[(py - y) * band.width + px - x].w
                    }
                }
                dirty = dirty.union(changed)
            }
        }
        guard let dirty else { return }
        ctx.document.updateLayer(layer.id) { $0 = result }
        ctx.commit("Fill Path", painting: .color(color))
        ctx.invalidate(dirty)
    }

    private static func usesExactPaint(_ layer: Layer?, target: PaintTarget) -> Bool {
        if target == .mask, let mask = layer?.mask { return mask.is16Bit }
        return layer?.raster?.surface.format == .rgba16u
    }

    /// Reason Fill Path cannot paint on the current target.
    public static func fillUnavailableReason(in document: Document, target: PaintTarget = .pixels) -> String? {
        PaintAvailability(in: document, target: target).fill
    }

    /// Brush tools that can stroke a path without a separately placed source point.
    public static let strokeTools: [ToolID] = [
        .brush, .pencil, .eraser, .patternStamp, .spotHealing, .colorReplacement, .backgroundEraser,
        .blur, .sharpen, .smudge, .dodge, .burn, .sponge
    ]

    /// These tools can accumulate all contours against one exact baseline.
    private static let continuousExactTools: Set<ToolID> = [.brush, .pencil, .eraser]

    /// Strokes each subpath with the chosen paint tool and records the result as one edit.
    @MainActor public static func stroke(_ path: VectorPath, in ctx: any ToolContext, with tool: ToolID) {
        ctx.finishReleasedPaint()
        if let reason = strokeUnavailableReason(in: ctx.document, target: ctx.paintTarget, tool: tool) {
            ctx.showMessage(reason)
            return
        }
        let staged = PathPaintContext(ctx)
        let brush = BrushTool(id: tool)
        let continuous = usesExactPaint(staged.document.activeLayer, target: ctx.paintTarget)
            && continuousExactTools.contains(tool)
        var endpoint: CGPoint?
        func startStroke(at point: CGPoint) {
            if continuous, let endpoint { brush.breakPath(from: endpoint, to: point, staged) }
            else { brush.mouseDown(ToolEvent(location: point), staged) }
            endpoint = point
        }
        let diameter: CGFloat
        if case .brush(let size) = brush.cursor(staged) { diameter = size } else { diameter = 5_000 }
        let area = (staged.document.selection?.bounds ?? staged.document.bounds).cgRect
            .insetBy(dx: -diameter, dy: -diameter)
        for subpath in path.subpaths {
            guard !staged.failed else { return }
            guard let first = subpath.anchors.first else { continue }
            if subpath.segmentCount == 0, area.contains(first.point) {
                startStroke(at: first.point)
                if !continuous { brush.mouseUp(ToolEvent(location: first.point), staged) }
                continue
            }
            var last: CGPoint?
            for i in 0..<subpath.segmentCount {
                subpath.segment(i).chords(tolerance: 0.2, clippingTo: area) { a, b, _, _ in
                    guard let (start, end) = clipChord(a, b, to: area) else { return }
                    if start != last {
                        if !continuous, let last { brush.mouseUp(ToolEvent(location: last), staged) }
                        guard !staged.failed else { return }
                        startStroke(at: start)
                    }
                    // Bound the number of dabs emitted by a single input even on long straight segments.
                    let delta = end - start
                    let steps = max(1, Int((pathLength(delta) / 64).rounded(.up)))
                    for step in 1..<steps {
                        brush.extendPath(to: start + delta * (CGFloat(step) / CGFloat(steps)), staged)
                    }
                    brush.extendPath(to: end, staged)
                    last = end
                    endpoint = end
                }
            }
            if let last, !continuous { brush.mouseUp(ToolEvent(location: last), staged) }
        }
        if continuous, let endpoint { brush.mouseUp(ToolEvent(location: endpoint), staged) }
        guard !staged.failed, let dirty = staged.dirty, staged.changed else { return }
        ctx.document = staged.document
        if let paint = staged.paint { ctx.commit("Stroke Path", painting: paint) } else { ctx.commit("Stroke Path") }
        ctx.invalidate(dirty)
    }

    /// Reason Stroke Path cannot use the requested brush on the current target.
    public static func strokeUnavailableReason(in document: Document, target: PaintTarget, tool: ToolID) -> String? {
        PaintAvailability(in: document, target: target).stroke(with: tool)
    }

    /// The engine's target checks, captured as observable facts for the Paths panel.
    public struct PaintAvailability: Equatable, Sendable {
        private let mode: ColorMode
        private let depth: BitDepth
        private let targetReason: String?
        private let isMask: Bool
        private let preservesTransparency: Bool
        private let exactReason: String?

        /// Captures the active paint target and its locks, visibility and document mode.
        public init(in document: Document, target: PaintTarget) {
            mode = document.colorMode
            depth = document.bitDepth
            let layer = document.activeLayer
            isMask = target == .mask && layer?.mask != nil
            preservesTransparency = !isMask && layer?.locks.contains(.transparency) == true
            exactReason = document.exact16BitEditingUnavailableReason
            targetReason = PaintDestination.unavailableReason(in: document, layer: layer, isMask: isMask,
                                                              paintBounds: PaintDestination.paintBounds(in: document), allowsExact16: true)
        }

        /// Why Fill Path is unavailable on the active target.
        public var fill: String? { mode == .cmyk ? "Fill Path is unavailable for native CMYK plates." : targetReason }

        /// Why Stroke Path is unavailable with this brush on the active target.
        public func stroke(with tool: ToolID) -> String? {
            if mode == .cmyk { return "Stroke Path is unavailable for native CMYK plates." }
            if !PathOps.strokeTools.contains(tool) { return "Stroke Path can't paint with \(tool.displayName)." }
            return tool.unavailableReason(mode: mode, depth: depth, exact16Reason: exactReason) ?? targetReason
                ?? tool.brushTargetUnavailableReason(isMask: isMask, preservesTransparency: preservesTransparency)
        }
    }

    /// Clips in parameter space before the brush engine builds dabs. Saved paths can extend far off the canvas.
    private static func clipChord(_ a: CGPoint, _ b: CGPoint, to bounds: CGRect) -> (CGPoint, CGPoint)? {
        let delta = b - a
        guard delta.x.isFinite, delta.y.isFinite else { return nil }
        var lower: CGFloat = 0, upper: CGFloat = 1
        for (p, q) in [(-delta.x, a.x - bounds.minX), (delta.x, bounds.maxX - a.x),
                       (-delta.y, a.y - bounds.minY), (delta.y, bounds.maxY - a.y)] {
            if p < 0 { lower = max(lower, q / p) }
            else if p > 0 { upper = min(upper, q / p) }
            else if q < 0 { return nil }
        }
        guard lower <= upper else { return nil }
        return (lower == 0 ? a : a + delta * lower, upper == 1 ? b : a + delta * upper)
    }

    // Marching squares supplies unoriented contours. Put covered samples on the same side of every
    // contour so holes keep their opposite winding when the path is filled again.
    private static func contourWinding(_ points: [CGPoint], mask: GrayBuffer) -> CGFloat {
        func sample(_ point: CGPoint) -> CGFloat {
            let x = Int(floor(point.x - 0.5)), y = Int(floor(point.y - 0.5))
            let u = point.x - CGFloat(x) - 0.5, v = point.y - CGFloat(y) - 0.5
            return (CGFloat(mask[x, y]) * (1 - u) + CGFloat(mask[x + 1, y]) * u) * (1 - v)
                + (CGFloat(mask[x, y + 1]) * (1 - u) + CGFloat(mask[x + 1, y + 1]) * u) * v
        }
        var score: CGFloat = 0
        for i in points.indices {
            let a = points[i], b = points[(i + 1) % points.count]
            let direction = pathUnit(b - a)
            let normal = CGPoint(x: -direction.y, y: direction.x) * 0.5
            let middle = (a + b) * 0.5
            score += (sample(middle + normal) - sample(middle - normal)) * pathLength(b - a)
        }
        return score
    }
}

/// Runs the ordinary brush gesture against a private document, collecting its subpath commits.
@MainActor private final class PathPaintContext: ToolContext {
    var document: Document
    private(set) var committedDocument: Document
    var foregroundColor: RGBA
    var backgroundColor: RGBA
    var options: ToolOptions
    var viewport: Viewport
    let viewSize: CGSize
    let paintTarget: PaintTarget
    var paintPattern: Pattern? { source.paintPattern }
    private(set) var dirty: IntRect?
    private(set) var changed = false
    /// The color the contours were painted with, when the brush lays one down.
    private(set) var paint: UsedPaint?
    private let source: any ToolContext
    private let isMask: Bool
    private let initialRevision: PaintDestination.Revision?
    private var cachedPaint: (revision: PaintDestination.Revision?, composite: PathPaintComposite)?
    private var reportedFailure = false
    var failed: Bool { reportedFailure || cachedPaint?.composite.failed == true }

    private var paintRevision: PaintDestination.Revision? {
        PaintDestination.Revision(document.activeLayer, isMask: isMask)
    }

    init(_ source: any ToolContext) {
        self.source = source
        document = source.document
        committedDocument = source.document
        foregroundColor = source.foregroundColor
        backgroundColor = source.backgroundColor
        options = source.options
        viewport = source.viewport
        viewSize = source.viewSize
        paintTarget = source.paintTarget
        isMask = paintTarget == .mask && document.activeLayer?.mask != nil
        initialRevision = PaintDestination.Revision(document.activeLayer, isMask: isMask)
    }

    func commit(_ actionName: String) { committedDocument = document; changed = true }
    func commit(_ actionName: String, painting paint: UsedPaint) { commit(actionName); self.paint = paint }
    func revert() { document = committedDocument }
    func invalidate(_ documentRect: IntRect?) { dirty = dirty.union(documentRect ?? document.bounds) }
    func invalidateOverlay() {}
    func compositeImage() -> PixelBuffer { paintCompositeSource()() }

    func paintCompositeSource() -> @Sendable () -> PixelBuffer {
        // Only the paint target changes during this command. A contour that leaves it
        // untouched can share the previous worker's flattened image.
        let revision = paintRevision
        if let cachedPaint, cachedPaint.revision == revision {
            return { cachedPaint.composite.image() }
        }
        let render = revision == initialRevision ? source.paintCompositeSource() : paintCompositeSource(for: document)
        let composite = PathPaintComposite(render: render)
        cachedPaint = (revision, composite)
        return { composite.image() }
    }

    func paintCompositeSource(for snapshot: Document) -> @Sendable () -> PixelBuffer {
        source.paintCompositeSource(for: snapshot)
    }

    func exactCompositeSource() -> (@Sendable (IntRect) throws -> RasterContent)? {
        if paintRevision == initialRevision { return source.exactCompositeSource() }
        return exactCompositeSource(for: document)
    }

    func exactCompositeSource(for snapshot: Document) -> (@Sendable (IntRect) throws -> RasterContent)? {
        source.exactCompositeSource(for: snapshot)
    }

    func retouchCompositeSource() -> @Sendable () throws -> any CompositeBandSource {
        if paintRevision == initialRevision { return source.retouchCompositeSource() }
        return retouchCompositeSource(for: document)
    }

    func retouchCompositeSource(for snapshot: Document) -> @Sendable () throws -> any CompositeBandSource {
        source.retouchCompositeSource(for: snapshot)
    }

    func contentAwareCompositeSource() -> @Sendable (IntRect) throws -> [SIMD4<Float>] {
        contentAwareCompositeSource(for: document)
    }

    func contentAwareCompositeSource(for snapshot: Document) -> @Sendable (IntRect) throws -> [SIMD4<Float>] {
        source.contentAwareCompositeSource(for: snapshot)
    }

    func sampleCompositeColor(_ snapshot: Document, in region: IntRect) throws -> RGBA? {
        try source.sampleCompositeColor(snapshot, in: region)
    }

    func foregroundAnalysisSource() -> ForegroundAnalysisSource? { source.foregroundAnalysisSource() }
    func beginTextEditing(layerID: LayerID) {}
    func showMessage(_ text: String) {
        reportedFailure = true
        source.showMessage(text)
    }
    func selectTool(_ id: ToolID) {}
}

/// Lazily renders one immutable paint snapshot on the worker that first needs it.
private final class PathPaintComposite: Sendable {
    private let cached = Mutex<PixelBuffer?>(nil)
    private let render: @Sendable () -> PixelBuffer

    init(render: @escaping @Sendable () -> PixelBuffer) { self.render = render }

    var failed: Bool { cached.withLock { $0?.size.isEmpty == true } }

    func image() -> PixelBuffer {
        cached.withLock { image in
            if let image { return image }
            let result = render()
            image = result
            return result
        }
    }
}
