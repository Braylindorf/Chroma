import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Testing

@MainActor
@Suite struct SelectionGestureTests {
    private let canvas = IntSize(width: 80, height: 60)

    @Test(arguments: [ToolID.rectangularMarquee, .singleRowMarquee, .lasso, .selectionBrush,
                      .magicWand, .quickSelection, .objectSelection, .patch, .contentAwareMove])
    func oversizedCanvasRefusesDenseToolSelections(_ id: ToolID) {
        let ctx = SelectionTestContext(Document(size: canvas, background: nil))
        let tool = ctx.tool(for: id)
        GrayBuffer.$maximumMaskBytes.withValue(1024) {
            tool.mouseDown(pointer(2, 2), ctx)
            tool.mouseDragged(pointer(8, 2), ctx)
            tool.mouseDragged(pointer(8, 8), ctx)
            tool.mouseUp(pointer(2, 8), ctx)
            #expect(ctx.messages.last?.contains("too large for a selection") == true)
            #expect(ctx.commits.isEmpty && ctx.document.selection == nil)
            #expect(!tool.hasPendingState)
        }
    }

    /// Keys held at the press say how to combine. They shape the marquee once they are let go and pressed again.
    @Test func marqueeKeysCombineFirstAndShapeWhenPressedAgain() {
        var doc = Document(size: canvas, background: nil)
        doc.selection = Selection(rect: IntRect(x: 0, y: 0, width: 10, height: 10), canvas: canvas)
        let ctx = SelectionTestContext(doc)
        let tool = ctx.tool(for: .rectangularMarquee)
        tool.mouseDown(pointer(20, 20, .shift), ctx)
        tool.mouseDragged(pointer(28, 24, .shift), ctx)
        #expect(tool.overlay(ctx).count == 2)
        tool.mouseUp(pointer(28, 24, .shift), ctx)
        func selected(_ x: Int, _ y: Int) -> Bool { ctx.document.selection?.mask[x, y] == 255 }
        #expect(selected(5, 5) && selected(27, 23) && !selected(27, 24), "8 by 4, not a square")

        tool.mouseDown(pointer(20, 20, .shift), ctx)
        tool.mouseDragged(pointer(22, 21, .shift), ctx)
        tool.modifiersChanged([], ctx)
        tool.modifiersChanged(.shift, ctx)
        tool.mouseUp(pointer(28, 24, .shift), ctx)
        #expect(selected(27, 27) && !selected(28, 27), "pressed again, it is a square")

        tool.mouseDown(pointer(24, 24, .option), ctx)
        tool.mouseUp(pointer(27, 27, .option), ctx)
        #expect(!selected(25, 25) && selected(23, 23), "taken from the corner, not the center")

        // Let go and pressed again before the pointer moves.
        tool.mouseDown(pointer(24, 24, .option), ctx)
        tool.modifiersChanged([], ctx)
        tool.mouseUp(pointer(27, 27, .option), ctx)
        #expect(!selected(21, 21) && selected(20, 20), "around the center")

        tool.mouseDown(pointer(20, 20, [.shift, .option]), ctx)
        tool.mouseUp(pointer(24, 24), ctx)
        #expect(ctx.document.selection?.bounds == IntRect(x: 20, y: 20, width: 4, height: 4))
        tool.mouseDown(pointer(55, 55), ctx)
        tool.mouseUp(pointer(55, 55), ctx)
        #expect(ctx.document.selection == nil)
        #expect(ctx.commits == Array(repeating: "Rectangular Marquee", count: 6))
    }

