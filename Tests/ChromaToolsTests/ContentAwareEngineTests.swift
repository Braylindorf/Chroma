import ChromaCore
@testable import ChromaTools
import Testing

struct ContentAwareEngineTests {
    private let rect = IntRect(x: 0, y: 0, width: 84, height: 64)
    private let holeRect = IntRect(x: 29, y: 22, width: 21, height: 19)

    private func texture(x: Int, y: Int) -> SIMD4<Float> {
        // Sawtooth stripes with a second axis, including values that do not round-trip through Float16.
        let v = 0.12 + Float(x % 7) * 0.105 + Float(y % 5) * 0.025
        return SIMD4(v, v * 0.8, v * 0.55, 1)
    }

    private func fixture() -> (ContentAwarePixels, ContentAwareMask) {
        let values = (0..<rect.area).map { i in
            holeRect.contains(IntPoint(x: i % rect.width, y: i / rect.width))
                ? SIMD4<Float>(1, 0, 0, 1) : texture(x: i % rect.width, y: i / rect.width)
        }
        return (ContentAwarePixels(rect: rect, values: values),
                ContentAwareMask(rect: holeRect, coverage: GrayBuffer(size: holeRect.size, value: 255)))
    }

    @Test func metalAndCPUContinueTextureWithoutBoundaryStep() throws {
        let (image, hole) = fixture()
        let cpu = try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                     donorSelection: nil, backend: .cpu, cancellation: RetouchCancellation())
        let gpu = try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                     donorSelection: nil, backend: .metal, cancellation: RetouchCancellation())
        let repeatGPU = try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                           donorSelection: nil, backend: .metal, cancellation: RetouchCancellation())
        #expect(gpu.values == repeatGPU.values)
        let differences = zip(cpu.values, gpu.values).map { abs($0.x - $1.x) }
        #expect(differences.reduce(0, +) / Float(holeRect.area) < 0.015)
        var sceneError: Float = 0
        var seamError: Float = 0
        for y in holeRect.minY..<holeRect.maxY {
            for x in holeRect.minX..<holeRect.maxX {
                let expected = texture(x: x, y: y).x
                sceneError += abs(gpu[x, y].x - expected)
            }
            let outside = texture(x: holeRect.minX - 1, y: y).x
            let expectedGradient = texture(x: holeRect.minX, y: y).x - outside
            let actualGradient = gpu[holeRect.minX, y].x - outside
            seamError += abs(actualGradient - expectedGradient)
        }
        #expect(sceneError / Float(holeRect.area) < 0.065)
        #expect(seamError / Float(holeRect.height) < 0.05)
        #expect(gpu.values.allSatisfy { $0.w == 1 })
    }

    @Test func rejectsTransparentOrUnselectedDonorsAndHonorsCancellation() {
        let (image, hole) = fixture()
        var nearClear = ContentAwarePixels(rect: rect, values: Array(repeating: .zero, count: rect.area))
        nearClear.values[0] = SIMD4(1, 0, 0, 1)
        #expect(throws: ContentAwareError.noDonor) {
            try PatchMatch.fill(target: image, donor: nearClear, hole: hole, exclude: hole,
                                donorSelection: nil, backend: .cpu, cancellation: RetouchCancellation())
        }
        #expect(throws: ContentAwareError.noDonor) {
            try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                donorSelection: GrayBuffer(size: rect.size), cancellation: RetouchCancellation())
        }
        let cancellation = RetouchCancellation()
        cancellation.cancel()
        #expect(throws: CancellationError.self) {
            try PatchMatch.fill(target: image, donor: image, hole: hole, exclude: hole,
                                donorSelection: nil, cancellation: cancellation)
        }
    }

    @MainActor
    private func maskEdit(depth: BitDepth, outside: UInt8, holeRect: IntRect,
                          donor: UInt8) throws -> (LayerMask, LayerMask) {
        let ctx = MockToolContext(Document(size: rect.size, pixelFormat: depth.pixelFormat, background: nil))
        let origin = IntPoint(x: 34, y: 12)
        var mask = LayerMask(size: IntSize(width: 30, height: 35), fill: outside, origin: origin)
        mask.buffer[4, 4] = 200
        if depth == .sixteen { mask.promoteTo16Bit() }
        var layer = Layer.pixels("Offset", format: depth.pixelFormat)
        layer.mask = mask
        ctx.document.insert(layer, above: nil)
        ctx.document.setActiveLayer(layer.id)
        ctx.paintTarget = .mask

        var coverage = GrayBuffer(size: rect.size)
        var selected = GrayBuffer(size: holeRect.size, value: 255)
        selected[2, 2] = 0
        selected[3, 2] = 128
        coverage.placeCoverage(selected, at: holeRect.origin)
        let selection = Selection(mask: coverage)
        ctx.document.selection = selection
        let destination = try #require(PaintDestination(ctx, allowsExact16: true))
        let clippedSelection = try ContentAwareMask(selection, canvas: rect)
        let hole = try #require(clippedSelection)
        var options = ContentAwareOptions()
        options.color = 0
        let sample: ContentAwareSampler = { region in
            Array(repeating: grayPixel(donor), count: region.area)
        }
        let edit = ContentAwareEdit(destination: destination, sample: sample, options: options, mode: .rgb)
        let result = try edit.apply(.fill(donorSelection: nil), hole: hole, cancellation: RetouchCancellation())
        guard case .mask(let edited) = result.image else { throw ContentAwareError.unavailable }
        return (mask, edited)
    }

    @MainActor @Test(arguments: [BitDepth.eight, .sixteen], [UInt8(0), 255])
    func fillWritesPastOffsetMaskEdgeAndHonorsSelection(_ depth: BitDepth, _ outside: UInt8) throws {
        // The first edit crosses the left stored edge. The second never intersects the stored mask.
        for region in [IntRect(x: 27, y: 23, width: 16, height: 11), IntRect(x: 15, y: 23, width: 12, height: 11)] {
            let (before, after) = try maskEdit(depth: depth, outside: outside, holeRect: region, donor: 70)
            #expect(after.identity == before.identity)
            #expect(after.revision != before.revision)
            #expect(after.is16Bit == (depth == .sixteen))
            let outsideCode = UInt16(outside) * 257
            let blend = Float(outside) + (70 - Float(outside)) * 128 / 255
            let feathered = depth == .sixteen ? UInt16((blend * 257).rounded()) : UInt16(blend.rounded()) * 257
            #expect(after.code(atDocument: region.origin) == 70 * 257)
            #expect(after.code(atDocument: IntPoint(x: region.maxX - 1, y: region.maxY - 1)) == 70 * 257)
            #expect(after.code(atDocument: region.origin + IntPoint(x: 2, y: 2)) == outsideCode)
            #expect(after.code(atDocument: region.origin + IntPoint(x: 3, y: 2)) == feathered)
            #expect(after.code(atDocument: region.origin + IntPoint(x: -1, y: 0)) == outsideCode)
            #expect(after.code(atDocument: IntPoint(x: 38, y: 16)) == 200 * 257)
        }
    }

    @MainActor @Test(arguments: [BitDepth.eight, .sixteen], [UInt8(0), 255])
    func noopFillPreservesOffsetMaskStorage(_ depth: BitDepth, _ outside: UInt8) throws {
        let region = IntRect(x: 27, y: 23, width: 16, height: 11)
        let (before, after) = try maskEdit(depth: depth, outside: outside, holeRect: region, donor: outside)
        #expect(after.revision == before.revision)
        #expect(after.origin == before.origin)
        #expect(after.buffer == before.buffer)
        #expect(after.wordBuffer == before.wordBuffer)
    }
}
