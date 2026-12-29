// CONTRACT. Add new members with default implementations only.
import ChromaCore
import CoreGraphics
import Dispatch
import Synchronization

public struct ToolModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let shift = ToolModifiers(rawValue: 1 << 0)
    public static let option = ToolModifiers(rawValue: 1 << 1)
    public static let command = ToolModifiers(rawValue: 1 << 2)
    public static let control = ToolModifiers(rawValue: 1 << 3)
}

/// A pointer event already converted to document space.
public struct ToolEvent: Sendable {
    /// Native gesture intent, shared by all samples of a stroke.
    public var input: CanvasGestureInput?
    /// Document pixel coordinates (fractional; pixel centers are at +0.5).
    public var location: CGPoint
    /// Same point in view coordinates (points, y-down) for screen-space hit testing of handles.
    public var viewLocation: CGPoint
    /// 0…1. Mouse events report 1.
    public var pressure: Float
    /// The way the pen leans in document space (y down), and how far: 0 upright, 1 the most it reports. Zero for mice.
    public var tilt: CGPoint
    public var modifiers: ToolModifiers
    public var clickCount: Int
    /// Seconds (monotonic).
    public var timestamp: Double
    public var isTablet: Bool

    public init(location: CGPoint, viewLocation: CGPoint = .zero, pressure: Float = 1, tilt: CGPoint = .zero,
                modifiers: ToolModifiers = [], clickCount: Int = 1, timestamp: Double = 0, isTablet: Bool = false) {
        self.location = location; self.viewLocation = viewLocation; self.pressure = pressure; self.tilt = tilt
        self.modifiers = modifiers; self.clickCount = clickCount; self.timestamp = timestamp; self.isTablet = isTablet
    }
    public var pixel: IntPoint { location.intPoint }
}

public enum ToolKey: Sendable, Equatable {
    case `return`, escape, delete, tab
    case up, down, left, right
    case character(String)

    /// Arrow nudge in document pixels, independent of the view transform.
    func nudgeDelta(modifiers: ToolModifiers) -> IntPoint? {
        let step = modifiers.contains(.shift) ? 10 : 1
        switch self {
        case .left: return IntPoint(x: -step, y: 0)
        case .right: return IntPoint(x: step, y: 0)
        case .up: return IntPoint(x: 0, y: -step)
        case .down: return IntPoint(x: 0, y: step)
        default: return nil
        }
    }
}

public enum ToolCursor: Sendable, Equatable {
    case arrow, crosshair, hand, closedHand, move, text, eyedropper, zoomIn, zoomOut, notAllowed
    case rotate, resizeHorizontal, resizeVertical, resizeDownRight, resizeUpRight
    case pen, penAdd, penDelete, penClose, convertPoint, directSelection
    /// Circle outline of `diameter` document pixels (the canvas scales it by zoom), plus a crosshair when tiny.
    case brush(diameter: Double)
    case none
}

/// The shape of a brush's outline. Its long side is the diameter that `ToolCursor.brush` and `OverlayItem.brushOutline` give.
public struct BrushOutlineShape: Sendable, Equatable {
    /// Degrees from the document's x axis to the long axis, clockwise on the page.
    public var angle: Double
    /// The short axis as a fraction of the long one.
    public var roundness: Double
    public var isSquare: Bool

    public init(angle: Double = 0, roundness: Double = 1, isSquare: Bool = false) {
        self.angle = angle; self.roundness = roundness; self.isSquare = isSquare
    }
    public static let circle = Self()
}

public enum OverlayStyle: Sendable, Equatable {
    /// 1-pt line with a contrasting halo, solid.
    case solid
    /// Dashed outline (in-progress marquee, crop box, lasso).
    case dashed
    /// Thin guide line in the accent color (smart guides, gradient line).
    case accent
    /// Darkened area (crop shield). Fill only.
    case shield
}

/// Vector feedback drawn above the canvas. Geometry is in document coordinates unless noted;
/// the canvas maps it through the viewport and keeps line widths at screen size.
public enum OverlayItem: @unchecked Sendable {
    case path(CGPath, OverlayStyle)
    /// Active path geometry and its selected anchors.
    case pathGeometry(VectorPath, selected: Set<PathAnchorIndex>)
    /// Temporary geometry for the Pen's rubber band or the Freeform Pen trace.
    case pathPreview(CGPath)
    case rect(CGRect, OverlayStyle)
    /// Square transform/crop handles drawn at a fixed screen size.
    case handles([CGPoint])
    /// A brush footprint circle at `center` with `diameter` in document pixels.
    case brushOutline(center: CGPoint, diameter: Double)
    /// Transient feedback for a selection brush stroke.
    case selectionStroke(points: [CGPoint], diameter: Double, subtracting: Bool)
    /// Small label near a document point (e.g. "W: 120 px  H: 80 px", "45°").
    case label(String, at: CGPoint)
    /// A line segment with an end dot (gradient tool, clone source offset).
    case line(from: CGPoint, to: CGPoint, OverlayStyle)
    /// Crosshair marker (clone source point).
    case crosshair(CGPoint)
}

