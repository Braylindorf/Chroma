import ChromaCore
@testable import ChromaTools
import CoreGraphics
import simd
import Testing

struct ResampleBlockTests {
    @Test func byteRasterCancelsBeforeReturningAnIntegerTranslation() {
        let size = IntSize(width: 41, height: 37)
        let input = RasterContent(buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: .rgba8)
        let mapping = ImageMapping(.identity)
        #expect(ImageResampler.raster(input, source: IntRect(size: size), mapping: mapping,
                                     interpolation: .bilinear, shouldContinue: { false }) == nil)
    }
}

extension ResampleBlockTests {
    private static let split = ResampleLimits(tilesPerSide: 1, sourcePixels: 144)
    private static let reference = ResampleLimits(tilesPerSide: 1, sourcePixels: 4096, usesMetal: false)

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f])
    func splitRasterMatchesCPUAcrossMappingAndFilterCases(_ format: PixelFormat) throws {
        let source = IntRect(x: -19, y: 11, width: 35, height: 29)
        let raster = fixture(source, format: format)
        let perspective = try #require(ImageMapping(source: source, quad: [
            CGPoint(x: -8.25, y: 2.75), CGPoint(x: 31.125, y: 7.25),
            CGPoint(x: 28.375, y: 39.25), CGPoint(x: -5.25, y: 26.125)
        ]))
        let cases: [(ImageMapping, Bool)] = [
            (ImageMapping(CGAffineTransform(rotationAngle: 0.123)), false),
            (ImageMapping(CGAffineTransform(a: 1, b: 0.25, c: -0.125, d: 1, tx: 0.375, ty: 0.25)), false),
            (perspective, false),
            (ImageMapping(CGAffineTransform(scaleX: 0.63, y: 0.54)), true),
            (ImageMapping(CGAffineTransform(scaleX: 1.4, y: 1.7)), false)
        ]
        for (mapping, area) in cases {
            let bounds = try #require(mapping.bounds(of: source))
            let clip = bounds.insetBy(dx: 1, dy: 1)
            for method in [Interpolation.nearestNeighbor, .bilinear, .bicubic] {
                let expected = try #require(ImageResampler.raster(raster, source: source, mapping: mapping,
                                                                   interpolation: method, area: area, clip: clip,
                                                                   limits: Self.reference))
                let actual = try #require(ImageResampler.raster(raster, source: source, mapping: mapping,
                                                                 interpolation: method, area: area, clip: clip,
                                                                 limits: Self.split))
                compare(actual, expected, in: bounds)
            }
        }
    }

    @Test func clippedSparseResultAtFarOffsetMatchesResamplingInPieces() throws {
        let source = IntRect(x: 90_000_002, y: -130_000_011, width: 29, height: 23)
        var raster = fixture(source, format: .rgba32f)
        let distant = IntRect(x: source.x + 900_000, y: source.y - 800_000, width: 1, height: 1)
        raster.writeFloatPixels([SIMD4(0.01, 0.35, 1.75, 1)], in: distant, selection: nil)
        let mapping = ImageMapping(CGAffineTransform(translationX: 0.375, y: -0.275))
        let plane = CGPath(rect: source.cgRect.insetBy(dx: 1, dy: 2), transform: nil)
        let output = mapping.rectifiedBounds(of: source, in: plane)
        let extent = source.union(distant)
        let whole = try #require(ImageResampler.raster(raster, source: extent, mapping: mapping,
                                                        interpolation: .bicubic, sourcePlane: plane, limits: Self.split))
        for x in stride(from: output.minX, to: output.maxX, by: 7) {
            let clip = IntRect(x: x, y: output.y, width: min(7, output.maxX - x), height: output.height)
            let piece = try #require(ImageResampler.raster(raster, source: extent, mapping: mapping, interpolation: .bicubic,
                                                            clip: clip, sourcePlane: plane, limits: Self.reference))
            #expect(whole.readFloatPixels(in: clip) == piece.readFloatPixels(in: clip))
        }
        #expect(whole.surface.tiles.count == 1)
    }

    @Test func masksKeepNonzeroOutsideCoverageAcrossBlocks() throws {
        let size = IntSize(width: 31, height: 26)
        let origin = IntPoint(x: -7, y: 22)
        let output = IntRect(x: -13, y: 5, width: 50, height: 58)
        let bytes = (0..<IntRect(size: size).area).map { UInt8(truncatingIfNeeded: $0 * 13) }
        let byteMask = GrayBuffer(width: size.width, height: size.height, data: bytes)
        let wordMask = GrayMask16(size: size, data: bytes.map { UInt16($0) * 251 + 17 })
        let cases: [(CGAffineTransform, Bool)] = [
            (CGAffineTransform(rotationAngle: 0.13), false),
            (CGAffineTransform(scaleX: 0.61, y: 0.63), true),
            (CGAffineTransform(scaleX: 1.13, y: 1.24), false)
        ]
        for (affine, area) in cases {
            let mapping = ImageMapping(affine)
            for method in [Interpolation.nearestNeighbor, .bilinear, .bicubic] {
                let expected = ImageResampler.gray(byteMask, origin: origin, output: output, mapping: mapping,
                                                   interpolation: method, area: area, outside: 193, limits: Self.reference)
                let actual = ImageResampler.gray(byteMask, origin: origin, output: output, mapping: mapping,
                                                 interpolation: method, area: area, outside: 193, limits: Self.split)
                #expect(zip(actual.data, expected.data).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
                #expect(actual[0, 0] == 193)
                let expected16 = ImageResampler.gray16(wordMask, origin: origin, output: output, mapping: mapping,
                                                       interpolation: method, area: area, outside: 48_003, limits: Self.reference)
                let actual16 = ImageResampler.gray16(wordMask, origin: origin, output: output, mapping: mapping,
                                                     interpolation: method, area: area, outside: 48_003, limits: Self.split)
                #expect(zip(actual16.data, expected16.data).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
                #expect(actual16.data.first == 48_003)
            }
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func cancellationDuringSubdivisionNeverPublishesPartialRaster(_ format: PixelFormat) {
        let source = IntRect(x: 0, y: 0, width: 41, height: 37)
        let raster = fixture(source, format: format)
        let mapping = ImageMapping(CGAffineTransform(rotationAngle: 0.125))
        var checks = 0
        let result = ImageResampler.raster(raster, source: source, mapping: mapping, interpolation: .bilinear,
                                           limits: Self.split, shouldContinue: {
            checks += 1
            return checks < 9
        })
        // The 16-bit path asks once more on its way out.
        #expect(checks == (format == .rgba16u ? 10 : 9))
        #expect(result == nil)
    }

    private func fixture(_ source: IntRect, format: PixelFormat) -> RasterContent {
        var raster = RasterContent(format: format, at: source.origin)
        if format == .rgba16u {
            raster.editExact16(in: source) { p, _ in
                let x = p.x - source.x, y = p.y - source.y
                return SIMD4(UInt16(19_000 + x * 131), UInt16(27_000 + y * 151), 7_019, UInt16(43_000 + x * 111))
            }
        } else {
            var samples = PixelBuffer(size: source.size)
            for y in 0..<source.height {
                for x in 0..<source.width {
                    samples.setPixel(x, y, SIMD4(0.125 + Float(x) / 256, 0.25 + Float(y) / 256, 0.5, 1))
                }
            }
            raster.write(samples, atDocument: source.origin)
        }
        return raster
    }

    private func compare(_ actual: RasterContent, _ expected: RasterContent, in rect: IntRect) {
        var maxError: Float = 0
        let exact = actual.surface.format == .rgba16u
        for y in rect.minY..<rect.maxY {
            for x in rect.minX..<rect.maxX {
                let point = IntPoint(x: x, y: y)
                if exact {
                    let a = actual.exact16Pixel(at: point) ?? .zero
                    let b = expected.exact16Pixel(at: point) ?? .zero
                    for c in 0..<4 { maxError = max(maxError, Float(abs(Int(a[c]) - Int(b[c])))) }
                } else {
                    let a = actual.pixel(atDocument: point)
                    let b = expected.pixel(atDocument: point)
                    for c in 0..<4 { maxError = max(maxError, abs(a[c] - b[c])) }
                }
            }
        }
        let tolerance: Float = switch actual.surface.format {
        case .rgba16u: 1
        case .rgba8: 1.01 / 255
        case .rgba16f: 0.0005
        case .rgba32f: 0.00005
        }
        #expect(maxError <= tolerance)
    }
}

extension ResampleBlockTests {
    @Test func exactNearestKeepsHiddenWords() throws {
        let source = IntRect(x: 18, y: -9, width: 30, height: 24)
        var raster = RasterContent(format: .rgba16u, at: source.origin)
        let hidden = SIMD4<UInt16>(8193, 1259, 32771, 0)
        raster.editExact16(in: source) { _, _ in hidden }
        let mapping = ImageMapping(CGAffineTransform(translationX: 0.25, y: 0.375))
        let result = try #require(ImageResampler.raster(raster, source: source, mapping: mapping,
                                                        interpolation: .nearestNeighbor, limits: Self.split))
        #expect(result.exact16Pixel(at: IntPoint(x: 33, y: 2)) == hidden)
    }
}

