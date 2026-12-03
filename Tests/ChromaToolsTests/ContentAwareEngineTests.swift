import ChromaCore
import CoreGraphics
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

    nonisolated private static let moveFormats = [ColorMode.rgb, .grayscale, .lab, .bitmap]
        .flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    @MainActor
    private func moveFixture(mode: ColorMode, depth: BitDepth, region: IntRect,
                             sample: (Int, Int) -> (RGBA, UInt8)) throws -> (ContentAwareEdit, ContentAwareMask) {
        var document = Document(size: rect.size, pixelFormat: depth.pixelFormat, background: nil)
        document.colorMode = mode
        document.bitDepth = depth
        let format = document.pixelFormat
        var layer = Layer.pixels("Lift", format: format)
        var coverage = GrayBuffer(size: region.size)
        layer.withPixels { raster in
            _ = raster.surface.editTileBytes(at: TileCoord(x: 0, y: 0)) { bytes in
                for y in 0..<region.height {
                    for x in 0..<region.width {
                        let (color, code) = sample(x, y)
                        coverage[x, y] = code
                        PixelConversion.write(document.constrainColor(color).premultiplied, to: bytes,
                                              at: (y + region.y) * Tile.size + x + region.x, format: format)
                    }
                }
                return true
            }
        }
        document.insert(layer, above: nil)
        document.setActiveLayer(layer.id)
        let ctx = MockToolContext(document)
        let destination = try #require(PaintDestination(ctx, allowsExact16: true))
        var options = ContentAwareOptions()
        options.moveMode = .extend
        options.color = 0
        options.structure = 7
        return (ContentAwareEdit(destination: destination, sample: nil, options: options, mode: mode),
                ContentAwareMask(rect: region, coverage: coverage))
    }

    @MainActor @Test(arguments: moveFormats)
    func affineMoveMatchesIndependentBilinearAndPermutationReference(_ mode: ColorMode, _ depth: BitDepth) throws {
        let source = IntRect(x: 5, y: 6, width: 9, height: 8)
        let (edit, hole) = try moveFixture(mode: mode, depth: depth, region: source) { x, y in
            (RGBA(r: Float((x + 3 * y) % 7) / 6, g: Float((2 * x + y) % 9) / 8,
                  b: Float((x + y) % 5) / 4, a: Float((x + 2 * y) % 5) / 4),
             UInt8(48 + (31 * x + 17 * y) % 208))
        }
        let tolerance: Float = switch depth {
        case .one, .eight: 2 / 255
        case .sixteen: 3 / 65_535
        case .thirtyTwo: 3e-6
        }
        // Local source positions map into a clear, disjoint part of the canvas.
        let placement = CGAffineTransform(translationX: 48, y: 20)
        let transforms: [(CGAffineTransform, Bool)] = [
            (placement.scaledBy(x: 2, y: 2), false),
            (placement.scaledBy(x: 1.5, y: 2.25), false),
            (placement.rotated(by: .pi / 6), false),
            (placement.translatedBy(x: 4, y: 7).scaledBy(x: 2, y: 1.5), false),
            (placement.scaledBy(x: -1, y: 1), true),
            (placement.rotated(by: .pi / 2), true)
        ]
        for (localToDrop, permutation) in transforms {
            let map = ImageMapping(localToDrop.translatedBy(x: -CGFloat(source.x), y: -CGFloat(source.y)))
            let result = try edit.apply(.move(source: hole, mapping: map), hole: hole, cancellation: RetouchCancellation())
            let mask = try #require(result.selection?.mask)
            let inverse = localToDrop.inverted()
            var tested = 0
            for y in 17..<45 {
                for x in 32..<74 {
                    let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5).applying(inverse)
                    // Interior pixels exercise the interpolator independently of boundary coverage and fringe.
                    let margin = permutation ? 1.0 : 1.5
                    guard p.x >= margin, p.x <= CGFloat(source.width) - margin,
                          p.y >= margin, p.y <= CGFloat(source.height) - margin else { continue }
                    let left = Int((p.x - 0.5).rounded(.down)), top = Int((p.y - 0.5).rounded(.down))
                    var expected = SIMD4<Float>.zero
                    var weight = 0.0
                    for sy in top...top + 1 {
                        for sx in left...left + 1 where sx < source.width && sy < source.height {
                            let dx = abs(p.x - (Double(sx) + 0.5)), dy = abs(p.y - (Double(sy) + 0.5))
                            let coefficient = (1 - dx) * (1 - dy)
                            let u = sx + source.x, v = sy + source.y
                            let covered = coefficient * Double(hole[u, v]) / 255
                            expected += edit.destination.original.pixel(u, v) * Float(covered)
                            weight += covered
                        }
                    }
                    let maskCode = UInt8((255 * weight).rounded())
                    if permutation { #expect(mask[x, y] == maskCode) }
                    else { #expect(abs(Int(mask[x, y]) - Int(maskCode)) <= 1) }
                    let pixel = result.image.pixel(x, y)
                    // Use the measured byte when comparing color so byte rounding near half codes is independent.
                    expected *= Float(Double(mask[x, y]) / (255 * weight))
                    #expect((0..<4).allSatisfy { abs(expected[$0] - pixel[$0]) <= tolerance })
                    if permutation {
                        let original = edit.destination.original.pixel(source.x + Int(p.x), source.y + Int(p.y))
                        if depth == .thirtyTwo { #expect(pixel == original * (Float(maskCode) / 255)) }
                    }
                    tested += 1
                }
            }
            #expect(tested > 20)
        }
    }

    @MainActor @Test func rotatedMinificationAveragesCheckerboardAndPreservesAssociatedColor() throws {
        let source = IntRect(x: 2, y: 2, width: 32, height: 32)
        for clear in [false, true] {
            let (edit, hole) = try moveFixture(mode: .rgb, depth: .thirtyTwo, region: source) { x, y in
                let bright = (x + y).isMultiple(of: 2)
                return (RGBA(r: bright ? 1 : 0, g: 0, b: 0, a: bright || !clear ? 1 : 0),
                        bright ? 255 : 127)
            }
            for angle in [0.0, Double.pi / 7] {
                let transform = CGAffineTransform(translationX: 57, y: 40).rotated(by: angle)
                    .scaledBy(x: 0.25, y: 0.25).translatedBy(x: -18, y: -18)
                let result = try edit.apply(.move(source: hole, mapping: ImageMapping(transform)),
                                            hole: hole, cancellation: RetouchCancellation())
                for y in 38...41 {
                    for x in 55...58 {
                        let pixel = result.image.pixel(x, y)
                        #expect(result.selection?.mask[x, y] == 191)
                        #expect(abs(pixel.x - 0.5) < 1e-6)
                        #expect(abs(pixel.w - (clear ? 0.5 : 191 / 255)) < 1e-6)
                    }
                }
            }
        }
    }

    @MainActor @Test func affineMoveEngineRefusesNativeCMYK() throws {
        let source = IntRect(x: 2, y: 2, width: 4, height: 4)
        let (fixture, hole) = try moveFixture(mode: .rgb, depth: .eight, region: source) { _, _ in (.white, 255) }
        let edit = ContentAwareEdit(destination: fixture.destination, sample: nil, options: fixture.options, mode: .cmyk)
        let map = ImageMapping(CGAffineTransform(translationX: 35, y: 30).scaledBy(x: 2, y: 2))
        #expect(throws: ContentAwareError.unavailable) {
            try edit.apply(.move(source: hole, mapping: map), hole: hole, cancellation: RetouchCancellation())
        }
    }
}