    /// There is nothing to combine with, so the keys shape the marquee from the press on.
    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee])
    func marqueeKeysShapeTheFirstSelectionAtOnce(_ id: ToolID) {
        let cases: [(ToolModifiers, IntRect)] = [(.shift, IntRect(x: 30, y: 30, width: 12, height: 12)),
                                                 (.option, IntRect(x: 18, y: 24, width: 24, height: 12)),
                                                 ([.shift, .option], IntRect(x: 18, y: 18, width: 24, height: 24))]
        for (keys, expected) in cases {
            let ctx = SelectionTestContext(Document(size: canvas, background: nil)), tool = ctx.tool(for: id)
            tool.mouseDown(pointer(30, 30, keys), ctx)
            tool.mouseDragged(pointer(42, 36, keys), ctx)
            tool.mouseUp(pointer(42, 36, keys), ctx)
            #expect(ctx.document.selection?.bounds == expected)
        }
    }

    @Test func marqueeSupportsCenterSpaceFixedRatioAndFixedSize() {
        let ctx = SelectionTestContext(Document(size: canvas, background: nil))
        let tool = ctx.tool(for: .rectangularMarquee)
        tool.mouseDown(pointer(20, 20), ctx)
        tool.mouseDragged(pointer(25, 23, .option), ctx)
        tool.mouseDragged(pointer(29, 25, [.option, .space]), ctx)
        tool.mouseUp(pointer(29, 25, [.option, .space]), ctx)
        #expect(ctx.document.selection?.bounds == IntRect(x: 19, y: 19, width: 10, height: 6))

        ctx.options.selection.mode = .add
        ctx.options.selection.marqueeStyle = .fixedRatio
        ctx.options.selection.fixedWidth = 2
        ctx.options.selection.fixedHeight = 1
        tool.mouseDown(pointer(40, 20), ctx)
        tool.mouseUp(pointer(46, 25), ctx)
        #expect(ctx.document.selection?.mask[49, 24] == 255)
        #expect(ctx.document.selection?.mask[20, 20] == 255)

        ctx.options.selection.mode = .replace
        ctx.options.selection.marqueeStyle = .fixedSize
        ctx.options.selection.fixedWidth = 8
        ctx.options.selection.fixedHeight = 5
        tool.mouseDown(pointer(12, 14), ctx)
        tool.mouseUp(pointer(13, 15), ctx)
        #expect(ctx.document.selection?.bounds == IntRect(x: 12, y: 14, width: 8, height: 5))
    }

    @Test func polygonLassoDeletesClosesAndCancels() {
        let ctx = SelectionTestContext(Document(size: canvas, background: nil))
        let tool = ctx.tool(for: .polygonalLasso)
        tool.mouseDown(pointer(10, 10), ctx)
        tool.mouseDown(pointer(35, 10), ctx)
        tool.mouseDown(pointer(70, 20), ctx)
        #expect(tool.keyDown(.delete, modifiers: [], ctx))
        tool.mouseDown(pointer(35, 36), ctx)
        tool.mouseDown(pointer(10, 36), ctx)
        tool.mouseDown(pointer(11, 11), ctx)
        #expect(!tool.hasPendingState)
        #expect(ctx.document.selection?.bounds == IntRect(x: 10, y: 10, width: 25, height: 26))
        tool.mouseDown(pointer(5, 5), ctx)
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(ctx.commits == ["Polygonal Lasso"])
    }

    @Test func lassoOptionContinuesWithPolygonAndReturnCommits() {
        let ctx = SelectionTestContext(Document(size: canvas, background: nil))
        let tool = ctx.tool(for: .lasso)
        tool.mouseDown(pointer(10, 10), ctx)
        tool.mouseDragged(pointer(30, 10), ctx)
        tool.mouseDragged(pointer(30, 30, .option), ctx)
        tool.mouseUp(pointer(30, 30, .option), ctx)
        #expect(tool.hasPendingState)
        tool.mouseDown(pointer(10, 30), ctx)
        #expect(tool.keyDown(.return, modifiers: [], ctx))
        #expect(ctx.document.selection?.bounds == IntRect(x: 10, y: 10, width: 20, height: 20))
    }

    @Test func quickSelectionStopsAtEdgeAndCanSubtractCompositeSamples() {
        let size = IntSize(width: 40, height: 20)
        var image = PixelBuffer(width: size.width, height: size.height, fill: selectionRed)
        let half = PixelBuffer(width: 20, height: 20, fill: selectionBlue)
        image.paste(half, at: IntPoint(x: 20, y: 0))
        let ctx = SelectionTestContext(Document(size: size, background: nil))
        ctx.compositeOverride = image
        ctx.options.selection.quickSelectionSampleAllLayers = true
        ctx.options.selection.quickSelectionDiameter = 4
        let tool = ctx.tool(for: .quickSelection)
        tool.mouseDown(pointer(5, 10), ctx)
        #expect(ctx.document.selection?.bounds == IntRect(x: 0, y: 0, width: 20, height: 20))
        tool.mouseDragged(pointer(23, 10), ctx)
        tool.mouseUp(pointer(23, 10), ctx)
        #expect(ctx.document.selection?.bounds == ctx.document.bounds)
        tool.mouseDown(pointer(4, 10, .option), ctx)
        tool.mouseUp(pointer(4, 10, .option), ctx)
        #expect(ctx.document.selection?.bounds == IntRect(x: 20, y: 0, width: 20, height: 20))
        #expect(ctx.commits == ["Quick Selection", "Quick Selection"])
    }

    @Test func handAndZoomHoldViewportAnchor() {
        let ctx = SelectionTestContext(Document(size: canvas, background: nil))
        let hand = ctx.tool(for: .hand)
        hand.mouseDown(pointer(20, 20), ctx)
        hand.mouseDragged(pointer(27, 25), ctx)
        hand.mouseUp(pointer(27, 25), ctx)
        #expect(ctx.viewport.center == CGPoint(x: 33, y: 25))
        let zoom = ctx.tool(for: .zoom)
        let click = pointer(21, 24)
        let anchor = ctx.viewport.viewToDocument(click.viewLocation, viewSize: ctx.viewSize)
        zoom.mouseDown(click, ctx)
        zoom.mouseUp(click, ctx)
        #expect(ctx.viewport.zoom == 2)
        #expect(ctx.viewport.viewToDocument(click.viewLocation, viewSize: ctx.viewSize) == anchor)
        zoom.mouseDown(pointer(21, 24, .option), ctx)
        zoom.mouseUp(pointer(21, 24, .option), ctx)
        #expect(ctx.viewport.zoom == 1)
        zoom.mouseDown(pointer(21, 24), ctx)
        zoom.mouseUp(pointer(60, 24), ctx)
        #expect(ctx.viewport.zoom > 1 && ctx.viewport.zoom < 2)
        #expect(ctx.commits.isEmpty)
    }

    @Test func wandSwitchesBetweenCurrentLayerAndComposite() {
        let size = IntSize(width: 12, height: 8)
        let layer = Layer.pixels("Blue", buffer: PixelBuffer(width: 3, height: 8, fill: selectionBlue))
        let ctx = SelectionTestContext(Document(size: size, layers: [layer]))
        ctx.compositeOverride = PixelBuffer(width: size.width, height: size.height, fill: selectionRed)
        let wand = ctx.tool(for: .magicWand)
        wand.mouseDown(pointer(1, 2), ctx)
        #expect(ctx.document.selection?.bounds == IntRect(x: 0, y: 0, width: 3, height: 8))
        ctx.options.selection.wandSampleAllLayers = true
        wand.mouseDown(pointer(1, 2), ctx)
        #expect(ctx.document.selection?.bounds == ctx.document.bounds)
        #expect(ctx.commits == ["Magic Wand", "Magic Wand"])
    }

}