extension ResampleBlockTests {
    /// The horizon crosses the corner of the result, so a block there has points on both of its sides.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func blocksAcrossTheHorizonKeepTheirPixels(_ format: PixelFormat) throws {
        let source = IntRect(x: -19, y: 11, width: 35, height: 29)
        let raster = fixture(source, format: format)
        let turn = CGAffineTransform(translationX: 100, y: 20).rotated(by: 0.3)
        let quad = [CGPoint(x: 49, y: 0), CGPoint(x: 51, y: 0), CGPoint(x: 100, y: 100), CGPoint(x: 0, y: 100)]
        let mapping = try #require(ImageMapping(source: source, quad: quad.map { $0.applying(turn) }))
        let bounds = try #require(mapping.bounds(of: source))
        let depths = bounds.cgRect.corners.map { (mapping.inverse * SIMD3(Double($0.x), Double($0.y), 1)).z }
        #expect(depths.contains { $0 > 0 } && depths.contains { $0 < 0 })
        let pointwise = ResampleLimits(tilesPerSide: 1, sourcePixels: 0, usesMetal: false)
        for method in [Interpolation.nearestNeighbor, .bilinear, .bicubic] {
            let expected = try #require(ImageResampler.raster(raster, source: source, mapping: mapping,
                                                              interpolation: method, limits: pointwise))
            let actual = try #require(ImageResampler.raster(raster, source: source, mapping: mapping,
                                                            interpolation: method, limits: Self.reference))
            compare(actual, expected, in: bounds)
            #expect(!actual.surface.tiles.isEmpty)
        }
    }
}

