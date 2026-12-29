import ChromaCore
import Foundation
import Metal
import Testing
@testable import ChromaRender

@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func patternOverlayMatchesSamplerAcrossStyleTiles(format: PixelFormat) throws {
    let pattern = Pattern(name: "Stripe", width: 3, height: 1, rgba8: Data([
        255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 0
    ]))
    let fill = PatternFill(pattern: pattern, scale: 0.875, angle: 17, offset: SIMD2(-1, 2))
    var style = LayerStyle()
    style.patternOverlay = PatternOverlayEffect(fill: fill)
    var layer = Layer(name: "Overlay", content: .solidColor(.white))
    layer.fillOpacity = 0
    layer.style = style
    let doc = Document(size: IntSize(width: 523, height: 6), pixelFormat: format, layers: [layer])
    let rect = IntRect(x: 245, y: 1, width: 25, height: 4)
    let sampled = try Compositor().samplePrecise(doc, in: rect)
    let sampler = fill.sampler()
    for y in rect.minY..<rect.maxY {
        for x in rect.minX..<rect.maxX {
            let expected = sampler.pixel(at: IntPoint(x: x, y: y))
            expectPixel(sampled.colors[(y - rect.y) * rect.width + x - rect.x], expected, tolerance: 0.001)
        }
    }
}

@Test(arguments: [(ColorMode.rgb, PixelFormat.rgba8), (.rgb, .rgba16u), (.rgb, .rgba32f),
                  (.grayscale, .rgba16u), (.lab, .rgba16u)], [1, 4])
func patternOverlayDisplayBackendsMatchPatternFill(configuration: (ColorMode, PixelFormat), factor: Int) throws {
    let (mode, format) = configuration
    let pattern = Pattern(name: "Weave", width: 3, height: 2, rgba8: Data([
        90, 25, 220, 255, 160, 100, 35, 127, 29, 90, 22, 115,
        68, 48, 80, 255, 190, 111, 60, 210, 7, 10, 150, 233
    ]))
    let fill = PatternFill(pattern: pattern, scale: 0.875, angle: 77, offset: SIMD2(1.33, -0.875))
    var overlay = Layer(name: "Overlay", content: .solidColor(.white))
    overlay.fillOpacity = 0
    overlay.style = LayerStyle()
    overlay.style?.patternOverlay = PatternOverlayEffect(fill: fill)
    var document = Document(size: IntSize(width: 267, height: 14), layers: [overlay])
    document.convertColorMode(to: mode, depth: format.bitDepth)
    let converted = try #require(document.layers.first?.style?.patternOverlay?.fill)
    let sampler = converted.sampler(footprint: factor)
    let rect = IntRect(x: 242, y: 3, width: 25, height: 11)
    let grid = DisplayGrid(factor: factor)
    let target = CanvasTarget(rect: rect, grid: grid)
    let origin = grid.covering(rect).origin
    for backend in frameBackends {
        let context = try MetalContext(frameBackend: backend)
        if backend == "metal4" { try #require(context.metal4Frames != nil) }
        let compositor = Compositor(context: context)
        let texture = try compositor.renderForDisplay(document, dirty: nil, target: target)
        let pixels = try readOverlayTexture(texture, context: context)
        for y in 0..<pixels.height {
            for x in 0..<pixels.width {
                let cell = IntRect(x: (origin.x + x) * factor, y: (origin.y + y) * factor, width: factor, height: factor)
                var expected = sampler.pixel(over: cell.intersection(document.bounds))
                if mode == .grayscale {
                    let gray = expected.x * 0.299 + expected.y * 0.587 + expected.z * 0.114
                    expected = SIMD4(gray, gray, gray, expected.w)
                }
                expectPixel(pixels.pixel(x, y), expected, tolerance: 0.0015)
            }
        }
    }
}

@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func aBakedOverlayReachesBeyondThePaintWhenOnlyMasksShapeIt(format: PixelFormat) throws {
    let pattern = Pattern(name: "Red", width: 1, height: 1, rgba8: Data([255, 0, 0, 255]))
    let size = IntSize(width: 1024, height: 4)
    let compositor = Compositor()
    for empty in [false, true] {
        var layer = empty ? Layer.pixels("Empty", format: format)
            : .pixels("Dot", buffer: PixelBuffer(width: 1, height: 1, fill: .white), format: format)
        layer.transparencyShapesLayer = false
        layer.style = LayerStyle()
        layer.style?.patternOverlay = PatternOverlayEffect(pattern: pattern)
        if empty {
            var mask = LayerMask(size: IntSize(width: 8, height: 4), fill: 128, origin: IntPoint(x: 1016, y: 0))
            mask.defaultValue = 0
            layer.mask = mask
        }
        let document = Document(size: size, pixelFormat: format, layers: [layer])
        let live = try compositor.samplePrecise(document, in: document.bounds).colors
        let baked = try compositor.bakingPatternStyle(for: layer, in: document)
        for x in [0, 512, 1015, 1016, 1023] {
            let point = IntPoint(x: x, y: 2)
            let expected = live[point.y * size.width + x]
            #expect((expected.w > 0) == (!empty || x >= 1016))
            expectPixel(baked.pixel(atDocument: point), expected, tolerance: 0.001)
        }
    }
}

@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func aCanvasShapedBakeCannotDiscardPaintBeyondTheCanvas(format: PixelFormat) throws {
    let pattern = Pattern(name: "Red", width: 1, height: 1, rgba8: Data([255, 0, 0, 255]))
    var layer = Layer.pixels("Dot", buffer: PixelBuffer(width: 1, height: 1, fill: .white), at: IntPoint(x: -4, y: 0), format: format)
    layer.transparencyShapesLayer = false
    layer.style = LayerStyle()
    layer.style?.patternOverlay = PatternOverlayEffect(pattern: pattern)
    let document = Document(size: IntSize(width: 10, height: 4), pixelFormat: format, layers: [layer])
    #expect { try Compositor().bakingPatternStyle(for: layer, in: document) } throws: {
        $0.localizedDescription.contains("Dot") && $0.localizedDescription.contains("outside the canvas")
    }
}

