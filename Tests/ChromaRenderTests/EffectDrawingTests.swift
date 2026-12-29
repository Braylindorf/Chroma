import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaRender

private func sample(_ layer: Layer, width: Int = 160, height: Int = 160) -> PixelBuffer {
    Compositor().flatten(Document(size: IntSize(width: width, height: height), layers: [layer]))
}

@Test func effectDrawingGlowRange() {
    var layer = Layer.pixels("Square", buffer: PixelBuffer(width: 40, height: 40, fill: .white), at: .init(x: 60, y: 60))
    layer.style = LayerStyle()
    var glow = OuterGlowEffect()
    glow.size = 20
    glow.opacity = 1
    for (range, codes) in [(0.5, [11, 41, 74, 103, 153, 214]), (0.2, [28, 102, 187, 255, 255, 255])] {
        glow.range = range
        layer.style?.outerGlow = glow
        let image = sample(layer)
        for (y, code) in zip([44, 48, 51, 53, 56, 59], codes) {
            #expect(abs(image.pixel(70, y).w * 255 - Float(code)) < 2)
        }
    }
}

@Test func effectDrawingSpreadAndStrokeBoundary() {
    for alpha: UInt8 in [1, 21, 64, 128, 255] {
        var layer = Layer.pixels("Mask", buffer: PixelBuffer(width: 40, height: 40, fill: .white), at: .init(x: 60, y: 60))
        layer.mask = LayerMask(size: .init(width: 40, height: 40), fill: alpha, origin: .init(x: 60, y: 60))
        var style = LayerStyle()
        var shadow = DropShadowEffect()
        shadow.distance = 0
        shadow.size = 12
        shadow.spread = 1
        shadow.opacity = 1
        style.dropShadow = shadow
        var stroke = StrokeEffect()
        stroke.size = 3
        style.stroke = stroke
        layer.style = style
        let image = sample(layer)
        #expect(abs(image.pixel(48, 80).w * 255 - Float(alpha)) < 1)
        #expect(image.pixel(49, 80).w == 1)
        layer.style?.dropShadow = nil
        let outline = sample(layer)
        #expect(abs(outline.pixel(80, 57).w * 255 - Float(alpha)) < 1)
        #expect(outline.pixel(80, 58).w == 1)
    }
}

@Test func effectDrawingSpreadUsesMaskOnce() {
    var layer = Layer.pixels("Plateau", buffer: PixelBuffer(width: 60, height: 60, fill: .black), at: .init(x: 40, y: 40))
    layer.mask = LayerMask(size: .init(width: 60, height: 60), fill: 128, origin: .init(x: 40, y: 40))
    layer.style = LayerStyle()
    var shadow = DropShadowEffect()
    shadow.blendMode = .normal
    shadow.color = RGBA(r: 200 / 255, g: 0, b: 0)
    shadow.distance = 4
    shadow.size = 12
    for spread in [0.0, 0.25, 0.5, 1] {
        shadow.spread = spread
        layer.style?.dropShadow = shadow
        let image = sample(layer)
        #expect(abs(image.pixel(70, 70).x * 255 - (spread == 0 ? 37 : 75)) < 1)
    }
}

