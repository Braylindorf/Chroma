import ChromaCore
import Foundation
import Testing
@testable import ChromaRender

@Suite(.serialized) struct FilterEngineTests {
    @Test func everyFilterProducesFinitePremultipliedPixels() throws {
        let engine = FilterEngine()
        let input = pattern(width: 47, height: 39)
        for kind in FilterKind.allCases {
            let filter: Filter = kind == .offset ? .offset(dx: -4, dy: 3, wrap: true) : kind.defaultValue()
            let result = try engine.apply(filter, to: input)
            #expect(result.size == input.size, "\(kind)")
            #expect(result != input, "\(kind) did not change the fixture")
            let invalidPixel = stride(from: 0, to: result.data.count, by: 4).first { i in
                let alpha = result.data[i + 3]
                return !(0...1).contains(alpha) || result.data[i..<(i + 3)].contains { !(0...alpha).contains($0) }
            }
            #expect(invalidPixel == nil, "\(kind) produced invalid premultiplied data")
        }
    }

    @Test func blurReducesContrastAndBiggerRadiiRemainStable() throws {
        let engine = FilterEngine()
        var input = PixelBuffer(width: 129, height: 81, fill: .black)
        for y in 0..<input.height {
            for x in 0..<input.width where (x + y).isMultiple(of: 2) {
                input.setPixel(x, y, RGBA.white.premultiplied)
            }
        }
        let blurFilters: [Filter] = [.gaussianBlur(radius: 2), .boxBlur(radius: 2)]
        for filter in blurFilters {
            let out = try engine.apply(filter, to: input)
            #expect(abs(out.pixel(64, 40).x - 0.5) < 0.05)
            #expect(out.pixel(64, 40).w == 1)
        }
        // All four outer corners are white, and clamped reads dominate at this radius.
        let extreme = try engine.apply(.gaussianBlur(radius: 1000), to: input)
        #expect(extreme.pixel(64, 40).x > 0.9 && extreme.pixel(64, 40).w == 1)
        let flat = PixelBuffer(width: 19, height: 1, fill: RGBA(r: 1, g: 0, b: 0, a: 0.5))
        #expect(try engine.apply(.gaussianBlur(radius: 1000), to: flat) == flat)

        var red = PixelBuffer(width: 9, height: 1)
        red.setPixel(4, 0, RGBA(r: 1, g: 0, b: 0, a: 0.5).premultiplied)
        let halo = try engine.apply(.gaussianBlur(radius: 2), to: red).pixel(2, 0)
        #expect(halo.x == halo.w && halo.w > 0 && halo.w < 0.5)
        #expect(halo.y == 0 && halo.z == 0)
    }

    @Test func sharpenAndNoiseReductionRespectEdges() throws {
        let engine = FilterEngine()
        var input = PixelBuffer(width: 20, height: 11, fill: RGBA(white: 0.25))
        for y in 0..<input.height {
            for x in 10..<input.width { input.setPixel(x, y, RGBA(white: 0.75).premultiplied) }
        }
        let sharpenFilters: [Filter] = [.sharpen, .unsharpMask(amount: 100, radius: 1, threshold: 0)]
        for filter in sharpenFilters {
            let sharpened = try engine.apply(filter, to: input)
            #expect(sharpened.pixel(9, 5).x < 0.24)
            #expect(sharpened.pixel(10, 5).x > 0.76)
        }
        let threshold = try engine.apply(.unsharpMask(amount: 100, radius: 1, threshold: 255), to: input)
        #expect(threshold == input)
        let surface = try engine.apply(.surfaceBlur(radius: 4, threshold: 15), to: input)
        #expect(surface == input)
        input.setPixel(4, 5, RGBA(white: 0.35).premultiplied)
        let denoised = try engine.apply(.reduceNoise(strength: 10, preserveDetails: 0), to: input)
        #expect(denoised.pixel(4, 5).x < 0.31)
        #expect(denoised.pixel(9, 5).x < 0.32)
    }

