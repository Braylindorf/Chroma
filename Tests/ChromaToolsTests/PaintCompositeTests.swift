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
        #expect(composite.allocatedPixels == size.area)
        #expect(!composite.failed)
    }

    @Test(arguments: [IntSize(width: 1, height: 65_536), IntSize(width: 65_536, height: 1)])
    func noncontiguousFloodStoresOnlyCanvasPixels(_ size: IntSize) throws {
        let recorder = Recorder(Self.picture(size))
        let composite = PaintComposite(size: size, sample: recorder.read)
        #expect(composite.pixel(0, 0) == recorder.image.pixel(0, 0))
        try #require(composite.allocatedPixels == PaintComposite.blockSide)

        let area = IntRect(size: size)
        let flood = FloodFill(area: area, selection: nil, seed: area.origin, tolerance: 0)
        let actual = flood.coverage(from: .composite(composite), contiguous: false, antialias: false)
        let expected = flood.coverage(from: .buffer(recorder.image), contiguous: false, antialias: false)
        #expect(actual.bounds == expected.bounds)
        #expect((0..<size.height).allSatisfy { y in
            (0..<size.width).allSatisfy { x in actual[x, y] == expected[x, y] }
        })
        #expect(composite.allocatedPixels == size.area)
        #expect(composite.pixel(size.width - 1, size.height - 1) == recorder.image.pixel(size.width - 1, size.height - 1))
        #expect(composite.read(area).data == recorder.image.data)
        #expect(recorder.area == size.area)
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

    @Test(arguments: [false, true])
    func contiguousBucketReadsOnlyTheBlocksReachedByTheFlood(crossesBlock: Bool) throws {
        let side = PaintComposite.blockSide
        let size = IntSize(width: 3 * side, height: 2 * side)
        let seed = IntPoint(x: crossesBlock ? side - 1 : side + 40, y: side + 20)
        var image = PixelBuffer(width: size.width, height: size.height, fill: .white)
        image.paste(PixelBuffer(width: 9, height: 5, fill: .black), at: seed)
        image.setPixel(seed.x + 9, seed.y, RGBA(white: 2 / 255).premultiplied)
        image.setPixel(2 * side + 30, 10, RGBA.black.premultiplied)
        let recorder = Recorder(image)
        let ctx = MockToolContext(Document(size: size, pixelFormat: .rgba8, background: nil))
        ctx.regionSource = recorder.read
        ctx.foregroundColor = paintRed
        ctx.options.paint.fillSampleAllLayers = true
        ctx.options.paint.fillContiguous = true
        ctx.options.paint.fillAntiAlias = true
        ctx.options.paint.fillTolerance = 0
        let bucket = try #require(PaintTools.make(.paintBucket))
        click(bucket, paintEvent(Double(seed.x), Double(seed.y)), ctx)

        #expect(ctx.actions == ["Paint Bucket Tool"])
        #expect(ctx.composites == 0)
        #expect(recorder.area == (crossesBlock ? 2 : 1) * side * side)
        let raster = try #require(ctx.document.activeLayer?.raster)
        let actual = SelectionOps.fromAlpha(of: raster, canvas: size).mask
        let flood = FloodFill(area: image.bounds, selection: nil, seed: seed, tolerance: 0)
        let expected = flood.coverage(from: .buffer(image), contiguous: true, antialias: true)
        #expect(actual.nonZeroBounds() == expected.bounds)
        for y in expected.bounds.minY..<expected.bounds.maxY {
            for x in expected.bounds.minX..<expected.bounds.maxX {
                #expect(actual[x, y] == expected[x, y])
            }
        }
        #expect(ctx.color(seed.x, seed.y) == paintRed)
        #expect((1...254).contains(actual[seed.x + 9, seed.y]))
        #expect(actual[2 * side + 30, 10] == 0)
    }

    /// Each request waits for the GPU, so a fill across the canvas must not make one for every block. It still composites
    /// each block once, and never more than a bounded area together.
    @Test(arguments: [true, false])
    func wideFillsCompositeBlocksTogether(contiguous: Bool) throws {
        let seed = IntPoint(x: 1300, y: 900)
        let size = IntSize(width: 3000, height: 2000)
        var image = PixelBuffer(width: size.width, height: size.height, fill: .white)
        // A mark on the way in each block row, so that the coverage shows which pixels were read.
        for y in stride(from: 100, to: size.height, by: 300) {
            image.paste(PixelBuffer(width: 40, height: 9, fill: .black), at: IntPoint(x: (y * 7) % 2900, y: y))
        }
        let recorder = Recorder(image)
        let composite = PaintComposite(size: size, sample: recorder.read)
        let flood = FloodFill(area: IntRect(size: size), selection: nil, seed: seed, tolerance: 0)
        let actual = flood.coverage(from: .composite(composite), contiguous: contiguous, antialias: true)
        let expected = flood.coverage(from: .buffer(image), contiguous: contiguous, antialias: true)
        #expect(actual.bounds == expected.bounds)
        #expect(stride(from: 0, to: size.height, by: 3).allSatisfy { y in
            stride(from: y % 7, to: size.width, by: 7).allSatisfy { x in actual[x, y] == expected[x, y] }
        })

        let side = PaintComposite.blockSide, rects = recorder.rects.withLock { $0 }
        #expect(rects.count <= 14, "\(rects.count) requests for 24 blocks")
        #expect(rects.prefix(4).allSatisfy { $0.width <= side && $0.height <= side }, "a small fill pays for single blocks")
        #expect(rects.allSatisfy { $0.area <= 4 * side * side })
        #expect(recorder.area == size.area, "each block is composited once")
        #expect(composite.allocatedPixels == size.area)
    }

    /// A fill that has already spread stays near the blocks it reaches.
    @Test func aNarrowFillLeavesDistantBlocksAlone() {
        let side = PaintComposite.blockSide
        let size = IntSize(width: 10 * side, height: 6 * side)
        var image = PixelBuffer(width: size.width, height: size.height, fill: .white)
        image.paste(PixelBuffer(width: size.width, height: 3, fill: .black), at: IntPoint(x: 0, y: 20))
        let recorder = Recorder(image)
        let composite = PaintComposite(size: size, sample: recorder.read)
        let flood = FloodFill(area: IntRect(size: size), selection: nil, seed: IntPoint(x: 5, y: 21), tolerance: 0)
        let coverage = flood.coverage(from: .composite(composite), contiguous: true, antialias: false)
        #expect(coverage.bounds == IntRect(x: 0, y: 20, width: size.width, height: 3))
        #expect(recorder.area <= 2 * 10 * side * side)
        #expect(recorder.rects.withLock { $0.allSatisfy { $0.maxY <= 2 * side } })
    }

    @Test(arguments: [true, false])
    func wideFloatFloodReusesCompositeTilesOnTheNextRow(contiguous: Bool) throws {
        let area = IntRect(x: 10, y: 50, width: Tile.size * 9, height: 6)
        let flood = FloodFill(area: area, selection: nil, seed: area.origin, tolerance: 0)
        let sampled = Mutex(0)
        let coverage = flood.preciseCoverage(sample: { rect in
            sampled.withLock { $0 += rect.area }
            return Array(repeating: SIMD4(1.0002, 0, 0, 1), count: rect.area)
        }, contiguous: contiguous, antialias: false)
        #expect(coverage?.bounds == IntRect(size: area.size))
        #expect(sampled.withLock { $0 } == area.area)
        let broken = flood.preciseCoverage(sample: { _ in [] }, contiguous: contiguous, antialias: false)
        #expect(broken == nil)
    }

    @Test func contiguousBucketDiscardsTheFillWhenTheNextBlockFails() throws {
        struct Failure: Error {}
        let side = PaintComposite.blockSide
        let recorder = Recorder(PixelBuffer(width: side, height: 1, fill: .black))
        let ctx = MockToolContext(width: side + 1, height: 1, background: .white)
        ctx.regionSource = { rect in
            guard rect.maxX <= side else { throw Failure() }
            return try recorder.read(rect)
        }
        ctx.options.paint.fillSampleAllLayers = true
        ctx.options.paint.fillContiguous = true
        let bucket = try #require(PaintTools.make(.paintBucket))
        click(bucket, paintEvent(Double(side - 1), 0), ctx)

        #expect(recorder.area == side)
        #expect(ctx.actions.isEmpty && ctx.dirty.isEmpty)
        #expect(ctx.color(side - 1, 0) == .white)
        #expect(ctx.messages.count == 1)
    }

    @Test(arguments: [false, true])
    func bucketReportsCompositeFailureOnce(deferred: Bool) throws {
        struct Failure: Error {}
        let ctx = MockToolContext(background: .white)
        ctx.regionSource = { _ in throw Failure() }
        ctx.supportsDeferredBrushCommit = deferred
        ctx.options.paint.fillSampleAllLayers = true
        let bucket = try #require(PaintTools.make(.paintBucket))
        click(bucket, paintEvent(1, 1), ctx)
        bucket.commitPending(ctx)
        bucket.commitPending(ctx)
        #expect(ctx.messages.count == 1 && ctx.messages.first?.contains("composite") == true)
        #expect(ctx.actions.isEmpty && ctx.dirty.isEmpty)
        #expect(ctx.color(1, 1) == .white)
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