@Test func linearGradientPixelEndpoints() throws {
    // Gray codes in stored PSD composites, sampled at (3w/4, h/2).
    let cases: [(Int, Int, Double, Double, Float)] = [
        (65, 33, 0, 1, 188), (128, 64, 30, 1, 184), (128, 64, 45, 1, 191),
        (96, 32, 90, 1, 128), (63, 17, 90, 1, 135), (128, 64, 135, 1, 64), (31, 11, 123, 0.75, 26),
        (19, 13, -27, 0.6, 237), (27, 21, -71, 0.75, 161), (39, 27, -117, 0.6, 64)
    ]
    let compositor = Compositor()
    for (width, height, angle, scale, code) in cases {
        var fill = GradientFill(angle: angle, scale: scale)
        fill.usesPixelLine = true
        var overlay = GradientOverlayEffect()
        overlay.angle = angle
        overlay.scale = scale
        overlay.usesPixelLine = true
        let origin = IntPoint(x: 19, y: 7)
        let size = IntSize(width: width, height: height)
        var shape = Layer.pixels("Overlay", buffer: PixelBuffer(width: width, height: height, fill: .white), at: origin)
        shape.style = LayerStyle()
        shape.style?.gradientOverlay = overlay
        var live = Layer(name: "Fill", content: .gradientFill(fill))
        live.mask = LayerMask(size: size, fill: 255, origin: origin)
        live.mask?.defaultValue = 0
        let p = origin + IntPoint(x: 3 * width / 4, y: height / 2)
        for layer in [shape, live] {
            let doc = Document(size: IntSize(width: 160, height: 80), layers: [layer])
            let cpu = CPUComposite(doc).pixel(at: p)
            let gpu = try compositor.samplePrecise(doc, in: IntRect(origin: p, size: .init(width: 1, height: 1)))
            #expect(abs(cpu.x * 255 - code) < 1, "\(layer.name) at \(angle)°")
            expectPixel(gpu.colors[0], cpu, tolerance: 0.0006)
        }
    }
}

@Test func effectDrawingScaledAngle() {
    var layer = Layer.pixels("Overlay", buffer: PixelBuffer(width: 17, height: 17, fill: .white), at: .init(x: 87, y: 111))
    layer.style = LayerStyle()
    var overlay = GradientOverlayEffect()
    overlay.style = .angle
    overlay.angle = 17
    overlay.scale = 0.75
    layer.style?.gradientOverlay = overlay
    let image = sample(layer)
    #expect(image.pixel(101, 118).x < 0.01)
    #expect(image.pixel(100, 118).x > 0.98)
    #expect(abs(image.pixel(101, 119).x * 255 - 7) < 1)
}

@Test func effectDrawingGradientStrokeFrame() {
    var layer = Layer.pixels("Stroke", buffer: PixelBuffer(width: 40, height: 40, fill: .white), at: .init(x: 40, y: 40))
    layer.style = LayerStyle()
    var stroke = StrokeEffect()
    stroke.gradient = .blackWhite
    stroke.gradientAngle = 0
    // A 12 px outside stroke spans 64 px, a 7 px centered stroke spans
    // 48 px, and an inside stroke keeps one pixel of margin on each side.
    for (alignment, size, x, expected) in [(StrokeAlignment.outside, 12.0, 31, Float(3.0 / 64)),
                                           (.center, 7, 40, 4.0 / 48), (.inside, 8, 40, 1.0 / 42)] {
        stroke.position = alignment
        stroke.size = size
        layer.style?.stroke = stroke
        let result = sample(layer)
        #expect(abs(result.pixel(x, 60).x - expected) < 0.001)
    }
}

@Test func fillDrawingReflectedDiagonal() {
    let fill = GradientFill(style: .reflected, angle: 30)
    let layer = Layer(name: "Reflected", content: .gradientFill(fill))
    let document = Document(size: IntSize(width: 4, height: 4), layers: [layer])
    let cpu = CPUComposite(document)
    let image = Compositor().flatten(document)
    for y in 0..<4 {
        for x in 0..<4 {
            let expected = Float(abs(x - y)) / 4
            #expect(abs(cpu.pixel(at: .init(x: x, y: y)).x - expected) < 0.001)
            #expect(abs(image.pixel(x, y).x - expected) < 0.001)
        }
    }
}

