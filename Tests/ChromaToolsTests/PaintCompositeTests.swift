import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Synchronization
import Testing

/// What Sample All Layers strokes composite: the blocks they touch, once, with the same result as the whole image.
@MainActor @Suite struct PaintCompositeTests {
    /// Records the rectangles a tool asks for.
    private final class Recorder: Sendable {
        let rects = Mutex<[IntRect]>([])
        let image: PixelBuffer
        init(_ image: PixelBuffer) { self.image = image }
        @Sendable func read(_ rect: IntRect) throws -> PixelBuffer {
            rects.withLock { $0.append(rect) }
            return image.cropped(to: rect)
        }
        var area: Int { rects.withLock { $0.reduce(0) { $0 + $1.area } } }
    }

    private static func picture(_ size: IntSize) -> PixelBuffer {
        var image = PixelBuffer(width: size.width, height: size.height)
        for y in 0..<size.height {
            for x in 0..<size.width {
                image.setPixel(x, y, SIMD4(Float(x % 97) / 97, Float(y % 89) / 89, Float((x + y) % 31) / 31, 1))
            }
        }
        return image
    }

    @Test func readsMatchTheImageAndCompositeEachBlockOnce() {
        let size = IntSize(width: 1300, height: 700)
        let recorder = Recorder(Self.picture(size))
        let composite = PaintComposite(size: size, sample: recorder.read)
        #expect(recorder.area == 0, "nothing is composited before the first read")
        for rect in [IntRect(x: 500, y: 500, width: 40, height: 30), IntRect(x: -20, y: -10, width: 60, height: 40),
                     IntRect(x: 1250, y: 650, width: 100, height: 100), IntRect(x: 0, y: 0, width: 1300, height: 700)] {
            #expect(composite.read(rect).data == recorder.image.cropped(to: rect).data)
        }
        #expect(composite.pixel(777, 333) == recorder.image.pixel(777, 333))
        #expect(composite.pixel(-1, 3) == .zero && composite.pixel(3, 700) == .zero)
        let requests = recorder.rects.withLock { $0.count }
        _ = composite.read(IntRect(size: size))
        #expect(recorder.rects.withLock { $0.count } == requests)
        #expect(!composite.failed)
    }

    @Test func concurrentReadsShareBlocks() {
        let size = IntSize(width: 1100, height: 1100)
        let recorder = Recorder(Self.picture(size))
        let composite = PaintComposite(size: size, sample: recorder.read)
        let wrong = Atomic(0)
        DispatchQueue.concurrentPerform(iterations: 64) { n in
            for i in 0..<400 {
                let x = (n * 131 + i * 977) % size.width, y = (n * 71 + i * 613) % size.height
                if composite.pixel(x, y) != recorder.image.pixel(x, y) { wrong.add(1, ordering: .relaxed) }
            }
        }
        #expect(wrong.load(ordering: .relaxed) == 0)
        #expect(recorder.area == size.area)
    }

    @Test(arguments: [ToolID.smudge, .blur, .cloneStamp, .spotHealing])
    func strokesCompositeOnlyWhatTheyTouch(_ id: ToolID) throws {
        let size = IntSize(width: 2600, height: 2600)
        let recorder = Recorder(Self.picture(size))
        func stroke(regions: Bool) throws -> MockToolContext {
            let ctx = MockToolContext(width: size.width, height: size.height)
            ctx.merged = recorder.image
            if regions { ctx.regionSource = recorder.read }
            ctx.options.paint.retouchSampleAllLayers = true
            ctx.options.paint.cloneSampleAllLayers = true
            ctx.options.paint.healingSampleAllLayers = true
            let tool = try #require(PaintTools.make(id))
            if id == .cloneStamp { click(tool, paintEvent(700, 700, .option), ctx) }
            for y in [600.0, 660] {
                tool.mouseDown(paintEvent(600, y), ctx)
                for x in stride(from: 610.0, through: 680, by: 10) { tool.mouseDragged(paintEvent(x, y), ctx) }
                tool.mouseUp(paintEvent(680, y), ctx)
            }
            return ctx
        }
        let whole = try stroke(regions: false)
        #expect(recorder.area == 0)
        let parts = try stroke(regions: true)
        #expect(parts.composites == 0)
        #expect(recorder.area > 0 && recorder.area <= size.area / 4, "\(recorder.area) of \(size.area)")
        let area = IntRect(x: 500, y: 500, width: 300, height: 300)
        let expected = try #require(whole.document.activeLayer?.raster?.read(documentRect: area))
        #expect(expected.data.contains { $0 != 0 }, "the stroke drew nothing")
        #expect(parts.document.activeLayer?.raster?.read(documentRect: area).data == expected.data)
    }

    @Test func aFailedBlockEndsTheStrokeWithAMessage() throws {
        struct Failure: Error {}
        let ctx = MockToolContext(background: .white)
        ctx.regionSource = { _ in throw Failure() }
        ctx.options.paint.retouchSampleAllLayers = true
        let tool = try #require(PaintTools.make(.blur))
        click(tool, paintEvent(18.5, 16.5), ctx)
        #expect(ctx.color(18, 16) == .white)
        #expect(ctx.actions.isEmpty)
        #expect(ctx.messages.contains { $0.contains("sample") })
    }
}
