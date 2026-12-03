import ChromaCore
import Foundation
import Testing
@testable import ChromaRender

@Suite(.serialized) struct ExtendedFilterTests {
    @Test func photoSizedSourcesUseOneTexture() throws {
        let tiles = FilterTiles(limit: FilterTiles.textureLimit)
        let photo = IntRect(size: IntSize(width: 6000, height: 4000))
        var count = 0
        try tiles.forEach(in: photo, source: photo) { input, output in
            count += 1
            #expect(input == photo && output == photo)
        }
        #expect(count == 1)
        #expect(tiles.fits(photo.size))
        #expect(!tiles.fits(IntSize(width: 16_385, height: 1)))
    }

    @Test func extendedFlatPatchesKeepNativePrecision() throws {
        let size = IntSize(width: 17, height: 15)
        let color = SIMD4<Float>(1.567891, -0.321234, 0.1234567, 0.5)
        var baseline = RasterContent(surface: TiledSurface(format: .rgba32f))
        baseline.writeFloatPixels(Array(repeating: color, count: size.area), in: IntRect(size: size), selection: nil)
        let engine = FilterEngine()
        let filters: [Filter] = [
            .boxBlur(radius: 3), .gaussianBlur(radius: 3), .motionBlur(angle: 26, distance: 9),
            .radialBlur(amount: 50, zoom: true, center: CGPoint(x: 0.5, y: 0.5)),
            .radialBlur(amount: 50, zoom: false, center: CGPoint(x: 0.5, y: 0.5)),
            .surfaceBlur(radius: 3, threshold: 30), .unsharpMask(amount: 100, radius: 3, threshold: 0),
            .median(radius: 2), .offset(dx: 3, dy: -2, wrap: true),
            .twirl(angle: 110), .pinch(amount: 70), .spherize(amount: 65),
            .ripple(amount: 100, size: 2), .wave(wavelength: 17, amplitude: 6)
        ]
        for filter in filters {
            var raster = baseline
            try engine.apply(filter, to: &raster, canvas: size, selection: nil)
            // Every tap on a constant premultiplied patch has the same value.
            let actual = raster.readFloatPixels(in: IntRect(size: size))
            #expect(actual.allSatisfy { pixel in (0..<4).allSatisfy { abs(pixel[$0] - color[$0]) <= 0.000003 } },
                    "\(filter.kind) changed a constant patch")
        }
    }

    @Test(arguments: [Float(-1), Float(1)])
    func medianRanksLuminanceBeyondTheUnitRange(sign: Float) throws {
        let size = IntSize(width: 3, height: 3)
        let rect = IntRect(size: size)
        // The center is an extreme outlier. All nine Luma values are beyond the
        // unit range even after premultiplication.
        let values: [Float] = [3.125123, 4.541733, 2.253456, 5.634321, 9.56789,
                               7.723331, 8.532143, 6.631233, 2.783243]
        var raster = RasterContent(format: .rgba32f)
        raster.writeFloatPixels(values.map { SIMD4(sign * $0, sign * $0, sign * $0, 0.5) },
                                in: rect, selection: nil)
        try FilterEngine().apply(.median(radius: 1), to: &raster, canvas: size, selection: nil)
        let expected = sign * values.sorted()[4]
        #expect(raster.pixel(atDocument: IntPoint(x: 1, y: 1)) == SIMD4(expected, expected, expected, 0.5))
    }

    @Test(arguments: [IntSize(width: 16_401, height: 3), IntSize(width: 3, height: 16_401)])
    func blurPastMetalDimension(size: IntSize) throws {
        let engine = FilterEngine()
        let input = PixelBuffer(width: size.width, height: size.height, fill: RGBA(white: 0.5))
        let result = try engine.apply(.boxBlur(radius: 2), to: input)
        #expect(result == input)

        let bright = PixelBuffer(width: size.width, height: size.height, fill: RGBA(white: 0.75))
        let last = IntPoint(x: size.width - 1, y: size.height - 1)
        let formats: [(PixelFormat, ColorMode)] = [
            (.rgba8, .rgb), (.rgba16u, .grayscale), (.rgba16f, .lab), (.rgba32f, .rgb)
        ]
        for (format, mode) in formats {
            var raster = RasterContent(buffer: bright, format: format)
            try engine.apply(.solarize, to: &raster, canvas: size, selection: nil, mode: mode)
            let pixel = raster.pixel(atDocument: last)
            #expect(abs(pixel.x - 0.25) <= 1 / 255 && pixel.w == 1, "\(format) \(mode)")
        }
    }
}