@Test(arguments: [ColorMode.rgb, .grayscale, .lab])
func fillDrawingTilesAndReducedEdges(mode: ColorMode) throws {
    let compositor = Compositor()
    for depth in mode.supportedDepths {
        for style in [GradientStyle.angle, .reflected, .radial, .diamond] {
            let fill = GradientFill(style: style, angle: 17, scale: 0.75)
            var layer = Layer(name: "Masked fill", content: .gradientFill(fill))
            layer.mask = LayerMask(size: IntSize(width: 33, height: 17), fill: 128, origin: .init(x: 244, y: 0))
            layer.mask?.defaultValue = 0
            var doc = Document(size: IntSize(width: 277, height: 17), layers: [layer])
            doc.convertColorMode(to: mode, depth: depth)
            try #require(doc.colorMode == mode && doc.pixelFormat.bitDepth == depth)
            let cpu = CPUComposite(doc)
            let band = IntRect(x: 254, y: 7, width: 23, height: 2)
            let pixels = try compositor.samplePrecise(doc, in: band).colors
            for x in band.minX..<band.maxX {
                let p = IntPoint(x: x, y: 8)
                expectPixel(pixels[band.width + x - band.x], cpu.pixel(at: p), tolerance: depth == .eight ? 0.0006 : 0.00005)
            }
            // Both dimensions end in a one-pixel display cell.
            let target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: 4))
            let texture = try compositor.renderForDisplay(doc, dirty: nil, target: target)
            let image = try readPrivateDrawable(texture, compositor: compositor)
            expectPixel(image.pixel(69, 4), cpu.pixel(at: .init(x: 276, y: 16)), tolerance: 0.002)
        }
    }
}

@Test(arguments: [ColorMode.rgb, .grayscale, .lab])
func effectDrawingMaskAtTileBoundary(mode: ColorMode) throws {
    let compositor = Compositor()
    for depth in mode.supportedDepths {
        let size = IntSize(width: 304, height: 64)
        var doc = Document(size: size, layers: [])
        doc.convertColorMode(to: mode, depth: depth)
        try #require(doc.colorMode == mode && doc.pixelFormat.bitDepth == depth)
        let origin = IntPoint(x: 260, y: 16)
        let square = PixelBuffer(width: 32, height: 32, fill: .white)
        var layer = Layer.pixels("Boundary", buffer: square, at: origin, format: doc.pixelFormat)
        layer.mask = LayerMask(size: square.size, fill: 64, origin: origin)
        layer.mask?.defaultValue = 0
        var stroke = StrokeEffect()
        stroke.size = 4
        layer.style = LayerStyle()
        layer.style?.stroke = stroke
        doc.layers = [layer]
        let expected = Float(64) / 255
        for factor in [1, 2] {
            let target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: factor))
            let texture = try compositor.renderForDisplay(doc, dirty: nil, target: target)
            let image = try readPrivateDrawable(texture, compositor: compositor)
            #expect(abs(image.pixel(256 / factor, 32 / factor).w - expected) < 0.002)
            #expect(image.pixel(256 / factor - 1, 32 / factor).w == 0)
        }
        try Compositor.exportSource(for: doc).withBand(containing: 32) { band in
            #expect(abs(band.pixel(x: 256, y: 32).w - expected) < 0.002)
        }
    }
}

@Test func effectDrawingMirroredCorners() {
    // Equal distances, then a fainter pixel closer by less than one pixel.
    // Mirroring either axis must preserve the stronger edge.
    for spread in [false, true] {
        var samples = [Float]()
        for (x, y, dx, dy) in [(5, 6, 5, 2), (5, 2, 5, 6), (5, 6, 3, 6), (3, 6, 5, 6),
                               (5, 6, 6, 4), (3, 6, 2, 4), (5, 6, 4, 6), (5, 2, 4, 2)] {
            var pixels = PixelBuffer(width: 9, height: 9)
            pixels.setPixel(dx, dy, RGBA(white: 0, a: 0.125).premultiplied)
            pixels.setPixel(x, y, .init(0, 0, 0, 1))
            var layer = Layer.pixels("Corner", buffer: pixels)
            layer.style = LayerStyle()
            if spread {
                var shadow = DropShadowEffect()
                shadow.distance = 0
                shadow.opacity = 1
                shadow.size = 2
                shadow.spread = 1
                layer.style?.dropShadow = shadow
            } else {
                var stroke = StrokeEffect()
                stroke.size = 2
                layer.style?.stroke = stroke
            }
            samples.append(sample(layer, width: 9, height: 9).pixel(4, 4).w)
        }
        #expect(Set(samples).count == 1)
        #expect(abs(samples[0] - 0.764) < 0.002)
    }
}