/// Where pixel tools paint: the active layer's pixels, or its layer mask (grayscale: paint luma of the color).
public enum PaintTarget: String, Sendable, Equatable { case pixels, mask }

/// What a tool can see and change. The UI's `EditorSession` implements it; tests use a mock.
@MainActor
public protocol ToolContext: AnyObject {
    /// Device pixels per view point, for zoom stepping.
    var canvasBackingScale: Double { get }
    /// The live document. Mutate it freely during a gesture; call `commit` when the action is done.
    var document: Document { get set }
    /// The document as of the last commit (before the current gesture's edits).
    var committedDocument: Document { get }
    var foregroundColor: RGBA { get set }
    var backgroundColor: RGBA { get set }
    var options: ToolOptions { get set }
    var viewport: Viewport { get set }
    /// Canvas view size in points.
    var viewSize: CGSize { get }
    /// Whether paint tools edit the active layer's pixels or its mask (set by clicking thumbnails in the Layers panel).
    var paintTarget: PaintTarget { get }
    /// Whether the context resolves outstanding paint before undo and document edits.
    /// A context must provide those barriers before opting in to deferred strokes and fills.
    var supportsDeferredBrushCommit: Bool { get }

    /// Records a history step named `actionName` from the current document.
    func commit(_ actionName: String)
    /// Records a transform and makes its geometry available to Transform Again.
    func commitTransform(_ actionName: String, repeating transform: TransformRepeat, exact: Bool)
    /// Records a step that put `paint` on the document, so the interface can offer that color again. Tools pass the
    /// color they captured when the gesture started: the swatch can change before a released stroke commits.
    func commit(_ actionName: String, painting paint: UsedPaint)
    /// Takes back the current history step when that is the one that added `layer`, leaving it to Redo. Returns
    /// false, changing nothing, when the layer came with an earlier step or the context keeps no history.
    func takeBackStep(adding layer: LayerID) -> Bool
    /// Restores `document` to `committedDocument` (Escape mid-gesture).
    func revert()
    /// Pixels changed in this document rect (nil = all). Schedules a redraw.
    func invalidate(_ documentRect: IntRect?)
    /// The event that produced these pixels, in seconds of system uptime. Zero for generated paint.
    func invalidatePaint(_ rect: IntRect, timestamp: Double)
    /// Shows a provisional stroke segment in the canvas without updating the document.
    var supportsBrushPreview: Bool { get }
    func previewBrush(_ raster: RasterContent, layer: LayerID, dirty: IntRect, timestamp: Double)
    /// Sends a display-only transform sample. Returns false for contexts without a preview renderer.
    func setTransformPreview(_ preview: TransformPreview?) -> Bool
    /// Overlay items changed; the canvas asks the active tool for `overlay(_:)` again.
    func invalidateOverlay()
    /// Only the brush footprint moved or changed shape. Other overlay items remain valid.
    func invalidateBrushOutline(for tool: ToolID)
    /// Publish completed paint gestures before a tool takes a pixel snapshot.
    func finishReleasedPaint()
    /// Flattened visible image for "sample all layers" (cached by the session between edits).
    func compositeImage() -> PixelBuffer
    /// Averages visible composited pixels in a small region of a captured document at working precision.
    func sampleCompositeColor(_ snapshot: Document, in region: IntRect) throws -> RGBA?
    /// Captures `sampleCompositeColor` for a worker, which calls the returned work from one thread at a time. A context
    /// that provides it calls `PaintTools.finishColorSamples(in:)` before anything uses or replaces the swatches.
    /// Nil samples inside the event.
    func compositeColorSampler(for snapshot: Document) -> (@Sendable (IntRect) throws -> RGBA?)?
    /// Changes at every write to a swatch, even of the same color, so that a late sample can tell the person has chosen
    /// a color since. The swatches are shared by every open document.
    func swatchRevision(background: Bool) -> Int
    /// The swatch as the app keeps it. `foregroundColor` and `backgroundColor` convert to the document's color mode both ways,
    /// so a tool that takes its own change back reads and writes the swatch here. Default: those colors.
    func storedSwatch(background: Bool) -> RGBA
    func restoreSwatch(_ color: RGBA, background: Bool)
    /// Captures a source for paint sampling. The returned work can run on the paint worker.
    func paintCompositeSource() -> @Sendable () -> PixelBuffer
    /// Captures a paint source for a caller-owned document snapshot.
    func paintCompositeSource(for snapshot: Document) -> @Sendable () -> PixelBuffer
    /// Captures the visible image for a paint worker that reads parts of it. The returned work composites one rectangle of
    /// the canvas and is called from one thread at a time.
    func paintCompositeRegions() -> @Sendable (IntRect) throws -> PixelBuffer
    /// Captures the visible image of a caller-owned document snapshot, to read in parts.
    func paintCompositeRegions(for snapshot: Document) -> @Sendable (IntRect) throws -> PixelBuffer
    /// Captures the exact composite for color matching without a half-float readback.
    func exactCompositeSource() -> (@Sendable (IntRect) throws -> RasterContent)?
    /// Captures exact color matching samples from a caller-owned document snapshot.
    func exactCompositeSource(for snapshot: Document) -> (@Sendable (IntRect) throws -> RasterContent)?
    /// Supplies a resolution-limited foreground-analysis image and the document rectangle it represents.
    func foregroundAnalysisSource() -> ForegroundAnalysisSource?
    /// Shows or clears foreground-analysis progress, independently of transient status messages.
    func setForegroundAnalysisInProgress(_ inProgress: Bool)
    /// Captures the visible composite for precision-sensitive paint sampling on a worker.
    func retouchCompositeSource() -> @Sendable () throws -> any CompositeBandSource
    /// Captures precise retouch bands from a caller-owned document snapshot.
    func retouchCompositeSource(for snapshot: Document) -> @Sendable () throws -> any CompositeBandSource
    /// Captures precise, premultiplied colors in requested document regions on a worker.
    func contentAwareCompositeSource() -> @Sendable (IntRect) throws -> [SIMD4<Float>]
    /// Captures a caller-owned snapshot, such as the accumulated contours of Stroke Path.
    func contentAwareCompositeSource(for snapshot: Document) -> @Sendable (IntRect) throws -> [SIMD4<Float>]
    /// The running content-aware action, or nil when finished.
    func setContentAwareProgress(_ action: String?)
    /// The pattern selected for the Pattern Stamp.
    var paintPattern: Pattern? { get }
    /// Opens the inline text editor on a text layer (Text tool).
    func beginTextEditing(layerID: LayerID)
    /// Brief status message (e.g. "The layer is locked.").
    func showMessage(_ text: String)
    /// Switches the active tool (e.g. Space for Hand is handled by the UI; this is for tools that hand off).
    func selectTool(_ id: ToolID)
    /// Returns the context's tool instance for commands that initialize a specific tool's state.
    func tool(for id: ToolID) -> any Tool
    /// Looks up an existing gesture when another tool depends on its unpublished work.
    func pendingTool(for id: ToolID) -> (any Tool)?
    /// Updates transient document state such as layer selection without recording pixel history.
    func modifyWithoutHistory(_ body: (inout Document) -> Void)
    /// Publishes a sampled swatch independently of any live tool preview or history step.
    func setSampledInk(_ ink: CMYKSample, background: Bool)
    /// Changes whenever the document is committed, restored from history or modified without history.
    /// A tool's own previews (assigning `document`) leave it alone, so pending state recorded at one value
    /// is stale once it differs. Contexts that don't track it return 0.
    var structureRevision: Int { get }
    /// Tracks changes to the live document, including uncommitted previews.
    var documentRevision: UInt64 { get }
}