@Test func patternOverlayIncrementalDamageAndViewportWork() throws {
    let pattern = Pattern(name: "Cells", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))
    var layer = Layer(name: "Overlay", content: .solidColor(.white))
    layer.style = LayerStyle()
    layer.style?.patternOverlay = PatternOverlayEffect(pattern: pattern)
    let rect = IntRect(x: 246, y: 16, width: 24, height: 19)
    let target = CanvasTarget(rect: rect, grid: .full)
    let context = try MetalContext()
    for side in [600, 100_000] {
        var document = Document(size: IntSize(width: side, height: side), layers: [layer])
        let renderer = Compositor(context: context)
        let viewport = ViewportComposite()
        let pyramid = LayerPyramid()
        let first = try viewport.render(document, target: target, dirty: nil, compositor: renderer, pyramid: pyramid)
        #expect(viewport.styles.cachedStyleTexels == 2 * Tile.size * Tile.size)
        let before = try readOverlayTexture(first, context: context)
        expectPixel(before.pixel(10, 0), SIMD4(1, 0, 0, 1))
        expectPixel(before.pixel(11, 0), SIMD4(0, 0, 1, 1))

        document.updateLayer(layer.id) { $0.style?.patternOverlay?.offset.x = 1 }
        let dirty = IntRect(x: 254, y: 17, width: 4, height: 2)
        let edited = try viewport.render(document, target: target, dirty: dirty, compositor: renderer, pyramid: pyramid)
        let incremental = try readOverlayTexture(edited, context: context)
        let clean = try ViewportComposite().render(document, target: target, dirty: nil, compositor: renderer, pyramid: pyramid)
        #expect(try readOverlayTexture(clean, context: context) == incremental)
        #expect(incremental != before)
    }
}