@Test func effectDrawingPreciseRange() {
    for inner in [false, true] {
        var layer = Layer.pixels("Glow", buffer: PixelBuffer(width: 40, height: 40, fill: .black), at: .init(x: 30, y: 30))
        layer.style = LayerStyle()
        for current in [true, false] {
            layer.style?.usesCoverageDrawing = current ? true : nil
            var values = [Float]()
            for range in [0.5, 0.2, 1] {
                if inner {
                    var glow = InnerGlowEffect()
                    glow.color = .white
                    glow.opacity = 1
                    glow.technique = .precise
                    glow.range = range
                    glow.size = 20
                    layer.style?.innerGlow = glow
                } else {
                    var glow = OuterGlowEffect()
                    glow.color = .white
                    glow.opacity = 1
                    glow.technique = .precise
                    glow.range = range
                    glow.size = 20
                    layer.style?.outerGlow = glow
                }
                values.append(sample(layer).pixel(inner ? 40 : 20, 50).x)
            }
            #expect(abs(values[0] - (inner ? 0.475 : 0.525)) < 0.002)
            if current {
                #expect(values[1] == 1)
                #expect(abs(values[2] - values[0] / 2) < 0.002)
            } else {
                #expect(values[1] < values[0] && values[2] > values[0])
            }
        }
    }
}

@Test func effectDrawingMixedDistanceSearch() {
    var layer = Layer.pixels("Partial", buffer: PixelBuffer(width: 64, height: 64, fill: RGBA(white: 0, a: 0.25)),
                             at: .init(x: 48, y: 48))
    layer.style = LayerStyle()
    var glow = OuterGlowEffect()
    glow.technique = .precise
    glow.size = 20
    glow.opacity = 1
    layer.style?.outerGlow = glow
    layer.style?.bevelEmboss = BevelEmbossEffect()
    let silhouette = sample(layer)
    var stroke = StrokeEffect()
    stroke.size = 3
    layer.style?.stroke = stroke
    let mixed = sample(layer)
    for x in 28..<45 {
        #expect(mixed.pixel(x, 80) == silhouette.pixel(x, 80))
    }
    layer.style?.outerGlow = nil
    layer.style?.bevelEmboss = nil
    let coverage = sample(layer)
    #expect(abs(coverage.pixel(45, 80).w - 0.25) < 0.002)
    #expect(mixed.pixel(45, 80).w < 1)
}

@Test(arguments: frameBackends)
func angleGradientCardinalAxes(backend: String) throws {
    let compositor = Compositor(context: try MetalContext(frameBackend: backend))
    for width in [40, 41] {
        let size = IntSize(width: width, height: width - 10)
        for angle in [0.0, 90, 180, 270, 89.9] {
            for reverse in [false, true] {
                let fill = GradientFill(style: .angle, angle: angle, reverse: reverse)
                let reference = Document(size: size, layers: [Layer(name: "Fill", content: .gradientFill(fill))])
                let cpu = CPUComposite(reference)
                var overlay = Layer.pixels("Overlay", buffer: PixelBuffer(width: width, height: size.height, fill: .white))
                overlay.style = LayerStyle()
                overlay.style?.gradientOverlay = GradientOverlayEffect()
                overlay.style?.gradientOverlay?.style = .angle
                overlay.style?.gradientOverlay?.angle = angle
                overlay.style?.gradientOverlay?.reverse = reverse
                var stroke = Layer.pixels("Stroke", buffer: PixelBuffer(width: width - 6, height: size.height - 6, fill: .white),
                                          at: .init(x: 3, y: 3))
                stroke.style = LayerStyle()
                stroke.style?.stroke = StrokeEffect()
                stroke.style?.stroke?.gradientStyle = .angle
                stroke.style?.stroke?.gradientAngle = angle
                // Stroke has no Reverse switch. Reverse the two stops instead.
                stroke.style?.stroke?.gradient = reverse ? .twoColor(.white, .black) : .blackWhite
                for layer in [reference.layers[0], overlay, stroke] {
                    let doc = Document(size: size, layers: [layer])
                    let target = CanvasTarget(rect: doc.bounds, grid: DisplayGrid(factor: 1))
                    let texture = try compositor.renderForDisplay(doc, dirty: nil, target: target)
                    let image = try readPrivateDrawable(texture, compositor: compositor)
                    var error: Float = 0
                    for y in 0..<size.height {
                        for x in 0..<width {
                            if layer.id == stroke.id && min(x, y, width - 1 - x, size.height - 1 - y) != 1 { continue }
                            let expected = cpu.pixel(at: IntPoint(x: x, y: y))
                            error = max(error, abs(image.pixel(x, y).x - expected.x))
                        }
                    }
                    #expect(error < 0.002, "\(layer.name), \(width) px, \(angle)°, reverse \(reverse)")
                }
            }
        }
    }
}

