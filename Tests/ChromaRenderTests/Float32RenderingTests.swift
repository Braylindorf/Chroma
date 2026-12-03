import ChromaCore
import ChromaRender
import CoreGraphics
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

    @Test(arguments: [BlendMode.hue, .saturation, .color, .luminosity])
    func nonseparableBlendsCompositeExtendedFloat32(_ mode: BlendMode) throws {
        let black = SIMD4<Float>(0, 0, 0, 1)
        let limit = Float.greatestFiniteMagnitude
        let large: Float = 0x1p32
        let target: [SIMD4<Float>] = [
            SIMD4(-1, -1, -1, 1), SIMD4(2, 2, 2, 1),
            SIMD4(-0.25, 0.5, 1.25, 1), SIMD4(Float(1).nextUp, 1, 1, 1),
            SIMD4(0.5, 0.25, 0.125, 1), SIMD4(limit, -limit, limit, 1),
            SIMD4(large, -(large * 0.3) / 0.59, 0.5, 1),
        ]
        let other: [SIMD4<Float>] = [
            black, black, SIMD4(0.25, 0.5, 0.75, 1), SIMD4(1, 0, 0, 1),
            SIMD4(limit, -limit, limit, 1), SIMD4(0.5, 0.25, 0.125, 1),
            SIMD4(0.25, 0.5, 0.75, 1),
        ]
        let backdrop = mode == .luminosity ? other : target
        let source = mode == .luminosity ? target : other
        let size = IntSize(width: backdrop.count, height: 1)
        let bounds = IntRect(size: size)
        var backdropRaster = RasterContent(format: .rgba32f)
        backdropRaster.writeFloatPixels(backdrop, in: bounds, selection: nil)
        var sourceRaster = RasterContent(format: .rgba32f)
        sourceRaster.writeFloatPixels(source, in: bounds, selection: nil)
        let background = Layer(name: "Backdrop", content: .pixels(backdropRaster))
        var foreground = Layer(name: "Source", content: .pixels(sourceRaster))

        let compositor = Compositor(context: try MetalContext())
        var document = Document(size: size, pixelFormat: .rgba32f, layers: [background])
        let backgroundColors = try compositor.samplePrecise(document, in: bounds).colors
        try #require(backgroundColors == backdrop)
        document.layers = [foreground]
        let foregroundColors = try compositor.samplePrecise(document, in: bounds).colors
        try #require(foregroundColors == source)

        foreground.blendMode = mode
        document.layers = [background, foreground]
        let actual = try compositor.samplePrecise(document, in: bounds).colors
        try #require(actual.count == backdrop.count)
        let tolerance: Float = 1.0 / 255 + 0.0005
        for i in backdrop.indices {
            let expected = BlendMath.composite(src: source[i], dst: backdrop[i], mode: mode)
            for channel in 0..<4 {
                #expect(actual[i][channel].isFinite, "\(mode) produced \(actual[i]) at sample \(i)")
                #expect(abs(actual[i][channel] - expected[channel]) <= tolerance,
                        "\(mode) produced \(actual[i]) at sample \(i), expected \(expected)")
            }
        }
    }

    @Test func divideCompositesNegativeFloat32WithoutOverflow() throws {
        let size = IntSize(width: 1, height: 1)
        let bounds = IntRect(size: size)
        let backdrop = SIMD4<Float>(-8, -0.25, 0.5, 1)
        let small = Float.leastNormalMagnitude
        let source = SIMD4<Float>(small, small, small, 1)
        var backdropRaster = RasterContent(format: .rgba32f)
        backdropRaster.writeFloatPixels([backdrop], in: bounds, selection: nil)
        var sourceRaster = RasterContent(format: .rgba32f)
        sourceRaster.writeFloatPixels([source], in: bounds, selection: nil)
        let background = Layer(name: "Backdrop", content: .pixels(backdropRaster))
        var foreground = Layer(name: "Source", content: .pixels(sourceRaster))
        foreground.blendMode = .divide
        let document = Document(size: size, pixelFormat: .rgba32f, layers: [background, foreground])

        let actual = try Compositor(context: MetalContext()).samplePrecise(document, in: bounds).colors
        let expected = BlendMath.composite(src: source, dst: backdrop, mode: .divide)
        #expect(actual.first?.x.isFinite == true)
        #expect(actual == [expected])
    }

    private static let wide = SIMD4<Float>(0.1 + 0x1p-20, 4097.25, 70000, 1)

    @Test func styledReadbackKeepsWideSamplesAcrossBands() throws {
        let size = IntSize(width: 2301, height: 12_000)
        let points = [IntPoint(x: 2047, y: 511), IntPoint(x: 2048, y: 512),
                      IntPoint(x: 2300, y: 11_999)]
        var raster = RasterContent(format: .rgba32f)
        for point in points {
            raster.writeFloatPixels([Self.wide], in: IntRect(origin: point, size: IntSize(width: 1, height: 1)),
                                    selection: nil)
        }
        var effect = StrokeEffect()
        effect.size = 2
        effect.color = RGBA(Self.wide)
        var style = LayerStyle()
        style.stroke = effect
        var layer = Layer(name: "Stroke", content: .pixels(raster))
        layer.style = style
        let document = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        let compositor = Compositor(context: try MetalContext())
        for point in points {
            let area = IntRect(origin: point, size: IntSize(width: 1, height: 1))
            #expect(try compositor.samplePrecise(document, in: area).colors == [Self.wide])
        }
        let producers: [(Document) throws -> any CompositeBandSource] =
            [Compositor.exportSource, Compositor.exportFloatSource, Compositor.placementSource]
        for makeSource in producers {
            let source = try makeSource(document)
            for point in points {
                try source.withBand(containing: point.y) { band in
                    #expect(band.format == .rgba32f)
                    #expect(band.pixels.count <= 24 * 1024 * 1024)
                    #expect(band.pixel(x: point.x, y: point.y) == Self.wide)
                }
            }
        }
    }

    @Test func styledMultiplyKeepsExtendedColorAtPartialFill() throws {
        let size = IntSize(width: 1, height: 1)
        let bounds = IntRect(size: size)
        let fill: Float = 0.75
        let multiplier = RGBA(r: 0.25, g: 1.5, b: 1.75)
        var raster = RasterContent(format: .rgba32f)
        raster.writeFloatPixels([Self.wide], in: bounds, selection: nil)
        var layer = Layer(name: "Multiply", content: .pixels(raster))
        layer.fillOpacity = fill
        var style = LayerStyle()
        var overlay = ColorOverlayEffect()
        overlay.blendMode = .multiply
        overlay.color = multiplier
        overlay.opacity = 0.5
        style.colorOverlay = overlay
        layer.style = style
        let document = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        let actual = try #require(Compositor().samplePrecise(document, in: bounds).colors.first)
        let expected = BlendMath.composite(src: multiplier.withAlpha(overlay.opacity).premultiplied,
                                           dst: Self.wide * fill, mode: .multiply)
        for channel in 0..<4 {
            #expect(abs(actual[channel] - expected[channel]) <= 4 * expected[channel].ulp)
        }
        #expect(actual.z > 65504)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func float32PreservesVectorGeometryAndStyleAcrossDepths(_ format: PixelFormat) throws {
        let color = RGBA(r: 0.173943, g: 0.404671, b: 0.791357, a: 0.92311)
        let floating = Self.styledShape(format: .rgba32f, effect: "all", color: color, wordMask: format != .rgba8)
        let integer = Self.styledShape(format: format, effect: "all", color: color)
        let a = try Compositor.exportFloatSource(for: floating)
        let b = try Compositor.exportFloatSource(for: integer)
        try a.withBand(containing: 0) { floatBand in
            try b.withBand(containing: 0) { integerBand in
                let tolerance: Float = format == .rgba8 ? 0.007 : 0.001
                for y in 0..<floating.size.height {
                    for x in 0..<floating.size.width {
                        let difference = floatBand.pixel(x: x, y: y) - integerBand.pixel(x: x, y: y)
                        if (0..<4).contains(where: { abs(difference[$0]) > tolerance }) {
                            Issue.record("\(format) differs at (\(x), \(y)) by \(difference)")
                            return
                        }
                    }
                }
            }
        }
    }

    @Test(arguments: ["dropShadow", "innerShadow", "outerGlow", "innerGlow", "bevelEmboss", "satin",
                      "colorOverlay", "gradientOverlay", "stroke"])
    func styledFloat32SampleAndExportMatchFloatBand(_ effect: String) throws {
        let document = Self.styledShape(format: .rgba32f, effect: effect, color: RGBA(r: 0.173943, g: 0.404671, b: 0.791357, a: 0.92311))
        let reference = try Compositor.exportFloatSource(for: document)
        let normal = try Compositor.exportSource(for: document)
        let placed = try Compositor.placementSource(for: document)
        let sampled = try Compositor().samplePrecise(document, in: document.bounds).colors
        try reference.withBand(containing: 0) { expected in
            try normal.withBand(containing: 0) { exported in
                try placed.withBand(containing: 0) { placed in
                    for y in 0..<document.size.height {
                        for x in 0..<document.size.width {
                            let pixel = expected.pixel(x: x, y: y)
                            for actual in [sampled[y * document.size.width + x], exported.pixel(x: x, y: y),
                                           placed.pixel(x: x, y: y)] {
                                for c in 0..<4 {
                                    let close = abs(actual[c] - pixel[c]) <= max(0.0000005, abs(pixel[c]) * 0.000001)
                                    if !close {
                                        Issue.record("\(effect) at (\(x), \(y)): \(actual) versus \(pixel)")
                                        return
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func styledShape(format: PixelFormat, effect: String, color: RGBA, wordMask: Bool = true) -> Document {
        let size = IntSize(width: 34, height: 30)
        var doc = Document(size: size, pixelFormat: format)
        let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 6.25, y: 4.5, width: 19, height: 20), fill: color,
                                 stroke: RGBA(r: 0.38241, g: 0.70157, b: 0.91331), strokeWidth: 2.5)
        let raster = ShapeRenderer.render(shape, colorSpace: doc.colorSpace, format: format)
        var style = LayerStyle()
        func includes(_ name: String) -> Bool { effect == name || effect == "all" }
        if includes("dropShadow") { style.dropShadow = DropShadowEffect() }
        if includes("innerShadow") { style.innerShadow = InnerShadowEffect() }
        if includes("outerGlow") { style.outerGlow = OuterGlowEffect() }
        if includes("innerGlow") { style.innerGlow = InnerGlowEffect() }
        if includes("bevelEmboss") { style.bevelEmboss = BevelEmbossEffect() }
        if includes("satin") { style.satin = SatinEffect() }
        if includes("colorOverlay") {
            var overlay = ColorOverlayEffect()
            overlay.blendMode = .screen
            overlay.opacity = 0.427
            overlay.color = RGBA(r: 0.12453, g: 1.712, b: 0.24731)
            style.colorOverlay = overlay
        }
        if includes("gradientOverlay") {
            var gradient = GradientOverlayEffect()
            gradient.opacity = 0.31673
            style.gradientOverlay = gradient
        }
        if includes("stroke") { style.stroke = StrokeEffect() }
        var base = Layer(name: "Styled", content: .shape(shape, rendered: raster))
        base.style = style
        base.fillOpacity = 0.71137
        var byte = LayerMask(size: size)
        byte.buffer[16, 16] = 109
        base.mask = byte
        let text = TextContent(string: "T", fontSize: 23, color: .white, origin: CGPoint(x: 12, y: 1))
        let glyphs = TextRenderer.render(text, colorSpace: doc.colorSpace, format: format)
        var clip = Layer(name: "Clip", content: .text(text, rendered: glyphs))
        clip.isClippingMask = true
        clip.blendMode = .multiply
        clip.opacity = 0.1937
        var group = Layer.group("Group", children: [base, clip])
        group.blendMode = .normal
        group.opacity = 0.91733
        if wordMask && format != .rgba8 {
            let point = IntPoint(x: 14, y: 16)
            var word = LayerMask(size: .zero, origin: point)
            word.setWordBuffer(GrayMask16(size: IntSize(width: 1, height: 1), data: [38121]))
            group.mask = word
        }
        doc.layers = [group]
        return doc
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
