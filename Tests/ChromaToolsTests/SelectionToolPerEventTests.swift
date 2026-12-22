import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Testing

/// Per-event work of the selection tools on a large document: what each input event redraws and rewrites.
@Suite(.serialized) @MainActor struct SelectionToolPerEventTests {
    /// Vertical stripes 100 px wide alternating red / blue, so every brush step floods a new stripe.
    func stripes(_ size: IntSize = IntSize(width: 1500, height: 1000)) -> Document {
        var buffer = PixelBuffer(width: size.width, height: size.height, fill: RGBA(r: 0, g: 0, b: 1))
        for x in stride(from: 0, to: size.width, by: 200) {
            buffer.paste(PixelBuffer(width: 100, height: size.height, fill: RGBA(r: 1, g: 0, b: 0)), at: IntPoint(x: x, y: 0))
        }
        let layer = Layer.pixels("Stripes", buffer: buffer, format: .rgba8)
        var doc = Document(size: size, layers: [layer])
        doc.setActiveLayer(layer.id)
        return doc
    }

    /// Bug: every drag event that grew the selection rebuilt and compared the whole canvas-sized mask and
    /// invalidated the whole document. Now only the newly flooded area is rewritten and redrawn.
    @Test func quickSelectionRedrawsOnlyWhatEachEventAdds() {
        // Small enough to flood inside each event.
        let ctx = SelectionTestContext(stripes(IntSize(width: 1000, height: 250)))
        ctx.options.selection.quickSelectionDiameter = 10
        let tool = QuickSelectionTool()
        tool.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 125)), ctx)
        for x in stride(from: 60.0, through: 760, by: 20) { tool.mouseDragged(ToolEvent(location: CGPoint(x: x, y: 125)), ctx) }
        tool.mouseUp(ToolEvent(location: CGPoint(x: 760, y: 125)), ctx)
        #expect(ctx.commits == ["Quick Selection"])
        #expect(!ctx.invalidations.isEmpty)
        #expect(ctx.invalidations.allSatisfy { $0 != nil }, "an event invalidated the whole document")
        let documentArea = ctx.document.size.area
        #expect(ctx.invalidations.allSatisfy { ($0?.area ?? documentArea) <= 100 * 250 })
        let selection = ctx.document.selection
        #expect(selection?.bounds == IntRect(x: 0, y: 0, width: 800, height: 250))
        #expect(selection?.bounds == selection?.mask.nonZeroBounds())
        #expect(selection?.coverage(150, 125) == 1 && selection?.coverage(850, 125) == 0)
    }

    /// A tool that rewrites only part of a selection mask keeps exact bounds (grow, interior subtract, edge subtract).
    @Test func regionalMaskEditsKeepTightBounds() {
        var s = Selection(rect: IntRect(x: 10, y: 10, width: 80, height: 80), canvas: IntSize(width: 100, height: 100))
        s.modifyMask(in: IntRect(x: 0, y: 0, width: 5, height: 5), grows: true) { m in m.data[0] = 255 }
        #expect(s.bounds == IntRect(x: 0, y: 0, width: 90, height: 90))
        s.modifyMask(in: IntRect(x: 40, y: 40, width: 10, height: 10), grows: false) { m in
            for y in 40..<50 { for x in 40..<50 { m.data[y * 100 + x] = 0 } }
        }
        #expect(s.bounds == IntRect(x: 0, y: 0, width: 90, height: 90))
        s.modifyMask(in: IntRect(x: 0, y: 0, width: 5, height: 5), grows: false) { m in m.data[0] = 0 }
        #expect(s.bounds == IntRect(x: 10, y: 10, width: 80, height: 80))
        #expect(s.bounds == s.mask.nonZeroBounds())
    }

    /// Tile sampling of a layer partly off the canvas (negative offset), 8- and 16-bit: same colors as the slow path.
    @Test func tileSamplingMatchesReadingTheRaster() {
        for format in [PixelFormat.rgba8, .rgba16f] {
            var buffer = PixelBuffer(width: 300, height: 300, fill: RGBA(r: 0, g: 0.5, b: 1, a: 0.5))
            buffer.paste(PixelBuffer(width: 100, height: 100, fill: RGBA(r: 1, g: 0, b: 0)), at: IntPoint(x: 0, y: 0))
            let raster = RasterContent(buffer: buffer, at: IntPoint(x: -50, y: -70), format: format)
            let canvas = IntSize(width: 400, height: 260)
            let fast = SelectionColors(raster: raster, canvas: canvas)
            let slow = SelectionColors(raster.read(documentRect: IntRect(size: canvas)))
            var mismatches = 0
            for i in 0..<canvas.area where SelectionColors.distance(fast[i], slow[i]) > 1 { mismatches += 1 }
            #expect(mismatches == 0, "\(format)")
            #expect(fast[0] == SIMD4<UInt16>(255, 0, 0, 255))
            #expect(fast[canvas.width - 1].w == 0)
        }
    }

    /// Repeated eyedropper samples of one color don't rewrite the observed foreground color every event.
    @Test func eyedropperWritesTheColorOnlyWhenItChanges() {
        let ctx = CountingColorContext(stripes())
        ctx.options.paint.eyedropperSampleAllLayers = false
        let tool = ToolFactory.make(.eyedropper)
        tool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), ctx)
        for y in stride(from: 20.0, through: 400, by: 20) { tool.mouseDragged(ToolEvent(location: CGPoint(x: 10, y: y)), ctx) }
        tool.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 400)), ctx)
        #expect(ctx.foregroundWrites == 1)
        #expect(ctx.foregroundColor.r > 0.99)
    }
}

/// Counts writes to the foreground color.
@MainActor
final class CountingColorContext: ToolContext {
    var document: Document
    private(set) var committedDocument: Document
    var foregroundWrites = 0
    var foregroundColor = RGBA.black { didSet { foregroundWrites += 1 } }
    var backgroundColor = RGBA.white
    var options = ToolOptions()
    var viewport = Viewport()
    var viewSize = CGSize(width: 800, height: 600)
    var paintTarget: PaintTarget = .pixels

    init(_ document: Document) { self.document = document; committedDocument = document }
    func commit(_ actionName: String) { committedDocument = document }
    func revert() { document = committedDocument }
    func invalidate(_ documentRect: IntRect?) {}
    func invalidateOverlay() {}
    func compositeImage() -> PixelBuffer { PixelBuffer(size: document.size) }
    func beginTextEditing(layerID: LayerID) {}
    func showMessage(_ text: String) {}
    func selectTool(_ id: ToolID) {}
}