@Test(arguments: [StrokeAlignment.outside, .center, .inside])
func strokeWidthCountsOnceInMaskPadding(position: StrokeAlignment) {
    var style = LayerStyle()
    style.stroke = StrokeEffect()
    style.stroke?.size = 40
    style.stroke?.position = position
    for factor in [1, 2, 4] {
        let parameters = LayerStyleParameters(style, light: GlobalLight(), factor: factor)
        // Stroke widths specify the two sides of one distance search, with no translation.
        #expect(parameters.padding == 40 / factor + 4)
    }
}

@Test(arguments: frameBackends)
func updatedDrawingRefreshesTheCanvas(backend: String) throws {
    let context = try MetalContext(frameBackend: backend)
    let size = IntSize(width: 40, height: 30)
    func layers(earlier: Bool) -> [Layer] {
        var angle = GradientFill(style: .angle, angle: 0)
        angle.reflectedAngle = false
        var tile = PatternFill(pattern: Pattern.builtInPresets[0], scale: 0.75, angle: 37)
        var style = LayerStyle()
        if earlier {
            angle.usesCoverageDrawing = nil
            tile.placement.usesPixelGrid = nil
            style.usesCoverageDrawing = nil
        }
        var overlay = Layer.pixels("Overlay and Stroke", buffer: PixelBuffer(width: 34, height: 24, fill: .white),
                                   at: .init(x: 3, y: 3))
        style.gradientOverlay = GradientOverlayEffect()
        style.gradientOverlay?.style = .angle
        style.gradientOverlay?.angle = 0
        style.gradientOverlay?.reverse = !earlier
        style.stroke = StrokeEffect()
        style.stroke?.gradientStyle = .angle
        style.stroke?.gradientAngle = 0
        style.stroke?.gradient = earlier ? .blackWhite : .twoColor(.white, .black)
        overlay.style = style
        var pattern = Layer(name: "Overlay", content: .solidColor(.white))
        pattern.style = LayerStyle()
        pattern.style?.patternOverlay = PatternOverlayEffect(fill: tile)
        return [overlay, Layer(name: "Angle", content: .gradientFill(angle)),
                Layer(name: "Tile", content: .patternFill(tile)), pattern]
    }
    func display(_ doc: Document, on compositor: Compositor) throws -> PixelBuffer {
        let target = CanvasTarget(rect: doc.bounds, grid: .full)
        let texture = try compositor.renderForDisplay(doc, dirty: nil, target: target)
        return try readPrivateDrawable(texture, compositor: compositor)
    }
    for (old, current) in zip(layers(earlier: true), layers(earlier: false)) {
        let canvas = Compositor(context: context)
        var doc = Document(size: size, layers: [old])
        let before = try display(doc, on: canvas)
        let changed = doc.updateEffectsAndFills()
        try #require(changed)
        let after = try display(doc, on: canvas)
        let fresh = try display(Document(size: size, layers: [current]), on: Compositor(context: context))
        #expect(after == fresh, "\(old.name)")
        #expect(before != after, "\(old.name)")
        if old.kind == .gradientFill || old.style?.gradientOverlay != nil {
            for image in [before, after] {
                #expect(image.pixel(20, 6).x < image.pixel(20, 24).x)
                #expect(image.pixel(20, 1).x < image.pixel(20, 28).x)
            }
        }
    }
}

