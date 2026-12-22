import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Testing

/// Magic Wand, Grow, Similar and Quick Selection on a canvas too large to match inside an event: the event only queues
/// the work, and the result is the one a small canvas gets.
@MainActor @Suite(.serialized) struct LargeColorSelectionTests {
    private let size = IntSize(width: 1200, height: 800)

    /// Red on the left 500 columns, then blue, with a separate red square at the right.
    private func context(_ format: PixelFormat = .rgba8) -> SelectionTestContext {
        var image = PixelBuffer(width: size.width, height: size.height, fill: selectionBlue)
        image.paste(PixelBuffer(width: 500, height: 800, fill: selectionRed), at: .zero)
        image.paste(PixelBuffer(width: 100, height: 100, fill: selectionRed), at: IntPoint(x: 1000, y: 300))
        let layer = Layer.pixels("Halves", buffer: image, format: format)
        var doc = Document(size: size, pixelFormat: format, layers: [layer])
        doc.setActiveLayer(layer.id)
        let ctx = SelectionTestContext(doc)
        ctx.compositeOverride = image
        ctx.options.selection.antiAlias = false
        ctx.options.selection.wandSampleAllLayers = false
        ctx.options.selection.quickSelectionSampleAllLayers = false
        ctx.options.selection.quickSelectionDiameter = 10
        return ctx
    }

    private func wait(for tool: any Tool) async throws {
        // Every step waits its turn among the other tests on the main actor.
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        while tool.hasPendingState, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        #expect(!tool.hasPendingState)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u], [true, false])
    func wandClicksRunInOrderOffTheEvent(_ format: PixelFormat, contiguous: Bool) async throws {
        let ctx = context(format)
        ctx.options.selection.wandContiguous = contiguous
        let wand = ctx.tool(for: .magicWand)
        wand.mouseDown(pointer(20, 20), ctx)
        #expect(ctx.document.selection == nil && wand.hasPendingState, "the click matched inside the event")
        wand.mouseDown(pointer(800, 20, .shift), ctx)
        try await wait(for: wand)
        #expect(ctx.commits == ["Magic Wand", "Magic Wand"])
        #expect(ctx.document.selection?.coverage(20, 20) == 1 && ctx.document.selection?.coverage(800, 20) == 1)
        #expect(ctx.document.selection?.coverage(1050, 350) == (contiguous ? 0 : 1))
    }

    @Test func aCommandSeesTheClickAndEscapeDropsIt() {
        let ctx = context()
        let wand = ctx.tool(for: .magicWand)
        wand.mouseDown(pointer(20, 20), ctx)
        #expect(wand.keyDown(.escape, modifiers: [], ctx))
        #expect(!wand.hasPendingState && ctx.document.selection == nil)
        wand.mouseDown(pointer(20, 20), ctx)
        wand.commitPending(ctx)
        #expect(!wand.hasPendingState)
        #expect(ctx.document.selection?.bounds == IntRect(x: 0, y: 0, width: 500, height: 800))
        #expect(ctx.commits == ["Magic Wand"])
    }

    @Test(arguments: [false, true])
    func growAndSimilarRunOffTheCommand(_ similar: Bool) async throws {
        let ctx = context()
        ctx.document.selection = Selection(rect: IntRect(x: 10, y: 10, width: 5, height: 5), canvas: size)
        SelectionTools.matchSelection(similar: similar, in: ctx)
        let wand = ctx.tool(for: .magicWand)
        #expect(wand.hasPendingState && ctx.document.selection?.bounds?.width == 5)
        try await wait(for: wand)
        #expect(ctx.commits == [similar ? "Similar" : "Grow"])
        #expect(ctx.document.selection?.bounds == IntRect(x: 0, y: 0, width: similar ? 1100 : 500, height: 800))
        SelectionTools.matchSelection(similar: similar, in: ctx)
        #expect(SelectionTools.cancelMatch(in: ctx) && !wand.hasPendingState)
        #expect(ctx.commits.count == 1)
    }

    @Test func quickSelectionFloodsOffTheEventInOneStep() async throws {
        let ctx = context()
        let tool = ctx.tool(for: .quickSelection)
        tool.mouseDown(pointer(450, 400), ctx)
        #expect(ctx.document.selection == nil, "the press flooded inside the event")
        for x in stride(from: 460.0, through: 540, by: 10) { tool.mouseDragged(pointer(x, 400), ctx) }
        tool.mouseUp(pointer(540, 400), ctx)
        try await wait(for: tool)
        #expect(ctx.commits == ["Quick Selection"])
        #expect(ctx.document.selection?.coverage(5, 5) == 1 && ctx.document.selection?.coverage(1190, 5) == 1)
        #expect(ctx.document.selection?.coverage(1050, 350) == 0)

        tool.mouseDown(pointer(1050, 350), ctx)
        tool.mouseUp(pointer(1050, 350), ctx)
        tool.commitPending(ctx)
        #expect(ctx.document.selection?.coverage(1050, 350) == 1, "a command right after the release sees the stroke")
        #expect(ctx.commits.count == 2)
    }

    @Test func quickSelectionKeepsAChangeMadeDuringTheStrokeAndEscapeTakesItBack() async throws {
        let ctx = context()
        let tool = ctx.tool(for: .quickSelection)
        tool.mouseDown(pointer(50, 400), ctx)
        let other = Selection(rect: IntRect(x: 1100, y: 0, width: 20, height: 20), canvas: size)
        ctx.modifyWithoutHistory { $0.selection = other }
        tool.mouseUp(pointer(50, 400), ctx)
        try await wait(for: tool)
        #expect(ctx.document.selection?.coverage(1110, 10) == 1 && ctx.document.selection?.coverage(50, 400) == 1)

        let before = ctx.document.selection?.mask
        tool.mouseDown(pointer(800, 100, .option), ctx)
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(!tool.hasPendingState && ctx.document.selection?.mask == before)
        #expect(ctx.commits.count == 1)
    }

    /// Matching on every core gives each pixel what comparing it alone gives.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func parallelMatchesEqualComparingEachPixel(_ format: PixelFormat) {
        let canvas = IntSize(width: 700, height: 500)
        var image = PixelBuffer(width: 640, height: 460)
        for y in 0..<460 {
            for x in 0..<640 {
                let a: Float = (x / 40 + y / 40) % 5 == 0 ? 0 : (x % 3 == 0 ? 0.5 : 1)
                image.setPixel(x, y, SIMD4(Float(x % 64) / 64 * a, Float(y % 50) / 50 * a, 0.3 * a, a))
            }
        }
        let colors = SelectionColors(raster: RasterContent(buffer: image, at: IntPoint(x: 30, y: -20), format: format), canvas: canvas)
        let seed = IntPoint(x: 141, y: 77), target = colors[seed.y * canvas.width + seed.x]
        let wand = SelectionOps.magicWand(colors: colors, seed: seed, tolerance: 40, contiguous: false, antiAlias: false)
        #expect(wand.mask.data.indices.allSatisfy {
            wand.mask.data[$0] == (SelectionColors.distance(colors[$0], target) <= colors.tolerance(40) ? 255 : 0)
        })
        let start = Selection(rect: IntRect(x: 100, y: 60, width: 12, height: 9), canvas: canvas)
        let similar = SelectionOps.match(start, colors: colors, tolerance: 6, contiguous: false)
        let model = SelectionColorModel(colors: colors, mask: start.mask, tolerance: colors.tolerance(6))
        #expect(similar.mask.data.indices.allSatisfy {
            similar.mask.data[$0] == (start.mask.data[$0] > 0 || model.contains(colors[$0]) ? 255 : 0)
        })
    }
}