/// A color a finished edit painted, filled, stroked or typed with.
public enum UsedPaint: Sendable, Equatable {
    /// A document color: numbers in the working profile, or gray codes in managed Grayscale.
    case color(RGBA)
    /// An ink recipe at the document's CMYK depth.
    case ink(CMYKSample)
}

public extension ToolContext {
    func invalidateBrushOutline(for tool: ToolID) { invalidateOverlay() }

    func commitTransform(_ actionName: String, repeating transform: TransformRepeat, exact: Bool) { commit(actionName) }

    func commit(_ actionName: String, painting paint: UsedPaint) { commit(actionName) }
    func takeBackStep(adding layer: LayerID) -> Bool { false }
    var canvasBackingScale: Double { 1 }
    var supportsDeferredBrushCommit: Bool { false }
    func invalidatePaint(_ rect: IntRect, timestamp: Double) { invalidate(rect) }
    var supportsBrushPreview: Bool { false }
    func previewBrush(_ raster: RasterContent, layer: LayerID, dirty: IntRect, timestamp: Double) {}
    func finishReleasedPaint() {}
    func sampleCompositeColor(_ snapshot: Document, in region: IntRect) throws -> RGBA? { nil }
    func compositeColorSampler(for snapshot: Document) -> (@Sendable (IntRect) throws -> RGBA?)? { nil }
    func swatchRevision(background: Bool) -> Int { 0 }
    func storedSwatch(background: Bool) -> RGBA { background ? backgroundColor : foregroundColor }
    func restoreSwatch(_ color: RGBA, background: Bool) {
        if background { backgroundColor = color } else { foregroundColor = color }
    }
    func foregroundAnalysisSource() -> ForegroundAnalysisSource? { nil }
    func setForegroundAnalysisInProgress(_ inProgress: Bool) {}
    func setTransformPreview(_ preview: TransformPreview?) -> Bool { false }
    func paintCompositeSource() -> @Sendable () -> PixelBuffer {
        let image = compositeImage()
        return { image }
    }
    func paintCompositeSource(for snapshot: Document) -> @Sendable () -> PixelBuffer {
        let composite = CPUComposite(snapshot)
        let size = snapshot.size
        return {
            var image = PixelBuffer(size: size)
            for y in 0..<size.height {
                for x in 0..<size.width {
                    image.setPixel(x, y, composite.pixel(at: IntPoint(x: x, y: y)))
                }
            }
            return image
        }
    }
    func paintCompositeRegions() -> @Sendable (IntRect) throws -> PixelBuffer { PaintImageRegions(paintCompositeSource()).read }
    func paintCompositeRegions(for snapshot: Document) -> @Sendable (IntRect) throws -> PixelBuffer {
        PaintImageRegions(paintCompositeSource(for: snapshot)).read
    }
    func exactCompositeSource() -> (@Sendable (IntRect) throws -> RasterContent)? { nil }
    func exactCompositeSource(for snapshot: Document) -> (@Sendable (IntRect) throws -> RasterContent)? { nil }
    func retouchCompositeSource() -> @Sendable () throws -> any CompositeBandSource {
        let source = paintCompositeSource()
        return { PaintBufferBands(source()) }
    }
    func retouchCompositeSource(for snapshot: Document) -> @Sendable () throws -> any CompositeBandSource {
        let source = paintCompositeSource(for: snapshot)
        return { PaintBufferBands(source()) }
    }
    func contentAwareCompositeSource(for snapshot: Document) -> @Sendable (IntRect) throws -> [SIMD4<Float>] {
        let composite = CPUComposite(snapshot)
        return { rect in
            var pixels: [SIMD4<Float>] = []
            pixels.reserveCapacity(rect.area)
            for y in rect.minY..<rect.maxY {
                for x in rect.minX..<rect.maxX {
                    pixels.append(composite.pixel(at: IntPoint(x: x, y: y)))
                }
            }
            return pixels
        }
    }