@Test func trimKeepsCachedShapeEffectsBeyondPaintedTiles() throws {
    let size = IntSize(width: 1024, height: 40)
    // The cached gradient fades out several tiles before the outline. The stroke reaches into the next tile.
    var layer = Layer.pixels("Shape", buffer: PixelBuffer(width: 12, height: 22, fill: .white), at: IntPoint(x: 4, y: 3))
    let rect = Subpath(anchors: [CGPoint(x: 4, y: 3), CGPoint(x: 768, y: 3), CGPoint(x: 768, y: 25), CGPoint(x: 4, y: 25)]
        .map { PathAnchor($0) }, isClosed: true)
    let shape = try #require(VectorMask(path: VectorPath(name: "Shape", subpaths: [rect])))
    layer.effectShapeMask = shape
    var stroke = StrokeEffect()
    (stroke.position, stroke.size, stroke.color) = (.outside, 3, RGBA(r: 0, g: 1, b: 0))
    layer.style = LayerStyle()
    layer.style?.stroke = stroke
    var document = Document(size: size, layers: [layer])
    let compositor = Compositor()
    expectPixel(compositor.flatten(document).pixel(769, 14), SIMD4(0, 1, 0, 1), tolerance: 0.01)
    let bounds = try #require(try compositor.trimBounds(document, transparent: true))
    #expect(bounds.contains(IntPoint(x: 769, y: 14)))
    #expect(bounds.maxX < size.width)

    // Reduced density lets an overlay through even outside the outline.
    document.layers[0].effectShapeMask?.adjustments = MaskAdjustments(density: 0.5)
    document.layers[0].style?.colorOverlay = ColorOverlayEffect()
    #expect(try compositor.trimBounds(document, transparent: true) == document.bounds)
}