    @Test func geometricFiltersHaveExactOffsetAndIdentity() throws {
        let engine = FilterEngine()
        let input = pattern(width: 31, height: 23)
        let wrapped = try engine.apply(.offset(dx: 3, dy: -2, wrap: true), to: input)
        let cleared = try engine.apply(.offset(dx: 3, dy: -2, wrap: false), to: input)
        #expect(wrapped.pixel(0, 0) == input.pixel(28, 2))
        #expect(cleared.pixel(0, 0) == .zero)
        #expect(cleared.pixel(3, 2) == input.pixel(0, 4))
        #expect(try engine.apply(.twirl(angle: 0), to: input) == input)
        #expect(try engine.apply(.pinch(amount: 0), to: input) == input)
        #expect(try engine.apply(.spherize(amount: 0), to: input) == input)
    }

    @Test func noiseAndCloudsAreDeterministicAndMonochromaticNoiseKeepsGrays() throws {
        let engine = FilterEngine()
        let gray = PixelBuffer(width: 19, height: 31, fill: RGBA(white: 0.5, a: 0.5))
        for gaussian in [false, true] {
            let filter = Filter.addNoise(amount: 12, gaussian: gaussian, monochromatic: true, seed: 326)
            let a = try engine.apply(filter, to: gray)
            let b = try engine.apply(filter, to: gray)
            let c = try engine.apply(.addNoise(amount: 12, gaussian: gaussian, monochromatic: true, seed: 327), to: gray)
            #expect(a == b && a != gray && a != c)
            let isMonochrome = stride(from: 0, to: a.data.count, by: 4).allSatisfy { i in
                let r = a.data[i], g = a.data[i + 1], b = a.data[i + 2], alpha = a.data[i + 3]
                return r == g && g == b && alpha == Float16(0.5)
            }
            #expect(isMonochrome)
        }
        let clouds = Filter.clouds(foreground: .white, background: .black, seed: 23)
        let first = try engine.apply(clouds, to: gray)
        #expect(try engine.apply(clouds, to: PixelBuffer(size: gray.size)) == first)
        #expect(first.pixel(0, 0) != first.pixel(18, 30))
    }

    @Test func extremaMedianAndMosaicHaveExpectedNeighborhoods() throws {
        let engine = FilterEngine()
        var input = PixelBuffer(width: 7, height: 7, fill: .black)
        input.setPixel(3, 3, RGBA.white.premultiplied)
        #expect(try engine.apply(.median(radius: 1), to: input).pixel(3, 3).x == 0)
        #expect(try engine.apply(.minimum(radius: 1), to: input).pixel(3, 3).x == 0)
        let dilated = try engine.apply(.maximum(radius: 1), to: input)
        #expect(dilated.pixel(2, 2).x == 1 && dilated.pixel(1, 2).x == 0)
        let mosaic = try engine.apply(.mosaic(cellSize: 2), to: input)
        #expect(mosaic.pixel(2, 2).x == 0.25 && mosaic.pixel(3, 3).x == 0.25)
        #expect(mosaic.pixel(1, 2).x == 0)
    }

    @Test func selectionHasSoftEdgesAndPyramidSamplesMatchFullImage() throws {
        let engine = FilterEngine()
        let source = pattern(width: 157, height: 121)
        let filter = Filter.gaussianBlur(radius: 13)
        let full = try engine.apply(filter, to: source)
        let selected = IntPoint(x: 76, y: 58)
        let feathered = IntPoint(x: 78, y: 60)
        var mask = GrayBuffer(size: source.size)
        mask[selected.x, selected.y] = 255
        mask[feathered.x, feathered.y] = 128
        var raster = RasterContent(buffer: source)
        try engine.apply(filter, to: &raster, canvas: source.size, selection: Selection(mask: mask))
        let out = raster.read(documentRect: source.bounds)
        let target = full.pixel(selected.x, selected.y)
        #expect(out.pixel(selected.x, selected.y) == target)
        let a = source.pixel(feathered.x, feathered.y), b = full.pixel(feathered.x, feathered.y)
        let mix = a + (b - a) * (128.0 / 255)
        let value = out.pixel(feathered.x, feathered.y)
        #expect((0..<4).allSatisfy { abs(value[$0] - mix[$0]) < 0.0005 })
        #expect(out.pixel(77, 59) == source.pixel(77, 59))
        #expect(out.pixel(75, 58) == source.pixel(75, 58))
    }

