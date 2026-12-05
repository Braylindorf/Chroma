import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Metal
import Testing

struct ImageResamplerPrecisionTests {
    private let precise = SIMD4<Float>(0.5003, -0.032003, 2.0005, 0.81257)
    private let alternate = SIMD4<Float>(0.10002, -0.015601, 90_001.25, 0.50017)

    @Test func metalFloat32TexturesPreserveNativeValuesAcrossBlocks() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        _ = try #require(MetalImageResampler.shared)
        let input = IntRect(x: -12, y: 17, width: 2, height: 2)
        let output = IntRect(x: 0, y: 0, width: 4097, height: 301)
        var raster = RasterContent(format: .rgba32f, at: input.origin)
        raster.writeFloatPixels([precise, alternate, precise, alternate], in: input, selection: nil)
        let scale = CGAffineTransform(translationX: 12, y: -17)
            .concatenating(CGAffineTransform(scaleX: 2048.5, y: 150.5))
        let warped = try #require(ImageResampler.raster(raster, source: input, mapping: ImageMapping(scale),
                                                        interpolation: .nearestNeighbor, clip: output,
                                                        limits: ResampleLimits(tilesPerSide: 1)))
        #expect(warped.surface.format == .rgba32f)
        #expect(warped.pixel(atDocument: IntPoint(x: 2047, y: 255)) == precise)
        #expect(warped.pixel(atDocument: IntPoint(x: 2049, y: 256)) == alternate)
        #expect(warped.pixel(atDocument: IntPoint(x: 4096, y: 300)) == alternate)
    }

    @Test func sparseCPUResamplingInterpolatesFloat32WithoutHalfConversion() throws {
        let far = IntPoint(x: 2_000_000, y: -19)
        let origin = IntPoint(x: -3, y: -19)
        var raster = RasterContent(format: .rgba32f, at: origin)
        raster.writeFloatPixels([precise, alternate], in: IntRect(x: origin.x, y: origin.y, width: 2, height: 1),
                                selection: nil)
        raster.writeFloatPixels([precise], in: IntRect(x: far.x, y: far.y, width: 1, height: 1), selection: nil)
        let source = try #require(raster.contentBounds())
        let clip = IntRect(x: origin.x, y: origin.y, width: 3, height: 1)
        let mapping = ImageMapping(CGAffineTransform(translationX: 0.25, y: 0))
        // The clip covers only one of the two far-separated tiles.
        let moved = try #require(ImageResampler.raster(raster, source: source, mapping: mapping,
                                                       interpolation: .bilinear, clip: clip,
                                                       limits: ResampleLimits(usesMetal: false)))
        let expected = precise * 0.25 + alternate * 0.75
        #expect(moved.pixel(atDocument: IntPoint(x: origin.x + 1, y: origin.y)) == expected)
        #expect(moved.surface.tiles.count == 1)
    }

    @Test func clippedIntegerTranslationCopiesFloat32PixelsExactly() throws {
        let input = IntRect(x: -9, y: 2, width: 2, height: 2)
        var raster = RasterContent(format: .rgba32f, at: input.origin)
        raster.writeFloatPixels([precise, alternate, precise, alternate], in: input, selection: nil)
        let delta = IntPoint(x: 11, y: -3)
        let mapping = ImageMapping(CGAffineTransform(translationX: Double(delta.x), y: Double(delta.y)))
        let clip = IntRect(x: 3, y: -1, width: 1, height: 2)
        let moved = try #require(ImageResampler.raster(raster, source: input, mapping: mapping,
                                                       interpolation: .nearestNeighbor, clip: clip))
        #expect(moved.readFloatPixels(in: clip) == [alternate, alternate])
        #expect(moved.contentBounds() == clip)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f])
    func legacyTileBytesMatchBase(_ format: PixelFormat) throws {
        let source = IntRect(x: -3, y: 5, width: 18, height: 14)
        var pixels = PixelBuffer(size: source.size)
        for y in 0..<pixels.height {
            for x in 0..<pixels.width {
                let a = Float((x + y) % 7 + 1) / 8
                pixels.setPixel(x, y, SIMD4(Float(x % 8) * a / 8, Float(y % 8) * a / 8, a / 2, a))
            }
        }
        let raster = RasterContent(buffer: pixels, at: source.origin, format: format)
        let cases: [(CGAffineTransform, Interpolation, Bool)] = [
            (CGAffineTransform(translationX: 0.25, y: -0.25), .bilinear, false),
            (CGAffineTransform(scaleX: 0.5, y: 0.5), .bicubic, true),
            (CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0), .nearestNeighbor, false),
            (CGAffineTransform(translationX: -0.25, y: 0.25), .bicubic, false)
        ]
        // Reference digests of native tile bytes from the original resampler. The RGB8 CPU
        // sampler reads straight-alpha tiles directly, while the GPU starts with premultiplied half.
        let expected: [UInt64] = if format == .rgba16f {
            [0xf7cb08bb7c4f5fd5, 0x8f5ccd2c102232b4, 0xe1d80c391da936be, 0x64b2428d092e5252]
        } else if MetalImageResampler.shared != nil {
            [0xfc68bdf929264fea, 0x1626a9d03dba9e96, 0x5bc763961777009d, 0x0d4159ccb45f29c0]
        } else {
            [0x2241afa314b974c3, 0xc254af63e1f9d118, 0x5bc763961777009d, 0x98f36dfa82924594]
        }
        let offsets = [IntPoint(x: -3, y: 4), IntPoint(x: -2, y: 2), IntPoint(x: -19, y: -3), IntPoint(x: -4, y: 5)]
        for (index, (affine, interpolation, area)) in cases.enumerated() {
            let result = try #require(ImageResampler.raster(raster, source: source, mapping: ImageMapping(affine),
                                                            interpolation: interpolation, area: area))
            let tile = try #require(result.surface.tiles[TileCoord(x: 0, y: 0)])
            #expect(result.surface.tiles.count == 1 && tile.format == format)
            #expect(result.offset == offsets[index])
            let digest = tile.withUnsafeBytes { bytes in
                bytes.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
            }
            #expect(digest == expected[index], "Interpolation case \(index)")
        }
    }
}
