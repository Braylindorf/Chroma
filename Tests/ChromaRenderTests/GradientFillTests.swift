import ChromaCore
import Metal
import Testing
@testable import ChromaRender

@Test(arguments: GradientStyle.allCases)
func gradientFillCoordinates(style: GradientStyle) {
    var fill = GradientFill(style: style, angle: 0)
    fill.usesCoverageDrawing = nil
    fill.reflectedAngle = false
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let doc = Document(size: IntSize(width: 20, height: 20), layers: [layer])
    let point = IntPoint(x: 14, y: 6)
    // Pixel center (14.5, 6.5), relative to the center of the 20 × 20 canvas.
    let expected: Float = switch style {
    case .linear: 0.725
    case .reflected: 0.45
    case .radial: 0.5700877
    case .angle: 0.10520829
    case .diamond: 0.8
    }
    #expect(abs(CPUComposite(doc).pixel(at: point).x - expected) < 0.00001)
    expectPixel(Compositor().flatten(doc).pixel(point.x, point.y), SIMD4(expected, expected, expected, 1))
}

@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func gradientFillPrecisionAndMidpoints(format: PixelFormat) throws {
    let high: Float = format == .rgba32f ? 3.123456 : 0.923456
    let middle = RGBA(r: high, g: 0.3456789, b: 0.456789, a: 0.6)
    let fill = GradientFill(gradient: Gradient(stops: [
        .init(location: 0, color: .clear, midpoint: 0.25),
        .init(location: 0.5, color: middle, midpoint: 0.75),
        .init(location: 1, color: .white)
    ]), angle: 0, scale: 0.5, reverse: true, offset: SIMD2(0.125, 0))
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let doc = Document(size: IntSize(width: 16, height: 3), pixelFormat: format, layers: [layer])
    let compositor = Compositor()
    let precise = try compositor.samplePrecise(doc, in: doc.bounds)
    let cpu = CPUComposite(doc)
    // Centers 9.5, 12.5 and 13.5 give t = 0.5625, 0.1875 and 0.0625.
    for (x, u, later) in [(9, Float(1.0 / 12), true), (12, 7.0 / 12, false), (13, 0.25, false)] {
        let point = IntPoint(x: x, y: 1)
        let straight = later ? middle.simd + (.one - middle.simd) * u : middle.simd * u
        let expected = RGBA(straight).premultiplied
        expectPixel(cpu.pixel(at: point), expected, tolerance: 0.000004)
        expectPixel(precise.colors[16 + x], expected, tolerance: format == .rgba8 ? 0.0003 : 0.000006)
    }
}

/// A mirrored angle gradient turns the other way, on the graphics processor as in the reference.
@Test(arguments: [false, true]) func gradientFillMirroredAngleMatchesTheReference(reflected: Bool) throws {
    var fill = GradientFill(style: .angle, angle: 20)
    fill.reflectedAngle = reflected
    let doc = Document(size: IntSize(width: 24, height: 18), pixelFormat: .rgba32f,
                       layers: [Layer(name: "Gradient Fill", content: .gradientFill(fill))])
    let cpu = CPUComposite(doc)
    let colors = try Compositor().samplePrecise(doc, in: doc.bounds).colors
    for (x, y) in [(3, 2), (20, 4), (6, 15), (18, 14)] {
        expectPixel(colors[y * 24 + x], cpu.pixel(at: IntPoint(x: x, y: y)), tolerance: 0.00001)
    }
    let above = cpu.pixel(at: IntPoint(x: 18, y: 3)).x, below = cpu.pixel(at: IntPoint(x: 18, y: 14)).x
    #expect((above < below) != reflected)
}

/// Only a mask that hides everything outside its own pixels gives an aligned gradient a smaller frame.
@Test func gradientFillFrameFollowsMasksThatHideTheirSurroundings() {
    let canvas = IntRect(x: 0, y: 0, width: 40, height: 20)
    let fill = GradientFill()
    var layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    layer.mask = LayerMask(size: IntSize(width: 10, height: 6), fill: 90, origin: IntPoint(x: 5, y: 4))
    layer.mask?.defaultValue = 255
    #expect(fill.bounds(in: canvas, for: layer) == canvas)
    layer.mask?.defaultValue = 0
    #expect(fill.bounds(in: canvas, for: layer) == IntRect(x: 5, y: 4, width: 10, height: 6))
    layer.mask?.isEnabled = false
    #expect(fill.bounds(in: canvas, for: layer) == canvas)
}

@Test func gradientFillMatchesOpaqueGradientOverlay() throws {
    let fill = GradientFill(gradient: .twoColor(.black, RGBA(r: 2.25, g: 0.13, b: 0.77)), style: .diamond,
                            angle: 37, scale: 0.8, reverse: true, dither: true)
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let size = IntSize(width: 275, height: 24)
    let doc = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
    var overlay = GradientOverlayEffect()
    overlay.gradient = fill.gradient
    overlay.angle = fill.angle
    overlay.scale = fill.scale
    overlay.style = fill.style
    overlay.reverse = fill.reverse
    overlay.dither = fill.dither
    var solid = layer
    solid.content = .solidColor(.white)
    solid.style = LayerStyle()
    solid.style?.gradientOverlay = overlay
    var styled = doc
    styled.layers = [solid]
    let renderer = Compositor()
    let band = IntRect(x: 253, y: 4, width: 7, height: 5)
    let a = try renderer.samplePrecise(doc, in: band).colors
    let b = try renderer.samplePrecise(styled, in: band).colors
    for (pixel, reference) in zip(a, b) { expectPixel(pixel, reference, tolerance: 0.000005) }
}