extension ResampleBlockTests {
    /// Each 16-bit result starts from the layer's own tiles, so what the moved picture no longer covers has to be cleared.
    @Test func exactResultsLeaveNothingWhereThePictureWas() throws {
        let source = IntRect(x: 0, y: 0, width: Tile.size, height: Tile.size)
        let raster = plain(source, format: .rgba16u)
        let middle = CGFloat(Tile.size) / 2
        let turn = CGAffineTransform(translationX: middle, y: middle).rotated(by: .pi / 4).translatedBy(x: -middle, y: -middle)
        let cases = [(CGAffineTransform(scaleX: 0.3, y: 0.3), IntPoint(x: 30, y: 30)), (turn, IntPoint(x: 128, y: 128))]
        for (affine, kept) in cases {
            let result = try #require(ImageResampler.raster(raster, source: source, mapping: ImageMapping(affine),
                                                            interpolation: .bilinear, limits: Self.split))
            #expect(try #require(result.exact16Pixel(at: kept)).w > 20_000)
            for point in [IntPoint(x: 3, y: 250), IntPoint(x: 250, y: 3), IntPoint(x: 250, y: 250), IntPoint(x: 20, y: 225)] {
                #expect((result.exact16Pixel(at: point) ?? .zero) == .zero)
            }
        }
    }

    /// One color over the whole rectangle, which may be larger than `fixture`'s ramps allow.
    private func plain(_ source: IntRect, format: PixelFormat) -> RasterContent {
        var raster = RasterContent(format: format, at: source.origin)
        if format == .rgba16u {
            raster.editExact16(in: source) { _, _ in SIMD4(39_000, 21_000, 9_000, 52_000) }
        } else {
            raster.write(PixelBuffer(width: source.width, height: source.height, fill: RGBA(r: 0.6, g: 0.3, b: 0.15, a: 0.8)), atDocument: source.origin)
        }
        return raster
    }

    @Test func eachBlockIsVisitedOnce() {
        let size = IntSize(width: 3 * Tile.size, height: 3 * Tile.size)
        let raster = RasterContent(buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: .rgba8)
        let mapping = ImageMapping(CGAffineTransform(rotationAngle: 0.3))
        let source = IntRect(size: size)
        var visited: [IntRect] = []
        let blocks = ResampleBlocks(source: source, output: mapping.bounds(of: source) ?? .zero, mapping: mapping, limits: Self.split)
        #expect(blocks.visitAffected(by: raster, origin: .zero, sourcePlane: nil, exact: false, shouldContinue: { true }) {
            visited.append($0)
            return true
        })
        #expect(visited.count > 9)
        #expect(Set(visited).count == visited.count)
    }
}