/// Cached PSD shapes with a transparent gradient keep their vector outline in `effectShapeMask` so
/// strokes follow the shape rather than fading paint, without cutting antialiased edges twice.
@Test func effectShapeMaskShapesStrokeWithoutClippingCachedEdgeTwice() throws {
    let size = IntSize(width: 40, height: 40)
    let ground = Layer(name: "Background", content: .solidColor(.white))
    var buffer = PixelBuffer(size: size)
    for y in 3..<25 {
        for x in 4..<26 {
            let g = Float(25 - x) / 21 * 0.8
            buffer.setPixel(x, y, RGBA(r: 1, g: 0, b: 0, a: g).premultiplied)
        }
    }
    let rect = Subpath(anchors: [CGPoint(x: 4, y: 3), CGPoint(x: 26, y: 3), CGPoint(x: 26, y: 25), CGPoint(x: 4, y: 25)]
        .map { PathAnchor($0) }, isClosed: true)
    let shapeMask = try #require(VectorMask(path: VectorPath(name: "Shape", subpaths: [rect])))
    var stroke = StrokeEffect()
    (stroke.position, stroke.size, stroke.color) = (.outside, 3, RGBA(r: 0, g: 1, b: 0))

    let compositor = Compositor()
    // 1. Full-density raster mask covering x >= 12: solid green stroke on both sides, even where gradient alpha is 0.
    var layer = Layer.pixels("Shape", buffer: buffer)
    layer.effectShapeMask = shapeMask
    layer.mask = LayerMask(size: IntSize(width: 28, height: 40), fill: 255, origin: IntPoint(x: 12, y: 0))
    layer.mask?.defaultValue = 0
    layer.style = LayerStyle()
    layer.style?.stroke = stroke
    let full = compositor.flatten(Document(size: size, layers: [ground, layer]))
    expectPixel(full.pixel(9, 14), SIMD4(0, 1, 0, 1), tolerance: 0.01)
    expectPixel(full.pixel(26, 14), SIMD4(0, 1, 0, 1), tolerance: 0.01)
    let g12 = Float(13) / 21 * 0.8
    expectPixel(full.pixel(12, 14), SIMD4(1, 1 - g12, 1 - g12, 1), tolerance: 0.01)

    // 2. Raster mask at 50% density: half-strength outer stroke at x=1 and exact inside/outside mix at x=4.
    layer.mask?.adjustments = MaskAdjustments(density: 0.5)
    let half = compositor.flatten(Document(size: size, layers: [ground, layer]))
    expectPixel(half.pixel(1, 14), SIMD4(0.5, 1, 0.5, 1), tolerance: 0.015)
    expectPixel(half.pixel(2, 14), SIMD4(0, 1, 0, 1), tolerance: 0.01)
    expectPixel(half.pixel(4, 14), SIMD4(0.5, 0.6, 0.1, 1), tolerance: 0.015)
    expectPixel(half.pixel(26, 14), SIMD4(0, 1, 0, 1), tolerance: 0.01)

    // 3. Antialiased half-pixel vector edge (x=4.5 -> v=0.5 at x=4) baked into pixels (v*g = 0.4) must not clip twice.
    var edgeBuffer = PixelBuffer(size: size)
    for y in 3..<25 {
        edgeBuffer.setPixel(4, y, RGBA(r: 1, g: 0, b: 0, a: 0.4).premultiplied)
        for x in 5..<26 {
            edgeBuffer.setPixel(x, y, RGBA(r: 1, g: 0, b: 0, a: 0.8).premultiplied)
        }
    }
    let halfEdgeRect = Subpath(anchors: [CGPoint(x: 4.5, y: 3), CGPoint(x: 26, y: 3), CGPoint(x: 26, y: 25), CGPoint(x: 4.5, y: 25)]
        .map { PathAnchor($0) }, isClosed: true)
    let halfEdgeMask = try #require(VectorMask(path: VectorPath(name: "HalfEdge", subpaths: [halfEdgeRect])))
    var edgeLayer = Layer.pixels("Edge", buffer: edgeBuffer)
    edgeLayer.effectShapeMask = halfEdgeMask
    let unstyled = compositor.flatten(Document(size: size, layers: [ground, edgeLayer]))
    expectPixel(unstyled.pixel(4, 14), SIMD4(1, 0.6, 0.6, 1), tolerance: 0.01)
    edgeLayer.style = LayerStyle()
    edgeLayer.style?.stroke = stroke
    let styledEdge = compositor.flatten(Document(size: size, layers: [edgeLayer]))
    // At x=4 (v=0.5): red stays 0.4 (not 0.2), outside green stroke covers 1 - v = 0.5 -> premult (0.4, 0.5, 0, 0.9).
    expectPixel(styledEdge.pixel(4, 14), SIMD4(0.4, 0.5, 0, 0.9), tolerance: 0.02)

    // 4. Live Gradient Fill with transparent stops follows its vector mask rather than fading the Stroke.
    let transparentRamp = Gradient(stops: [
        .init(location: 0, color: RGBA(r: 1, g: 0, b: 0, a: 1)),
        .init(location: 1, color: RGBA(r: 1, g: 0, b: 0, a: 0)),
    ])
    var live = Layer(name: "Live", content: .gradientFill(GradientFill(gradient: transparentRamp, angle: 0)))
    live.vectorMask = shapeMask
    live.style = LayerStyle()
    live.style?.stroke = stroke
    let liveImage = compositor.flatten(Document(size: size, layers: [live]))
    expectPixel(liveImage.pixel(26, 14), SIMD4(0, 1, 0, 1), tolerance: 0.01)
    #expect(liveImage.pixel(25, 14).y < 0.01)

    // 5. With Transparency Shapes Layer on, adding a Stroke to a Color Burn cached shape must not darken
    // interior paint by folding paint alpha into Fill.
    var burnBuffer = PixelBuffer(size: size)
    for y in 3..<25 {
        for x in 4..<26 {
            burnBuffer.setPixel(x, y, RGBA(r: 0.2, g: 0.2, b: 0.2, a: 0.5).premultiplied)
        }
    }
    let midGray = Layer(name: "MidGray", content: .solidColor(RGBA(r: 0.5, g: 0.5, b: 0.5)))
    var burnLayer = Layer.pixels("BurnShape", buffer: burnBuffer)
    burnLayer.blendMode = .colorBurn
    burnLayer.effectShapeMask = shapeMask
    let unstyledBurn = compositor.flatten(Document(size: size, layers: [midGray, burnLayer]))
    burnLayer.style = LayerStyle()
    burnLayer.style?.stroke = stroke
    let styledBurn = compositor.flatten(Document(size: size, layers: [midGray, burnLayer]))
    expectPixel(unstyledBurn.pixel(12, 14), SIMD4(0.25, 0.25, 0.25, 1), tolerance: 0.01)
    expectPixel(styledBurn.pixel(12, 14), SIMD4(0.25, 0.25, 0.25, 1), tolerance: 0.01)

    // 6. Pattern Overlay on a cached transparent-gradient shape matches between Metal and CPUComposite,
    // including where gradient alpha is 0 and along the antialiased half-pixel edge.
    let swatch = ChromaCore.Pattern(name: "Blue", width: 1, height: 1, rgba8: Data([0, 0, 255, 255]))
    var overlayLayer = Layer.pixels("OverlayEdge", buffer: edgeBuffer)
    overlayLayer.effectShapeMask = halfEdgeMask
    overlayLayer.style = LayerStyle()
    var patternOverlay = PatternOverlayEffect(pattern: swatch)
    patternOverlay.opacity = 0.5
    overlayLayer.style?.patternOverlay = patternOverlay
    let overlayDoc = Document(size: size, layers: [ground, overlayLayer])
    let metalOverlay = compositor.flatten(overlayDoc), cpuOverlay = CPUComposite(overlayDoc)
    for point in [IntPoint(x: 4, y: 14), IntPoint(x: 12, y: 14), IntPoint(x: 25, y: 14), IntPoint(x: 30, y: 14)] {
        expectPixel(metalOverlay.pixel(point.x, point.y), cpuOverlay.pixel(at: point), tolerance: 0.015)
    }

    // 7. `effectShapeMask` becomes inert when `vectorMaskHidesEffects` is set or a real `vectorMask` is added,
    // and clamps to the canvas when density < 1 gives nonzero outside coverage.
    var hides = Layer.pixels("Hides", buffer: edgeBuffer)
    hides.effectShapeMask = shapeMask
    hides.vectorMaskHidesEffects = true
    hides.style = LayerStyle()
    hides.style?.stroke = stroke
    let hidesImg = compositor.flatten(Document(size: size, layers: [ground, hides]))
    expectPixel(hidesImg.pixel(26, 14), SIMD4(0, 1, 0, 1), tolerance: 0.01)

    var withRealMask = Layer.pixels("RealMask", buffer: edgeBuffer)
    withRealMask.effectShapeMask = shapeMask
    let wideRect = Subpath(anchors: [CGPoint(x: 0, y: 0), CGPoint(x: 38, y: 0), CGPoint(x: 38, y: 38), CGPoint(x: 0, y: 38)]
        .map { PathAnchor($0) }, isClosed: true)
    withRealMask.vectorMask = VectorMask(path: VectorPath(name: "Wide", subpaths: [wideRect]))
    withRealMask.style = LayerStyle()
    withRealMask.style?.stroke = stroke
    let realMaskImg = compositor.flatten(Document(size: size, layers: [ground, withRealMask]))
    expectPixel(realMaskImg.pixel(26, 14), SIMD4(0, 1, 0, 1), tolerance: 0.01)
    expectPixel(realMaskImg.pixel(38, 14), SIMD4(1, 1, 1, 1), tolerance: 0.01)

    var denseShape = shapeMask
    denseShape.adjustments = MaskAdjustments(density: 0.5)
    var denseLayer = Layer.pixels("DenseShape", buffer: buffer)
    denseLayer.effectShapeMask = denseShape
    denseLayer.style = LayerStyle()
    var insideStroke = StrokeEffect()
    (insideStroke.size, insideStroke.position, insideStroke.color) = (2, .inside, RGBA(r: 0, g: 1, b: 0))
    denseLayer.style?.stroke = insideStroke
    let denseImg = compositor.flatten(Document(size: size, layers: [ground, denseLayer]))
    // Nonzero outside coverage clamps at the canvas edge, so an inside stroke appears along x = 0.
    #expect(denseImg.pixel(0, 35).y > denseImg.pixel(0, 35).x + 0.1)
}
