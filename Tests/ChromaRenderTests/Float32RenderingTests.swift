import ChromaCore
import ChromaRender
import Metal
import Testing

@Suite struct Float32RenderingTests {
    @Test func softLightCompositesNegativeFloat32Backdrop() throws {
        let size = IntSize(width: 1, height: 1)
        let bounds = IntRect(size: size)
        let backdrop = SIMD4<Float>(-0.25, 0, 1.0 / 1024, 1)
        let source = SIMD4<Float>(0.375, 0.375, 0.125, 0.5)
        var backdropRaster = RasterContent(format: .rgba32f)
        backdropRaster.writeFloatPixels([backdrop], in: bounds, selection: nil)
        var sourceRaster = RasterContent(format: .rgba32f)
        sourceRaster.writeFloatPixels([source], in: bounds, selection: nil)
        let background = Layer(name: "Backdrop", content: .pixels(backdropRaster))
        var foreground = Layer(name: "Source", content: .pixels(sourceRaster))
        foreground.blendMode = .softLight

        let compositor = Compositor(context: try MetalContext())
        var document = Document(size: size, pixelFormat: .rgba32f, layers: [background])
        let backgroundColors = try compositor.samplePrecise(document, in: bounds).colors
        try #require(backgroundColors == [backdrop])

        document.layers.append(foreground)
        let colors = try compositor.samplePrecise(document, in: bounds).colors
        let actual = try #require(colors.first)
        let expected = BlendMath.composite(src: source, dst: backdrop, mode: .softLight)
        let tolerance: Float = 1.0 / 255 + 0.0005
        for channel in 0..<4 {
            #expect(actual[channel].isFinite, "Nonfinite GPU channel \(channel): \(actual)")
            #expect(abs(actual[channel] - expected[channel]) <= tolerance)
        }
    }

    @Test func compositorAndFilterKeepFloat32Samples() throws {
        let size = IntSize(width: 5, height: 3)
        let bounds = IntRect(size: size)
        var raster = RasterContent(format: .rgba32f)
        let precise = SIMD4<Float>(-0.413456, 0.517891, 1.299991, 1)
        var samples = [SIMD4<Float>](repeating: .zero, count: size.area)
        samples[1] = precise
        raster.writeFloatPixels(samples, in: bounds, selection: nil)

        let context = try MetalContext()
        let engine = FilterEngine(context: context)
        try engine.apply(.offset(dx: 1, dy: 0, wrap: true), to: &raster, canvas: size, selection: nil)
        #expect(raster.pixel(atDocument: IntPoint(x: 2, y: 0)) == precise)

        let layer = Layer(name: "Wide", content: .pixels(raster))
        let doc = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        let source = try Compositor.exportSource(for: doc)
        try source.withBand(containing: 0) { band in
            #expect(band.format == .rgba32f)
            #expect(band.pixel(x: 2, y: 0) == precise)
            #expect(band.pixel(x: 1, y: 0) == .zero)
        }

        let output = try Compositor(context: context).render(doc)
        #expect(output.pixelFormat == .rgba32Float)
    }

    @Test func preciseReadbackCrossesChunkAndBandBoundaries() throws {
        let size = IntSize(width: 2301, height: 1030)
        var raster = RasterContent(format: .rgba32f)
        let points = [IntPoint(x: 2047, y: 511), IntPoint(x: 2048, y: 511),
                      IntPoint(x: 2048, y: 512), IntPoint(x: 2300, y: 1029)]
        let values = points.indices.map { SIMD4<Float>(0.379_163 + Float($0), 0.724_193, -0.123_456, 1) }
        for (point, sample) in zip(points, values) {
            raster.writeFloatPixels([sample], in: IntRect(x: point.x, y: point.y, width: 1, height: 1), selection: nil)
        }
        let document = Document(size: size, pixelFormat: .rgba32f, layers: [Layer(name: "Wide", content: .pixels(raster))])
        let source = try Compositor.exportSource(for: document)
        for (point, sample) in zip(points, values).reversed() {
            try source.withBand(containing: point.y) { band in
                #expect(band.pixel(x: point.x, y: point.y) == sample)
                #expect(band.pixel(x: 0, y: point.y) == .zero)
            }
        }
    }
}
