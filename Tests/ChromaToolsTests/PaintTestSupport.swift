import ChromaCore
import ChromaTools
import CoreGraphics

@MainActor
final class MockToolContext: ToolContext {
    var document: Document
    private(set) var committedDocument: Document
    var foregroundColor = RGBA.black { didSet { swatchWrites.foreground += 1 } }
    var backgroundColor = RGBA.white { didSet { swatchWrites.background += 1 } }
    private var swatchWrites = (foreground: 0, background: 0)
    var options = ToolOptions()
    var viewport = Viewport()
    var viewSize = CGSize(width: 600, height: 400)
    var paintTarget: PaintTarget = .pixels
    var supportsDeferredBrushCommit = false
    private(set) var actions: [String] = []
    private(set) var messages: [String] = []
    private(set) var dirty: [IntRect?] = []
    private(set) var paintTimestamps: [Double] = []
    var supportsBrushPreview = false
    private(set) var previewTimestamps: [Double] = []
    private(set) var overlayInvalidations = 0
    private(set) var reverts = 0
    private(set) var composites = 0
    private(set) var compositeSamples = 0
    var merged: PixelBuffer?
    /// Stands in for a renderer that composites one rectangle at a time.
    var regionSource: (@Sendable (IntRect) throws -> PixelBuffer)?
    var mirrorsRenderer = false
    private var displayedDocument: Document?

    init(_ document: Document) {
        self.document = document
        self.committedDocument = document
    }

    convenience init(width: Int = 64, height: Int = 64, background: RGBA? = nil) {
        // Exact-value paint math is checked at 16-bit float precision; 8-bit storage has its own tests.
        self.init(Document(size: IntSize(width: width, height: height), pixelFormat: .rgba16f, background: background))
    }

    func commit(_ actionName: String) {
        committedDocument = document
        actions.append(actionName)
    }

    func revert() {
        reverts += 1
        document = committedDocument
        invalidate(nil)
        invalidateOverlay()
    }

    func invalidate(_ documentRect: IntRect?) {
        dirty.append(documentRect)
        if mirrorsRenderer { displayedDocument = document }
    }

    func invalidatePaint(_ rect: IntRect, timestamp: Double) {
        paintTimestamps.append(timestamp)
        invalidate(rect)
    }

    func previewBrush(_ raster: RasterContent, layer: LayerID, dirty: IntRect, timestamp: Double) {
        previewTimestamps.append(timestamp)
    }

    func invalidateOverlay() { overlayInvalidations += 1 }

    func compositeImage() -> PixelBuffer {
        composites += 1
        return merged ?? committedDocument.activeLayer?.raster?.read(documentRect: committedDocument.bounds)
            ?? PixelBuffer(size: committedDocument.size)
    }

    func paintCompositeRegions() -> @Sendable (IntRect) throws -> PixelBuffer {
        if let regionSource { return regionSource }
        let image = compositeImage()
        return { image.size.isEmpty ? image : image.cropped(to: $0) }
    }

    func sampleCompositeColor(_ snapshot: Document, in region: IntRect) throws -> RGBA? {
        compositeSamples += 1
        let image = merged ?? snapshot.activeLayer?.raster?.read(documentRect: snapshot.bounds) ?? PixelBuffer(size: snapshot.size)
        var sum = SIMD4<Float>.zero
        for y in region.minY..<region.maxY { for x in region.minX..<region.maxX { sum += image.pixel(x, y) } }
        return RGBA(premultiplied: sum / Float(region.area))
    }

    /// Stands in for a renderer that averages colors on a worker.
    var colorSampler: (@Sendable (IntRect) throws -> RGBA?)?
    func compositeColorSampler(for snapshot: Document) -> (@Sendable (IntRect) throws -> RGBA?)? { colorSampler }
    func swatchRevision(background: Bool) -> Int { background ? swatchWrites.background : swatchWrites.foreground }

    func beginTextEditing(layerID: LayerID) {}
    func showMessage(_ text: String) { messages.append(text) }
    func selectTool(_ id: ToolID) {}

    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: x, y: y)) ?? .zero
    }

    func color(_ x: Int, _ y: Int) -> RGBA { RGBA(premultiplied: pixel(x, y)) }
}

func paintEvent(_ x: Double, _ y: Double, _ modifiers: ToolModifiers = [],
                pressure: Float = 1, tablet: Bool = false) -> ToolEvent {
    ToolEvent(location: CGPoint(x: x, y: y), pressure: pressure, modifiers: modifiers, isTablet: tablet)
}

@MainActor
func click(_ tool: any Tool, _ event: ToolEvent, _ ctx: MockToolContext) {
    tool.mouseDown(event, ctx)
    tool.mouseUp(event, ctx)
}

let paintRed = RGBA(r: 1, g: 0, b: 0)
let paintBlue = RGBA(r: 0, g: 0, b: 1)
