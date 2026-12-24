import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Foundation
import Synchronization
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

    @Test(arguments: [64, 513], [IntSize.zero, IntSize(width: 32, height: 64)])
    func failedCompositePreservesSelectionsAndAllowsRetry(side: Int, badSize: IntSize) throws {
        let canvas = IntSize(width: side, height: side)
        var doc = Document(size: canvas, pixelFormat: .rgba8, background: .white)
        doc.selection = Selection(rect: IntRect(x: 2, y: 2, width: 5, height: 5), canvas: canvas)
        let ctx = SelectionTestContext(doc)
        ctx.options.selection.wandSampleAllLayers = true
        ctx.options.selection.quickSelectionSampleAllLayers = true
        ctx.compositeOverride = PixelBuffer(size: badSize)
        func failed(_ tool: any Tool, _ issue: () -> Void) throws {
            let count = ctx.messages.count
            issue()
            if side > 512 { tool.commitPending(ctx) }
            try #require(!tool.hasPendingState && ctx.messages.count == count + 1)
            #expect(ctx.messages.last?.contains("Couldn’t sample the composite") == true)
            #expect(ctx.document.selection?.mask == doc.selection?.mask && ctx.commits.isEmpty)
        }
        let wand = ctx.tool(for: .magicWand)
        let quick = ctx.tool(for: .quickSelection)
        for tool in [wand, quick] {
            for modifiers: ToolModifiers in [[], .shift, .option, [.shift, .option]] {
                let event = pointer(32, 32, modifiers)
                try failed(tool) {
                    tool.mouseDown(event, ctx)
                    tool.mouseUp(event, ctx)
                }
            }
        }
        for similar in [false, true] {
            try failed(wand) { SelectionTools.matchSelection(similar: similar, in: ctx) }
        }
        ctx.compositeOverride = PixelBuffer(width: side, height: side, fill: .white)
        for tool in [wand, quick] {
            ctx.document.selection = nil
            let count = ctx.commits.count
            tool.mouseDown(pointer(32, 32), ctx)
            tool.mouseUp(pointer(32, 32), ctx)
            tool.commitPending(ctx)
            #expect(ctx.commits.count == count + 1 && ctx.document.selection?.coverage(32, 32) == 1)
        }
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

    @Test func escapeKeepsEarlierMatchesInOrder() async throws {
        let ctx = context()
        let wand = ctx.tool(for: .magicWand)
        ctx.document.selection = Selection(rect: IntRect(x: 10, y: 10, width: 5, height: 5), canvas: size)
        SelectionTools.matchSelection(similar: false, in: ctx)
        wand.mouseDown(pointer(800, 20, .shift), ctx)
        wand.mouseDown(pointer(1050, 350, .shift), ctx)
        #expect(wand.keyDown(.escape, modifiers: [], ctx))
        try await wait(for: wand)
        #expect(ctx.commits == ["Grow", "Magic Wand"])
        #expect(ctx.document.selection?.coverage(20, 20) == 1 && ctx.document.selection?.coverage(800, 20) == 1)
        #expect(ctx.document.selection?.coverage(1050, 350) == 0)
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

    /// Records the threads that draw the composite, and holds each of them until the test lets it go.
    private final class CompositeGate: Sendable {
        private let onMain = Mutex<[Bool]>([])
        private let gate: DispatchSemaphore?

        init(holds: Bool) { gate = holds ? DispatchSemaphore(value: 0) : nil }

        var threads: [Bool] { onMain.withLock { $0 } }
        /// Gives up after a while, so a tool that waits for it on the main thread fails instead of hanging.
        func read() {
            onMain.withLock { $0.append(Thread.isMainThread) }
            if gate?.wait(timeout: .now() + 10) == .timedOut {
                Issue.record("The next event did not return while the worker was reading the composite")
            }
        }
        func open() { for _ in 0..<16 { gate?.signal() } }
    }

    private func compositeContext(holds: Bool = false) -> (SelectionTestContext, any Tool, CompositeGate) {
        let ctx = context(), gate = CompositeGate(holds: holds)
        ctx.options.selection.quickSelectionSampleAllLayers = true
        ctx.onCompositeRead = { gate.read() }
        return (ctx, ctx.tool(for: .quickSelection), gate)
    }

    private func stroke(_ x: Double, _ y: Double, _ modifiers: ToolModifiers = [], with tool: any Tool, _ ctx: SelectionTestContext) {
        tool.mouseDown(pointer(x, y, modifiers), ctx)
        tool.mouseUp(pointer(x, y, modifiers), ctx)
    }

    private func started(_ gate: CompositeGate) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        while gate.threads.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(!gate.threads.isEmpty)
    }

    @Test func aPressRightAfterAQuickSelectionStrokeOnlyQueues() async throws {
        let (ctx, tool, gate) = compositeContext()
        stroke(20, 20, with: tool, ctx)
        tool.mouseDown(pointer(800, 20), ctx)
        #expect(gate.threads.isEmpty && ctx.commits.isEmpty && ctx.document.selection == nil, "the press finished the first stroke")
        tool.mouseUp(pointer(800, 20), ctx)
        try await wait(for: tool)
        #expect(gate.threads == [false, false])
        #expect(ctx.commits == ["Quick Selection", "Quick Selection"])
        #expect(ctx.document.selection?.coverage(20, 20) == 1 && ctx.document.selection?.coverage(800, 20) == 1)
        #expect(ctx.document.selection?.coverage(1050, 350) == 0)
    }

    @Test func aPressDoesNotWaitForAQuickSelectionStrokeInFlight() async throws {
        let (ctx, tool, gate) = compositeContext(holds: true)
        stroke(20, 20, with: tool, ctx)
        try await started(gate)
        tool.mouseDown(pointer(800, 20), ctx)
        tool.mouseDragged(pointer(1050, 350), ctx)
        #expect(ctx.commits.isEmpty && gate.threads == [false], "the press waited for the first stroke")
        gate.open()
        tool.mouseUp(pointer(1050, 350), ctx)
        try await wait(for: tool)
        #expect(gate.threads == [false, false] && ctx.commits.count == 2)
        #expect(ctx.document.selection?.bounds == ctx.document.bounds)
    }

    /// Each stroke works on the selection the one before it made, and one that changes nothing is no step.
    @Test func queuedQuickSelectionStrokesFollowEachOther() async throws {
        let (ctx, tool, gate) = compositeContext(holds: true)
        stroke(20, 20, with: tool, ctx)
        stroke(800, 20, with: tool, ctx)
        stroke(300, 700, with: tool, ctx)           // Already selected.
        stroke(20, 20, .option, with: tool, ctx)
        stroke(1050, 350, with: tool, ctx)
        stroke(700, 700, [.shift, .option], with: tool, ctx)
        #expect(ctx.commits.isEmpty)
        gate.open()
        try await wait(for: tool)
        #expect(gate.threads == Array(repeating: false, count: 6))
        #expect(ctx.commits == Array(repeating: "Quick Selection", count: 5))
        #expect([(20, 20), (800, 20), (1050, 350)].map { ctx.document.selection?.coverage($0.0, $0.1) } == [0, 1, 0])
    }

    @Test func aCommandFinishesQueuedQuickSelectionStrokes() async throws {
        let (ctx, tool, _) = compositeContext()
        stroke(20, 20, with: tool, ctx)
        tool.mouseDown(pointer(800, 20), ctx)
        tool.commitPending(ctx)
        #expect(!tool.hasPendingState && ctx.commits.count == 2)
        #expect(ctx.document.selection?.coverage(20, 20) == 1 && ctx.document.selection?.coverage(800, 20) == 1)
        tool.mouseDragged(pointer(1050, 350), ctx)
        tool.mouseUp(pointer(1050, 350), ctx)
        #expect(!tool.hasPendingState && ctx.document.selection?.coverage(1050, 350) == 0, "the ended stroke went on")
    }

    /// Escape takes back only the latest stroke, even when the previous one is still running.
    @Test(arguments: [true, false]) func escapeWithQueuedQuickSelectionStrokes(held: Bool) async throws {
        let (ctx, tool, gate) = compositeContext(holds: true)
        stroke(20, 20, with: tool, ctx)
        try await started(gate)
        tool.mouseDown(pointer(800, 20), ctx)
        if !held { tool.mouseUp(pointer(800, 20), ctx) }
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(tool.hasPendingState)
        tool.mouseDragged(pointer(1050, 350), ctx)
        tool.mouseUp(pointer(1050, 350), ctx)
        gate.open()
        try await wait(for: tool)
        #expect(ctx.commits == ["Quick Selection"])
        #expect(ctx.document.selection?.bounds == IntRect(x: 0, y: 0, width: 500, height: 800))
    }

    @Test func queuedQuickSelectionStrokesKeepAChangeMadeMeanwhileAndEndWithTheirCanvas() async throws {
        let (ctx, tool, gate) = compositeContext(holds: true)
        stroke(20, 20, with: tool, ctx)
        try await started(gate)
        stroke(20, 20, .option, with: tool, ctx)
        stroke(1050, 350, with: tool, ctx)
        ctx.modifyWithoutHistory { $0.selection = Selection(rect: IntRect(x: 1100, y: 0, width: 20, height: 20), canvas: size) }
        gate.open()
        try await wait(for: tool)
        #expect(ctx.commits.count == 3)
        #expect([(1110, 10), (20, 20), (1050, 350)].map { ctx.document.selection?.coverage($0.0, $0.1) } == [1, 0, 1])

        stroke(20, 20, with: tool, ctx)
        stroke(800, 20, with: tool, ctx)
        ctx.modifyWithoutHistory { $0 = Document(size: IntSize(width: 1000, height: 900), background: nil) }
        try await wait(for: tool)
        #expect(ctx.commits.count == 3 && ctx.document.selection == nil)
    }

    @Test func smallCanvasQuickSelectionStrokesFinishInsideTheirEvents() {
        let ctx = SelectionTestContext(Document(size: IntSize(width: 512, height: 512), background: nil))
        var image = PixelBuffer(width: 512, height: 512, fill: selectionBlue)
        image.paste(PixelBuffer(width: 200, height: 512, fill: selectionRed), at: .zero)
        ctx.compositeOverride = image
        ctx.options.selection.quickSelectionSampleAllLayers = true
        ctx.options.selection.quickSelectionDiameter = 10
        let tool = ctx.tool(for: .quickSelection)
        for x in [20.0, 400] {
            tool.mouseDown(pointer(x, 20), ctx)
            #expect(ctx.document.selection?.coverage(Int(x), 20) == 1)
            tool.mouseUp(pointer(x, 20), ctx)
            #expect(!tool.hasPendingState)
        }
        #expect(ctx.commits.count == 2 && ctx.document.selection?.bounds == ctx.document.bounds)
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
