import ChromaCore
import CoreGraphics
import Synchronization

/// Conversion and painting commands shared by the Pen options and the Paths panel.
public enum PathOps {
    /// Rasterizes with nonzero winding, then feathers and combines the coverage with the prior selection.
    public static func selection(from path: VectorPath, canvas: IntSize, feather: Double, antiAlias: Bool,
                                 combining base: Selection?, mode: SelectionMode) -> Selection? {
        let mask = SelectionOps.rasterize(path.filledPath(in: IntRect(origin: .zero, size: canvas).cgRect), canvas: canvas, antiAlias: antiAlias, feather: feather, rule: .winding)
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
    @MainActor public static func stroke(_ path: VectorPath, in ctx: any ToolContext, with tool: ToolID,
                                        simulatePressure: Bool = false) {
        ctx.finishReleasedPaint()
        if let reason = strokeUnavailableReason(in: ctx.document, target: ctx.paintTarget, tool: tool) {
            ctx.showMessage(reason)
            return
        }
        if simulatePressure, let reason = pressureUnavailableReason(for: tool, options: ctx.options.paint) {
            ctx.showMessage(reason)
            return
        }
        let staged = PathPaintContext(ctx)
        let brush = BrushTool(id: tool)
        let continuous = usesExactPaint(staged.document.activeLayer, target: ctx.paintTarget)
            && continuousExactTools.contains(tool)
        var endpoint: ToolEvent?
        func startStroke(at event: ToolEvent) {
            if continuous, let endpoint { brush.breakPath(from: endpoint, to: event, staged) }
            else { brush.mouseDown(event, staged) }
            endpoint = event
        }
        let diameter: CGFloat
        if case .brush(let size) = brush.cursor(staged) { diameter = size } else { diameter = 5_000 }
        let area = (staged.document.selection?.bounds ?? staged.document.bounds).cgRect
            .insetBy(dx: -diameter, dy: -diameter)
        for subpath in path.subpaths {
            guard !staged.failed else { return }
            guard let first = subpath.anchors.first else { continue }
            if subpath.segmentCount == 0, area.contains(first.point) {
                let event = ToolEvent(location: first.point)
                startStroke(at: event)
                if !continuous { brush.mouseUp(event, staged) }
                continue
            }

            var last: ToolEvent?
            func paintChord(_ a: CGPoint, _ b: CGPoint, distance: CGFloat = 0, length: CGFloat = 0,
                            totalLength: CGFloat = 0) {
                guard let (start, end, lower, upper) = clipChord(a, b, to: area) else { return }
                func sample(at point: CGPoint, fraction: CGFloat) -> ToolEvent {
                    guard totalLength > 0 else { return ToolEvent(location: point) }
                    let t = clamp((distance + length * fraction) / totalLength, 0, 1)
                    let taper = t == 1 ? 0 : sin(.pi * t)
                    return ToolEvent(location: point, pressure: Float(taper * taper), isTablet: true)
                }
                if start != last?.location {
                    if !continuous, let last { brush.mouseUp(last, staged) }
                    guard !staged.failed else { return }
                    startStroke(at: sample(at: start, fraction: lower))
                }
                // Bound dabs per input. Extra pressure samples keep the taper smooth even on one long chord.
                let delta = end - start
                let steps = max(1, Int((pathLength(delta) / 64).rounded(.up)),
                                totalLength > 0 ? Int((128 * (upper - lower) * (length / totalLength)).rounded(.up)) : 1)
                for step in 1..<steps {
                    let fraction = CGFloat(step) / CGFloat(steps)
                    brush.extendPath(to: sample(at: start + delta * fraction,
                                                fraction: lower + (upper - lower) * fraction), staged)
                }
                let event = sample(at: end, fraction: upper)
                brush.extendPath(to: event, staged)
                last = event
                endpoint = event
            }

            if simulatePressure, !subpath.isClosed {
                // Measure the full contour before clipping so an off-canvas end cannot restart the taper.
                var chords: [(a: CGPoint, b: CGPoint, offset: CGFloat, length: CGFloat)] = []
                var length: CGFloat = 0
                for i in 0..<subpath.segmentCount {
                    subpath.segment(i).chords(tolerance: 0.2) { a, b, _, _ in
                        let step = pathLength(b - a)
                        guard step.isFinite else { return }
                        chords.append((a, b, length, step))
                        length += step
                    }
                }
                for chord in chords {
                    paintChord(chord.a, chord.b, distance: chord.offset, length: chord.length,
                               totalLength: length.isFinite ? length : 0)
                }
            } else {
                for i in 0..<subpath.segmentCount {
                    subpath.segment(i).chords(tolerance: 0.2, clippingTo: area) { a, b, _, _ in paintChord(a, b) }
                }
            }
            if let last, !continuous { brush.mouseUp(last, staged) }
        }
        if continuous, let endpoint { brush.mouseUp(endpoint, staged) }
        guard !staged.failed, let dirty = staged.dirty, staged.changed else { return }
        ctx.document = staged.document
        if let paint = staged.paint { ctx.commit("Stroke Path", painting: paint) } else { ctx.commit("Stroke Path") }
        ctx.invalidate(dirty)
    }

    /// Why this brush tip cannot make use of simulated pressure.
    public static func pressureUnavailableReason(for tool: ToolID, options: PaintOptions) -> String? {
        guard strokeTools.contains(tool) else { return "\(tool.displayName) can't stroke a path." }
        let settings = options.tip(for: tool).settings
        if settings.pressureControlsOpacity { return nil }
        guard settings.pressureControlsSize else { return "Turn on pressure controls for the brush." }
        return settings.diameter > 1 ? nil : "Size pressure has no effect on a 1 px brush."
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
        /// Whether the active pixel layer locks its transparency.
        public let preservesTransparency: Bool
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

        /// Why the preserve transparency option can't be changed.
        public var preserveTransparencyUnavailable: String? {
            if isMask { return "Layer masks have no transparency to preserve." }
            if preservesTransparency { return "The layer's transparency is locked." }
            return nil
        }

        /// Why Fill Path is unavailable on the active target.
        public var fill: String? { mode == .cmyk ? "Fill Path is unavailable for native CMYK plates." : targetReason }

        /// Why a Fill Path request with this transparency option cannot run.
        public func fill(preserveTransparency: Bool) -> String? {
            fill ?? (preserveTransparency && isMask ? preserveTransparencyUnavailable : nil)
        }

        /// Why Stroke Path is unavailable with this brush on the active target.
        public func stroke(with tool: ToolID) -> String? {
            if mode == .cmyk { return "Stroke Path is unavailable for native CMYK plates." }
            if !PathOps.strokeTools.contains(tool) { return "Stroke Path can't paint with \(tool.displayName)." }
            return tool.unavailableReason(mode: mode, depth: depth, exact16Reason: exactReason) ?? targetReason
                ?? tool.brushTargetUnavailableReason(isMask: isMask, preservesTransparency: preservesTransparency)
        }
    }

    /// Clips in parameter space before the brush engine builds dabs. Saved paths can extend far off the canvas.
    private static func clipChord(_ a: CGPoint, _ b: CGPoint, to bounds: CGRect) -> (CGPoint, CGPoint, CGFloat, CGFloat)? {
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
        return (lower == 0 ? a : a + delta * lower, upper == 1 ? b : a + delta * upper, lower, upper)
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
    private var cachedRegions: (revision: PaintDestination.Revision?, read: @Sendable (IntRect) throws -> PixelBuffer)?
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

    func paintCompositeRegions() -> @Sendable (IntRect) throws -> PixelBuffer {
        let revision = paintRevision
        if let cachedRegions, cachedRegions.revision == revision { return cachedRegions.read }
        let read = revision == initialRevision ? source.paintCompositeRegions() : paintCompositeRegions(for: document)
        cachedRegions = (revision, read)
        return read
    }

    func paintCompositeRegions(for snapshot: Document) -> @Sendable (IntRect) throws -> PixelBuffer {
        source.paintCompositeRegions(for: snapshot)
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