    @Test func offsetsAndAdjustmentsUseDocumentCoordinatesAndUntouchedTilesKeepVersions() throws {
        let engine = FilterEngine()
        let canvas = IntSize(width: 520, height: 7)
        let origin = IntPoint(x: -4, y: -2)
        let input = PixelBuffer(width: 522, height: 7, fill: RGBA(white: 0.25, a: 0.5))
        var raster = RasterContent(buffer: input, at: origin)
        let farTile = TileCoord(x: 1, y: 0)
        let version = raster.surface.tiles[farTile]?.version
        var mask = GrayBuffer(size: canvas)
        mask[0, 0] = 128
        try engine.applyAdjustment(.invert, to: &raster, canvas: canvas, selection: Selection(mask: mask))
        #expect(abs(raster.pixel(atDocument: .zero).x - 0.25) < 0.001)
        #expect(raster.pixel(atDocument: IntPoint(x: -1, y: 0)).x == 0.125)
        #expect(raster.surface.tiles[farTile]?.version == version)

        let before = raster
        try engine.apply(.offset(dx: 1, dy: 0, wrap: true), to: &raster, canvas: canvas, selection: nil)
        #expect(raster.pixel(atDocument: IntPoint(x: 1, y: 0)) == before.pixel(atDocument: .zero))
        #expect(raster.pixel(atDocument: IntPoint(x: -1, y: 0)) == before.pixel(atDocument: IntPoint(x: -1, y: 0)))
    }

    @Test func emptyWorkThrowsAndCloudsCanRenderBlankLayers() throws {
        let engine = FilterEngine()
        let canvas = IntSize(width: 12, height: 7)
        var raster = RasterContent()
        #expect(throws: FilterError.self) {
            try engine.apply(.sharpen, to: &raster, canvas: canvas, selection: nil)
        }
        #expect(throws: FilterError.self) {
            try engine.apply(.offset(dx: 1, dy: 0, wrap: true), to: &raster, canvas: canvas, selection: Selection(size: canvas))
        }
        try engine.apply(FilterKind.clouds.defaultValue(), to: &raster, canvas: canvas, selection: nil)
        #expect(raster.contentBounds() == IntRect(size: canvas))
    }

    @Test func histogramRecoversAllEightBitCodes() throws {
        var ramp = PixelBuffer(width: 16, height: 16)
        for code in 0...255 {
            ramp.setPixel(code % 16, code / 16, RGBA(white: Float(code) / 255).premultiplied)
        }
        let document = Document(size: ramp.size, layers: [.pixels("Ramp", buffer: ramp, format: .rgba8)])
        let histogram = try HistogramReader().read(document, maxDimension: 512)
        #expect(histogram.red.allSatisfy { $0 == 1 })
        #expect(histogram.green == histogram.red && histogram.blue == histogram.red)
        #expect(histogram.luminosity == histogram.red)
        #expect(FilterEngine.cpuHistogram(ramp).red.allSatisfy { $0 == 1 })
    }

    @Test func histogramUnpremultipliesAndSkipsTransparentPixels() {
        let engine = FilterEngine()
        var pixels = PixelBuffer(width: 65, height: 71, fill: RGBA(r: 1, g: 0.5, b: 0, a: 0.25))
        pixels.setPixel(0, 0, .zero)
        pixels.setPixel(64, 70, RGBA.white.premultiplied)
        let count = pixels.size.area - 2
        let h = engine.histogram(of: pixels)
        #expect(h.red[255] == count + 1)
        #expect(h.green[128] == count && h.green[255] == 1)
        #expect(h.blue[0] == count && h.blue[255] == 1)
        #expect(h.luminosity[151] == count && h.luminosity[255] == 1)
        #expect(h.pixelCount == count + 1)
    }

    private func pattern(width: Int, height: Int) -> PixelBuffer {
        var source = PixelBuffer(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                let a: Float = x < 3 ? 0 : (x > width - 6 ? 0.5 : 1)
                let color = RGBA(r: Float((13 * x + 7 * y) % 23) / 23,
                                 g: Float((3 * x + 5 * y) % 19) / 19,
                                 b: Float((x + 11 * y) % 17) / 17, a: a)
                source.setPixel(x, y, color.premultiplied)
            }
        }
        return source
    }
}