    func contentAwareCompositeSource() -> @Sendable (IntRect) throws -> [SIMD4<Float>] {
        let source = retouchCompositeSource()
        return { rect in
            let bands = try source()
            var pixels = [SIMD4<Float>]()
            pixels.reserveCapacity(rect.area)
            var y = rect.minY
            while y < rect.maxY {
                try bands.withBand(containing: y) { band in
                    for row in y..<min(rect.maxY, band.rows.upperBound) {
                        for x in rect.minX..<rect.maxX { pixels.append(band.pixel(x: x, y: row)) }
                    }
                    y = band.rows.upperBound
                }
            }
            return pixels
        }
    }
    func setContentAwareProgress(_ action: String?) {}
    var paintPattern: Pattern? { Pattern.builtInPresets.first }
    func tool(for id: ToolID) -> any Tool { ToolFactory.make(id) }
    func pendingTool(for id: ToolID) -> (any Tool)? {
        let tool = tool(for: id)
        return tool.hasPendingState ? tool : nil
    }
    func modifyWithoutHistory(_ body: (inout Document) -> Void) { body(&document) }
    func setSampledInk(_ ink: CMYKSample, background: Bool) {
        if background { document.backgroundInk = ink } else { document.foregroundInk = ink }
    }
    var structureRevision: Int { 0 }
    var documentRevision: UInt64 { 0 }
}