@Test func gradientFillBandsAndPartialComposites() throws {
    let size = IntSize(width: 521, height: 1037)
    var fill = GradientFill(style: .reflected, angle: 31, scale: 0.825, dither: true, offset: SIMD2(0.05, -0.08))
    fill.gradient = .twoColor(RGBA(r: 0.1273, g: 0.9817, b: 0, a: 0.2), RGBA(r: 7.713, g: 0, b: 0.13757))
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let doc = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
    let context = try MetalContext()
    let source = try MetalCompositeBands(doc, context: context)
    let compositor = Compositor(context: context)
    let cpu = CPUComposite(doc)
    for y in [255, 256, 511, 512, 1023, 1024] {
        let rect = IntRect(x: 254, y: y, width: 5, height: 1)
        let partial = try compositor.samplePrecise(doc, in: rect).colors
        try source.withBand(containing: y) { band in
            for x in rect.minX..<rect.maxX {
                let expected = cpu.pixel(at: IntPoint(x: x, y: y))
                expectPixel(band.pixel(x: x, y: y), expected, tolerance: 0.000008)
                expectPixel(partial[x - rect.x], expected, tolerance: 0.000008)
            }
        }
    }
}

@Test(arguments: [ColorMode.grayscale, .lab, .bitmap])
func gradientFillModeConversionTracksOtherEditableColors(mode: ColorMode) throws {
    let start = RGBA(r: 0.82, g: 0.16, b: 0.37, a: 0.48)
    let end = RGBA(r: 0.23, g: 0.67, b: 0.93)
    let base = Layer(name: "Solid", content: .solidColor(start))
    let fill = GradientFill(gradient: .twoColor(start, end), angle: 0, alignWithLayer: false)
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    var doc = Document(size: IntSize(width: 12, height: 4), pixelFormat: .rgba16u, layers: [base, layer])
    let depth: BitDepth = mode == .bitmap ? .one : .sixteen
    doc.convertColorMode(to: mode, depth: depth)
    #expect(doc.colorMode == mode)
    if case .gradientFill(let converted)? = doc.layer(layer.id)?.content,
       case .solidColor(let solid)? = doc.layer(base.id)?.content {
        #expect(converted.gradient.stops.first?.color == solid)
        #expect(converted.gradient.stops.last?.color.a == end.a)
    } else {
        Issue.record("Color mode conversion should retain both editable layers")
    }
    let region = doc.bounds
    let gpu = try Compositor().samplePrecise(doc, in: region)
    let cpu = CPUComposite(doc)
    for x in 0..<doc.size.width {
        expectPixel(gpu.colors[x], cpu.pixel(at: IntPoint(x: x, y: 0)), tolerance: mode == .bitmap ? 0.001 : 0.00004)
    }
    doc.convertColorMode(to: .rgb, depth: .eight)
    #expect(doc.colorMode == .rgb)
    #expect(doc.layer(layer.id)?.kind == .gradientFill)
}

@Test func gradientFillReducedViewportSamplesTheOddCanvasEdgeAtItsCenter() throws {
    let color = RGBA(r: 2.717389, g: 0.431589, b: 0.761183)
    let fill = GradientFill(gradient: .twoColor(.black, color), angle: 0)
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let doc = Document(size: IntSize(width: 517, height: 129), pixelFormat: .rgba32f, layers: [layer])
    let context = try MetalContext()
    let renderer = Compositor(context: context)
    let target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: 8))
    let texture = try renderer.renderForDisplay(doc, dirty: nil, target: target)
    let read = try context.makeTexture(width: 1, height: 1, format: .rgba16Float)
    let command = try context.makeFrameCommand(label: "Read gradient fill edge")
    do {
        let blit = try #require(command.makeBlitCommandEncoder())
        defer { blit.endEncoding() }
        blit.copy(from: texture, origin: .init(x: texture.width - 1, y: 0, z: 0),
                  size: .init(width: 1, height: 1, depth: 1), to: read, origin: .init())
    }
    try command.complete()
    var pixel = SIMD4<Float16>.zero
    read.getBytes(&pixel, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
    // The last grid cell only spans x = 512...517, so its center is 514.5.
    expectPixel(SIMD4<Float>(pixel), (color.withAlpha(0).simd * (514.5 / 517)) + SIMD4(0, 0, 0, 1), tolerance: 0.002)
}

@Test func gradientFillCachedTilesSurviveSiblingPaint() throws {
    let size = IntSize(width: 300, height: 30)
    let fill = GradientFill(angle: 0)
    let gradient = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let paint = Layer.pixels("Paint", format: .rgba8)
    var doc = Document(size: size, pixelFormat: .rgba8, layers: [gradient, paint])
    let renderer = Compositor()
    let key = LayerStyleCache.TileKey(layer: gradient.id, rect: IntRect(x: 0, y: 0, width: 256, height: 30),
                                      isFill: true)
    _ = try renderer.render(doc)
    let before = try #require(renderer.layerStyles.lookup(key, dependencies: [])?.source.texture)
    let dirty = IntRect(x: 5, y: 5, width: 3, height: 3)
    doc.updateLayer(paint.id) { layer in
        layer.withPixels { $0.surface.fill(premultiplied: RGBA.white.premultiplied, in: dirty) }
    }
    _ = try renderer.render(doc, dirty: dirty)
    let afterPaint = try #require(renderer.layerStyles.lookup(key, dependencies: [])?.source.texture)
    #expect(before === afterPaint)
    var changed = fill
    changed.angle = 35
    doc.updateLayer(gradient.id) { $0.content = .gradientFill(changed) }
    _ = try renderer.render(doc, dirty: dirty)
    let afterEdit = try #require(renderer.layerStyles.lookup(key, dependencies: [])?.source.texture)
    #expect(afterEdit !== before)
}