private func readOverlayTexture(_ texture: any MTLTexture, context: MetalContext) throws -> PixelBuffer {
    let copy = try context.makeTexture(width: texture.width, height: texture.height, format: .rgba16Float)
    let command = try context.makeFrameCommand(label: "Read pattern overlay")
    try ViewportComposite.copy(IntRect(x: 0, y: 0, width: copy.width, height: copy.height),
                               from: CompositePlane(texture: texture, origin: .zero),
                               to: CompositePlane(texture: copy, origin: .zero), command: command)
    try command.complete()
    return context.readback(copy)
}

@Test func patternOverlayMatchesBakedPaintInsideAClippedGroup() throws {
    let pattern = Pattern(name: "Bars", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))
    let fill = PatternFill(pattern: pattern)
    let area = IntRect(x: 249, y: 6, width: 29, height: 14)
    let size = IntSize(width: 500, height: 28)
    var source = Layer.pixels("Shape", buffer: PixelBuffer(width: area.width, height: area.height, fill: .white),
                              at: area.origin)
    source.fillOpacity = 0.2
    source.mask = LayerMask(size: IntSize(width: 27, height: 13), fill: 181, origin: area.origin)
    source.style = LayerStyle()
    source.style?.outerGlow = OuterGlowEffect()
    source.style?.patternOverlay = PatternOverlayEffect(fill: fill)
    var clip = Layer(name: "Clip", content: .solidColor(RGBA(r: 0, g: 1, b: 0)))
    clip.isClippingMask = true
    var group = Layer.group("Isolated", children: [source, clip])
    group.blendMode = .normal
    group.opacity = 0.7
    let background = Layer(name: "Backdrop", content: .solidColor(RGBA(white: 0.25)))
    let document = Document(size: size, layers: [background, group])

    var baked = source
    baked.content = .pixels(fill.raster(in: area, format: .rgba16f))
    baked.style?.patternOverlay = nil
    baked.fillOpacity = 1
    var expected = document
    expected.updateLayer(group.id) { $0.withChildren { $0 = [baked] } }
    let compositor = Compositor()
    let compare = area.insetBy(dx: -4, dy: -4)
    let live = try compositor.samplePrecise(document, in: compare).colors
    let reference = try compositor.samplePrecise(expected, in: compare).colors
    #expect(live == reference)
}

/// The CPU composite blends the overlay as the GPU does, over a faded fill, and a group with one is drawn on its own.
@Test(arguments: [BlendMode.normal, .multiply, .screen, .difference, .dissolve], [false, true])
func patternOverlayBlendsAlikeOnTheCPU(mode: BlendMode, grouped: Bool) throws {
    let cells = Pattern(name: "Cells", width: 2, height: 1, rgba8: Data([255, 64, 0, 255, 0, 64, 255, 150]))
    var effect = PatternOverlayEffect(pattern: cells, scale: 1.5, angle: 20)
    (effect.blendMode, effect.opacity) = (mode, 0.7)
    var style = LayerStyle()
    style.patternOverlay = effect
    var pixels = Layer.pixels("Pixels", buffer: PixelBuffer(width: 12, height: 8, fill: RGBA(r: 0.8, g: 0.5, b: 0.3, a: 0.9)),
                              at: IntPoint(x: 2, y: 1), format: .rgba32f)
    let top: Layer
    if grouped {
        var group = Layer.group("Group", children: [pixels])
        (group.id, group.style, group.opacity, group.blendMode) = (LayerID(patternSeed: 1), style, 0.8, .passThrough)
        top = group
    } else {
        (pixels.id, pixels.style, pixels.opacity, pixels.fillOpacity) = (LayerID(patternSeed: 1), style, 0.8, 0.6)
        top = pixels
    }
    let paper = Layer(name: "Paper", content: .solidColor(RGBA(r: 0.3, g: 0.9, b: 0.6)))
    let doc = Document(size: IntSize(width: 16, height: 10), pixelFormat: .rgba32f, layers: [paper, top])
    let gpu = try Compositor().samplePrecise(doc, in: doc.bounds), cpu = CPUComposite(doc)
    for y in 0..<doc.size.height {
        for x in 0..<doc.size.width {
            expectPixel(gpu.colors[y * doc.size.width + x], cpu.pixel(at: IntPoint(x: x, y: y)), tolerance: 0.002)
        }
    }
}