/// A canvas tool. All methods have empty defaults; implement what the tool needs.
@MainActor
public protocol Tool: AnyObject {
    var id: ToolID { get }
    func activate(_ ctx: any ToolContext)
    /// Commit or discard pending state (e.g. an active transform) when switching away.
    func deactivate(_ ctx: any ToolContext)
    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext)
    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext)
    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext)
    func mouseMoved(_ e: ToolEvent, _ ctx: any ToolContext)
    func mouseExited(_ ctx: any ToolContext)
    /// Return true if handled (Return commits, Escape cancels, arrows nudge…).
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, input: CanvasGestureInput?, _ ctx: any ToolContext) -> Bool
    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext)
    func cursor(_ ctx: any ToolContext) -> ToolCursor
    /// The cursor at a document point, using the current viewport for handle hit testing.
    func cursor(at point: CGPoint, _ ctx: any ToolContext) -> ToolCursor
    func overlay(_ ctx: any ToolContext) -> [OverlayItem]
    /// The shape of the outlines in `cursor` and `overlay`, under the pointer's last sample.
    func brushOutlineShape(_ ctx: any ToolContext) -> BrushOutlineShape
    /// True while the tool holds uncommitted state the UI should not interrupt (transform, crop, polygon lasso).
    var hasPendingState: Bool { get }
    /// Whether that state was made for a document that has since changed without it. The canvas draws none of it, and the
    /// tool drops it once drawing is over.
    func hasStaleState(_ ctx: any ToolContext) -> Bool
    /// Commit pending state (Return / menu "Commit"); default no-op.
    func commitPending(_ ctx: any ToolContext)
    /// Cancel pending state (Escape); default no-op.
    func cancelPending(_ ctx: any ToolContext)
    /// Finalizes paint after mouse-up before undo. Before other edits, true also
    /// finalizes a live paint gesture. Tools without a paint stroke do nothing.
    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool)
    /// A command outside the tool is about to change the document (a menu, panel or dialog edit, save,
    /// close). Pending state that holds a snapshot of the document must end here, so the snapshot can
    /// never be written back over the command's change. `removing` lists every layer the command deletes,
    /// including descendants. Pending edits of those layers are discarded. Default: commit, as switching tools does.
    func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext)
    /// The same command also ends drawing that has put a layer in the document with nothing to show yet. Remove
    /// such a layer here. Undo and redo don't call this, so they can step through it. Default: nothing to remove.
    func discardUnfinishedLayer(_ ctx: any ToolContext)
}

public extension Tool {
    func activate(_ ctx: any ToolContext) {}
    func deactivate(_ ctx: any ToolContext) { if hasPendingState { commitPending(ctx) } }
    func mouseDown(_ e: ToolEvent, _ ctx: any ToolContext) {}
    func mouseDragged(_ e: ToolEvent, _ ctx: any ToolContext) {}
    func mouseUp(_ e: ToolEvent, _ ctx: any ToolContext) {}
    func mouseMoved(_ e: ToolEvent, _ ctx: any ToolContext) {}
    func mouseExited(_ ctx: any ToolContext) {}
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, _ ctx: any ToolContext) -> Bool { false }
    func keyDown(_ key: ToolKey, modifiers: ToolModifiers, input: CanvasGestureInput?, _ ctx: any ToolContext) -> Bool {
        keyDown(key, modifiers: modifiers, ctx)
    }
    func modifiersChanged(_ modifiers: ToolModifiers, _ ctx: any ToolContext) {}
    func cursor(_ ctx: any ToolContext) -> ToolCursor { .arrow }
    func cursor(at point: CGPoint, _ ctx: any ToolContext) -> ToolCursor { cursor(ctx) }
    func overlay(_ ctx: any ToolContext) -> [OverlayItem] { [] }
    func brushOutlineShape(_ ctx: any ToolContext) -> BrushOutlineShape { .circle }
    var hasPendingState: Bool { false }
    func hasStaleState(_ ctx: any ToolContext) -> Bool { false }
    func commitPending(_ ctx: any ToolContext) {}
    func cancelPending(_ ctx: any ToolContext) {}
    func resolvePendingPaint(_ ctx: any ToolContext, includeInProgress: Bool) {}
    func resolvePendingBeforeCommand(removing layers: Set<LayerID>, _ ctx: any ToolContext) {
        if hasPendingState { commitPending(ctx) }
    }
    func discardUnfinishedLayer(_ ctx: any ToolContext) {}
}

/// Parts of an image that can only be made whole. It is made once, when the first part is read.
private final class PaintImageRegions: Sendable {
    private let image = Mutex<PixelBuffer?>(nil)
    private let make: @Sendable () -> PixelBuffer

    init(_ make: @escaping @Sendable () -> PixelBuffer) { self.make = make }

    @Sendable func read(_ rect: IntRect) -> PixelBuffer {
        image.withLock { image in
            let whole = image ?? make()
            image = whole
            return whole.size.isEmpty ? whole : whole.cropped(to: rect)
        }
    }
}
