import ChromaCore
import CoreGraphics
import Metal
import Testing
@testable import ChromaRender

@Test(arguments: BlendMode.allCases) func lodPreservesEachBlendMode(_ mode: BlendMode) throws {
    let size = IntSize(width: 48, height: 32)
    let base = lodColor("Backdrop", RGBA(r: 0.22, g: 0.34, b: 0.62, a: 0.81))
    var pattern = PixelBuffer(size: size)
    for y in 0..<size.height {
        for x in 0..<size.width {
            let variation = Float((x + y) % 4) * 0.0005
            pattern.setPixel(x, y, RGBA(r: 0.77 + variation, g: 0.41, b: 0.66, a: 0.52).premultiplied)
        }
    }
    var top = Layer.pixels("Color", buffer: pattern, format: .rgba8)
    top.blendMode = mode
    let document = Document(size: size, layers: [base, top])
    let compositor = Compositor()
    let grid = DisplayGrid(factor: 4)
    let reference = lodBox(try compositor.sample(document, in: document.bounds), factor: grid.factor)
    let output = try lodRead(compositor, document, CanvasTarget(rect: document.bounds, grid: grid))
    let errors = zip(output.data, reference.data).map { abs(Float($0) - Float($1)) }
    #expect(errors.max() ?? 0 <= 0.004, "Maximum premultiplied channel error for \(mode)")
}

@Test(arguments: PixelFormat.allCases) func lodBoxCrossesTileBoundariesAndPremultiplies(_ format: PixelFormat) throws {
    let size = IntSize(width: 544, height: 40)
    var pixels = PixelBuffer(width: 279, height: 24)
    for y in 0..<pixels.height {
        for x in 0..<pixels.width {
            let rgba = x.isMultiple(of: 2) ? RGBA(r: 1, g: 0, b: 0, a: 0.15)
                : RGBA(r: 0, g: 0, b: 1, a: 0.9)
            pixels.setPixel(x, y, rgba.premultiplied)
        }
    }
    let layer = Layer.pixels("Offset", buffer: pixels, at: IntPoint(x: 7, y: -3), format: format)
    let document = Document(size: size, pixelFormat: format, layers: [layer])
    let compositor = Compositor()
    let target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: 4))
    let output = try lodRead(compositor, document, target)
    let reference = lodBox(try compositor.sample(document, in: document.bounds), factor: 4)
    #expect(zip(output.data, reference.data).map { abs(Float($0) - Float($1)) }.max() ?? 0 <= 0.001)
}

@Test func lodPreservesMasksClippingAdjustmentsAndStyleAppearance() throws {
    let size = IntSize(width: 512, height: 320)
    let background = lodColor("Background", RGBA(r: 0.43, g: 0.58, b: 0.68))
    let shape = PixelBuffer(width: 264, height: 136, fill: RGBA(r: 0.82, g: 0.29, b: 0.25, a: 0.9))
    var base = Layer.pixels("Base", buffer: shape, at: IntPoint(x: 96, y: 92), format: .rgba8)
    var style = LayerStyle()
    var shadow = DropShadowEffect()
    shadow.distance = 24
    shadow.size = 20
    style.dropShadow = shadow
    var stroke = StrokeEffect()
    stroke.size = 12
    style.stroke = stroke
    base.style = style
    var clip = lodColor("Clip", RGBA(r: 0.17, g: 0.64, b: 0.96, a: 0.4))
    clip.isClippingMask = true
    clip.blendMode = .screen
    var group = Layer.group("Masked group", children: [base, clip])
    group.mask = LayerMask(size: IntSize(width: 256, height: 288), fill: 192,
                           origin: IntPoint(x: 28, y: 36))
    group.mask?.defaultValue = 32
    var hue = HueSaturationParams()
    hue.hue = 27
    let adjustment = Layer(name: "Hue", content: .adjustment(.hueSaturation(hue)))
    let document = Document(size: size, layers: [background, group, adjustment])
    let compositor = Compositor()
    let grid = DisplayGrid(factor: 4)
    let reference = lodBox(try compositor.sample(document, in: document.bounds), factor: grid.factor)
    let output = try lodRead(compositor, document, CanvasTarget(rect: document.bounds, grid: grid))
    let errors = zip(output.data, reference.data).map { abs(Float($0) - Float($1)) }.sorted()
    // Stroke/blur geometry at reduced resolution permits small deviations at subtexel edges.
    #expect(errors.reduce(0, +) / Float(errors.count) <= 0.01)
    #expect(errors[errors.count * 95 / 100] <= 0.04)
}

@Test func lodViewportPanZoomAndCheckpointEditsMatchFreshRendering() throws {
    let size = IntSize(width: 1120, height: 604)
    let lower = Layer.pixels("Lower", buffer: PixelBuffer(width: size.width, height: size.height, fill: RGBA(white: 0.28)),
                             format: .rgba8)
    let child = Layer.pixels("Child", buffer: PixelBuffer(width: 320, height: 128, fill: RGBA(white: 0.75, a: 0.6)),
                             at: IntPoint(x: 247, y: 95), format: .rgba8)
    var group = Layer.group("Group", children: [child])
    group.mask = LayerMask(size: size, fill: 180)
    let adjustment = Layer(name: "Invert", content: .adjustment(.invert))
    let upper = Layer.pixels("Upper", buffer: PixelBuffer(width: 1, height: 1, fill: .black),
                             at: IntPoint(x: 496, y: 200), format: .rgba8)
    var document = Document(size: size, layers: [lower, group, adjustment, upper])
    let compositor = Compositor()
    let view = CGSize(width: 312, height: 168)
    let draw = CGSize(width: 624, height: 336)
    let first = CanvasTarget.covering(document.bounds, viewport: Viewport(zoom: 1, center: CGPoint(x: 350, y: 220)),
                                      viewSize: view, drawableSize: draw)
    let panned = CanvasTarget.covering(document.bounds, viewport: Viewport(zoom: 1, center: CGPoint(x: 744, y: 220)),
                                       viewSize: view, drawableSize: draw)
    let fit = CanvasTarget.covering(document.bounds, viewport: .fit(size, in: view), viewSize: view, drawableSize: draw)
    #expect(first.rect.intersects(panned.rect))
    #expect(first.rect != panned.rect)
    #expect(first.grid.factor == 1)
    #expect(fit.grid.factor > 1)

    func compare(_ target: CanvasTarget, dirty: IntRect? = nil) throws {
        let actual = try lodRead(compositor, document, target, dirty: dirty)
        let expected = try lodRead(Compositor(), document, target)
        #expect(actual == expected)
        if target.grid == .full {
            #expect(actual == (try Compositor().sample(document, in: target.rect)))
        }
    }
    func paint(_ layer: LayerID, point: IntPoint) throws {
        document.updateLayer(layer) {
            $0.withRaster {
                $0.write(PixelBuffer(width: 10, height: 10, fill: RGBA(r: 0.3, g: 0.8, b: 0.2, a: 0.75)), atDocument: point)
            }
        }
    }
    try compare(first)
    try paint(upper.id, point: IntPoint(x: 494, y: 198))
    try compare(first, dirty: IntRect(x: 494, y: 198, width: 10, height: 10))
    try paint(lower.id, point: IntPoint(x: 870, y: 202))
    try compare(panned)
    try paint(child.id, point: IntPoint(x: 455, y: 120))
    try compare(panned)
    document.updateLayer(group.id) { $0.isVisible = false }
    try compare(panned)
    document.updateLayer(adjustment.id) { $0.content = .adjustment(.desaturate) }
    try compare(panned)
    try compare(fit)
    try compare(first)
}

@Test(arguments: [2, 4])
func paintReusesRefinedBackdropAcrossCheckpointEdges(factor: Int) throws {
    let size = IntSize(width: 512 * factor + 577, height: 673)
    let edge = 512 * factor
    let lower = Layer.pixels("Lower", buffer: PixelBuffer(width: 688, height: 600, fill: .black),
                             at: IntPoint(x: edge - 303, y: 51))
    let upper = Layer.pixels("Paint", buffer: PixelBuffer(width: 1, height: 1, fill: .clear))
    var document = Document(size: size, layers: [lodColor("Paper", .white), lower, upper])
    let compositor = Compositor()
    let target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: factor))
    let refinement = CanvasRefinement(viewport: .fit(size, in: CGSize(width: 400, height: 300)),
                                      visible: document.bounds, reducedQuality: false, overview: nil, timings: nil)
    for _ in 0..<40 {
        let frame = try compositor.renderProgressive(document, dirty: .zero, target: target, refinement: refinement)
        if frame.isFinal { break }
    }
    try #require(compositor.settledViewportTarget(for: document.bounds) == target)

    let crossing = IntRect(x: edge - 32, y: 496, width: 64, height: 60)
    var dab = crossing
    func paint(_ id: LayerID, _ color: RGBA) {
        document.updateLayer(id) { layer in
            let pixels = PixelBuffer(width: dab.width, height: dab.height, fill: color)
            layer.withRaster { $0.write(pixels, atDocument: dab.origin) }
        }
    }
    func checkFrame() throws -> Int {
        let capture = ViewportFrameCapture(profilesResidency: false)
        compositor.benchmarkCapture = capture
        defer { compositor.benchmarkCapture = nil }
        let actual = try lodRead(compositor, document, target, dirty: dab)
        let expected = try lodRead(Compositor(), document, target)
        #expect(actual == expected)
        return capture.checkpointRebuilds
    }
    paint(upper.id, RGBA(white: 0.5, a: 0.5))
    #expect(try checkFrame() == 0)
    // Revisit the opposite corner of the assembled plane, over white paper.
    dab = IntRect(x: 32, y: 24, width: 16, height: 16)
    paint(upper.id, RGBA(white: 0.2, a: 0.5))
    #expect(try checkFrame() == 0)
    // A changed lower tile invalidates both the assembled plane and its earlier pieces.
    dab = crossing
    paint(lower.id, .white)
    _ = try checkFrame()
    paint(upper.id, .clear)
    #expect(try checkFrame() > 0)
}

@Test func wordMaskPaintInvalidatesTheLowerViewportCheckpoint() throws {
    let size = IntSize(width: 16, height: 16)
    let point = IntPoint(x: 7, y: 9)
    let dab = IntRect(origin: point, size: IntSize(width: 1, height: 1))
    var lower = Layer.pixels("Masked", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white),
                             format: .rgba16u)
    lower.mask = LayerMask(size: size, fill: 255)
    lower.mask?.promoteTo16Bit()
    let upper = Layer.pixels("Top", format: .rgba16u)
    var document = Document(size: size, pixelFormat: .rgba16u, layers: [lower, upper])
    let compositor = Compositor()
    let target = CanvasTarget(rect: document.bounds, grid: .full)

    document.setActiveLayer(upper.id)
    let before = try lodRead(compositor, document, target)
    #expect(before.pixel(point.x, point.y).w == 1)

    document.setActiveLayer(lower.id)
    document.updateLayer(lower.id) { layer in
        layer.mask?.wordBuffer?.data[point.y * size.width + point.x] = 15391
        layer.mask?.touch()
    }
    // The frame drawn during the dab bypasses the lower checkpoint. Returning the
    // split above the mask needs to invalidate the old checkpoint in that region.
    let direct = try lodRead(compositor, document, target, dirty: dab)
    #expect(abs(direct.pixel(point.x, point.y).w - Float(15391) / 65535) <= 0.00025)
    document.setActiveLayer(upper.id)
    let cached = try lodRead(compositor, document, target, dirty: dab)
    #expect(cached == direct)
    #expect(cached.pixel(point.x + 1, point.y) == before.pixel(point.x + 1, point.y))
}

private func lodColor(_ name: String, _ color: RGBA) -> Layer {
    Layer(name: name, content: .solidColor(color))
}

private func lodBox(_ pixels: PixelBuffer, factor: Int) -> PixelBuffer {
    var output = PixelBuffer(width: pixels.width / factor, height: pixels.height / factor)
    for y in 0..<output.height {
        for x in 0..<output.width {
            var sum = SIMD4<Float>.zero
            for dy in 0..<factor {
                for dx in 0..<factor { sum += pixels.pixel(x * factor + dx, y * factor + dy) }
            }
            output.setPixel(x, y, sum / Float(factor * factor))
        }
    }
    return output
}

private func lodRead(_ compositor: Compositor, _ document: Document, _ target: CanvasTarget,
                     dirty: IntRect? = nil) throws -> PixelBuffer {
    let texture = try compositor.renderForDisplay(document, dirty: dirty, target: target)
    return try readPrivateDrawable(texture, compositor: compositor)
}

@Test func lodOddCanvasEdgeAndPublishedOverviewKeepOpacity() throws {
    let size = IntSize(width: 1025, height: 513)
    let red = RGBA(r: 1, g: 0, b: 0)
    let paint = Layer.pixels("Red", buffer: PixelBuffer(width: size.width, height: size.height, fill: red), format: .rgba8)
    var document = Document(size: size, layers: [paint])
    let context = try MetalContext()
    let compositor = Compositor(context: context)
    let target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: 4))
    let redImage = try lodRead(compositor, document, target)
    #expect(redImage.color(redImage.width - 1, redImage.height - 1) == red)
    let saved = try #require(context.displayOverview.cached(for: document))
    let state = DisplayOverview.State(mode: document.colorMode, format: document.pixelFormat,
        layers: DisplayLayerState.stack(RenderLayer.plan(document), light: document.globalLight))
    #expect(state.mayMatch(document))
    var faded = document
    faded.updateLayer(paint.id) { $0.opacity = 0.5 }
    #expect(state.mayMatch(faded))
    #expect(context.displayOverview.cached(for: faded) == nil)
    let preview = try compositor.displayPreview(document, maxDimension: 512)
    #expect(preview.pixels.color(preview.pixels.width - 1, preview.pixels.height - 1) == red)
    #expect(preview.histogram.red[255] == preview.pixels.width * preview.pixels.height)

    document.updateLayer(paint.id) { layer in
        layer.withRaster { raster in
            raster.write(PixelBuffer(width: 1, height: 1, fill: .black),
                         atDocument: IntPoint(x: size.width - 1, y: size.height - 1))
        }
    }
    #expect(!state.mayMatch(document))
    #expect(context.displayOverview.cached(for: document) == nil)
    var unselected = document
    unselected.activeLayerID = nil
    #expect(state.mayMatch(unselected))
    #expect(context.displayOverview.cached(for: unselected) == nil)
    let updated = try lodRead(compositor, document, target)
    #expect(updated.color(updated.width - 1, updated.height - 1) == .black)
    let latest = try #require(context.displayOverview.cached(for: document))
    #expect(latest.texture !== saved.texture)
}

@Test func thePublishedOverviewIsForOneModeAndDepth() throws {
    let size = IntSize(width: 1025, height: 513)
    let gray = Layer.pixels("Gray", buffer: PixelBuffer(width: size.width, height: size.height, fill: RGBA(white: 0.5)), format: .rgba8)
    let document = Document(size: size, layers: [gray])
    let context = try MetalContext()
    let target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: 4))
    _ = try lodRead(Compositor(context: context), document, target)
    #expect(context.displayOverview.cached(for: document) != nil)
    var other = document
    other.colorMode = .grayscale
    #expect(context.displayOverview.cached(for: other) == nil)
    other = document
    other.pixelFormat = .rgba16f
    #expect(context.displayOverview.cached(for: other) == nil)
}

@Test(arguments: [PixelFormat.rgba8, .rgba16f])
func progressiveViewportConvergesAfterPanAndPaint(format: PixelFormat) throws {
    let size = IntSize(width: 1537, height: 1025)
    var pixels = PixelBuffer(size: size)
    for y in 0..<size.height {
        for x in 0..<size.width {
            pixels.setPixel(x, y, SIMD4(Float(x % 17) / 34, Float(y % 19) / 38, 0.125, 0.5))
        }
    }
    let paint = Layer.pixels("Pattern", buffer: pixels, format: format)
    var box = Layer.pixels("Box", buffer: PixelBuffer(width: 330, height: 220, fill: RGBA(white: 0.2)),
                           at: IntPoint(x: 745, y: 407), format: format)
    var stroke = StrokeEffect()
    stroke.size = 9
    box.style = LayerStyle()
    box.style?.stroke = stroke
    var group = Layer.group("Masked", children: [box])
    group.mask = LayerMask(size: IntSize(width: 800, height: 600), fill: 192, origin: IntPoint(x: 475, y: 250))
    let invert = Layer(name: "Invert", content: .adjustment(.invert))
    let background = lodColor("Background", RGBA(white: 0.4))
    var document = Document(size: size, pixelFormat: format, layers: [background, group, invert, paint])
    let context = try MetalContext()
    let compositor = Compositor(context: context)
    let view = CGSize(width: 800, height: 600)
    let fit = Viewport.fit(size, in: view)
    try compositor.renderViewportFrame(document, viewport: fit, viewSize: view, backingScale: 1, dirty: nil)
    #expect(compositor.benchmarkFrameIsFinal)

    var zoom = Viewport(zoom: 1, center: CGPoint(x: 800, y: 525))
    try compositor.renderViewportFrame(document, viewport: zoom, viewSize: view, backingScale: 1, dirty: .zero)
    #expect(!compositor.benchmarkFrameIsFinal)

    zoom.center.x += 150
    let dab = IntRect(x: 935, y: 520, width: 1, height: 1)
    document.updateLayer(paint.id) { layer in
        layer.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: .white), atDocument: dab.origin) }
    }
    try compositor.renderViewportFrame(document, viewport: zoom, viewSize: view, backingScale: 1, dirty: dab)
    #expect(!compositor.benchmarkFrameIsFinal)
    let drawable = try #require(compositor.benchmarkDrawable)
    let onScreen = zoom.documentToView(CGPoint(x: 935.5, y: 520.5), viewSize: view).intPoint
    let live = try readPrivateDrawable(drawable, compositor: compositor)
    #expect(live.pixel(onScreen.x, onScreen.y) == SIMD4(1, 1, 1, 1))

    let frames = try compositor.renderViewportFramesUntilRefined(document, viewport: zoom, viewSize: view,
                                                                 backingScale: 1, dirty: .zero)
    #expect(frames > 1)
    #expect(compositor.benchmarkFrameIsFinal)

    let target = CanvasTarget.covering(document.bounds, viewport: zoom, viewSize: view, drawableSize: view)
    let exact = try #require(try CanvasPreparation(compositor: Compositor(context: context))
        .prepare(document, dirty: nil, selection: nil, pixelFormat: .rgba16Float, target: target))
    let command = try compositor.context.makeFrameCommand(label: "Chroma offscreen test")
    let pass = MTLRenderPassDescriptor()
    let output = try context.makeTexture(width: Int(view.width), height: Int(view.height), usage: .renderTarget)
    pass.colorAttachments[0].texture = output
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    try #require(encodeCanvasFrame(exact, into: pass, command: command, viewport: zoom, viewSize: view,
                                  drawableSize: IntSize(width: Int(view.width), height: Int(view.height)),
                                  pasteboard: RGBA(white: 0.16).premultiplied, displaysGrid: true))
    try command.complete()
    let actual = try readPrivateDrawable(drawable, compositor: compositor)
    #expect(actual == context.readback(output))
}

func readPrivateDrawable(_ texture: any MTLTexture, compositor: Compositor) throws -> PixelBuffer {
    let output = try compositor.context.makeTexture(width: texture.width, height: texture.height)
    let command = try compositor.context.makeFrameCommand(label: "Chroma offscreen test")
    let blit = try #require(command.makeBlitCommandEncoder())
    blit.copy(from: texture, origin: .init(), size: .init(width: texture.width, height: texture.height, depth: 1),
              to: output, origin: .init())
    blit.endEncoding()
    try command.complete()
    return compositor.context.readback(output)
}

@Test func styledFitContinuesRefiningWithAnEmptyDirtyHint() throws {
    let size = IntSize(width: 3000, height: 2200)
    var styled = Layer.pixels("Swatch", buffer: PixelBuffer(width: 24, height: 16, fill: .black))
    var stroke = StrokeEffect()
    stroke.size = 8
    styled.style = LayerStyle()
    styled.style?.stroke = stroke
    var document = Document(size: size, layers: [lodColor("Paper", .white), styled])
    let view = CGSize(width: 1024, height: 768)
    let fit = Viewport.fit(size, in: view)
    let compositor = Compositor(context: try MetalContext())
    try compositor.renderViewportFrame(document, viewport: fit, viewSize: view, dirty: nil)
    #expect(!compositor.benchmarkFrameIsFinal)
    let coarse = try #require(compositor.settledViewportTarget(for: document.bounds))
    let dab = IntRect(x: 4, y: 4, width: 16, height: 12)
    let red = RGBA(r: 1, g: 0, b: 0)
    document.updateLayer(styled.id) { layer in
        layer.withRaster { $0.write(PixelBuffer(width: dab.width, height: dab.height, fill: red), atDocument: dab.origin) }
    }
    try compositor.renderViewportFrame(document, viewport: fit, viewSize: view, dirty: dab)
    #expect(compositor.settledViewportTarget(for: document.bounds) == coarse)
    #expect(!compositor.benchmarkFrameIsFinal)
    let drawable = try #require(compositor.benchmarkDrawable)
    let center = fit.documentToView(CGPoint(x: 12, y: 10), viewSize: view)
    let live = try readPrivateDrawable(drawable, compositor: compositor)
    #expect(live.pixel(Int(center.x * 2), Int(center.y * 2)) == red.premultiplied)

    let frames = try compositor.renderViewportFramesUntilRefined(document, viewport: fit, viewSize: view,
                                                                 dirty: .zero, maxFrames: 64)
    #expect(frames > 1 && frames < 64)
    #expect(compositor.benchmarkFrameIsFinal)
}

@Test(arguments: frameBackends)
func exact16AssociatesEachSampleBeforeReducingAcrossTileSeams(backend: String) throws {
    let context = try MetalContext(frameBackend: backend)
    let compositor = Compositor(context: context)
    let size = IntSize(width: 264, height: 8)
    let localOrigin = IntPoint(x: 1, y: 0)
    let transparent = SIMD4<UInt16>(65535, 0, 0, 0)
    let opaque = SIMD4<UInt16>(0, 24577, 65535, 65535)
    let faint = SIMD4<UInt16>(0, 0, 65535, 2)
    var surface = TiledSurface(format: .rgba16u)
    for (x, color) in [(255, transparent), (256, opaque), (257, faint)] {
        let bank = x / Tile.size
        _ = surface.editTileBytes(at: TileCoord(x: bank, y: 0)) { raw in
            let words = raw.assumingMemoryBound(to: SIMD4<UInt16>.self)
            for y in 0..<size.height { words[y * Tile.size + x % Tile.size] = color }
            return true
        }
    }
    let raster = RasterContent(surface: surface, offset: localOrigin)
    let layer = Layer(name: "Exact", content: .pixels(raster))
    let document = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
    for factor in [1, 2, 8] {
        let target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: factor))
        let output = try lodRead(compositor, document, target)
        for x in 0..<output.width {
            let span = (x * factor)..<min((x + 1) * factor, size.width)
            var reference = SIMD4<Float>.zero
            for sourceX in span {
                let color = switch sourceX {
                case 256: transparent
                case 257: opaque
                case 258: faint
                default: SIMD4<UInt16>.zero
                }
                let normalized = SIMD4<Float>(color) / 65535
                reference += normalized * SIMD4(normalized.w, normalized.w, normalized.w, 1)
            }
            let expected = reference / Float(span.count)
            let rendered = output.pixel(x, 0)
            #expect(rendered.x == 0, "Hidden saturated red must contribute no energy.")
            for component in 0..<4 { #expect(abs(rendered[component] - expected[component]) < 0.00025) }
        }
    }

    let source = try #require(surface.tiles[TileCoord(x: 1, y: 0)])
    let fallback = try context.layerTextures.makeTexture(for: source, context: context, aliasStorage: false)
    #expect(fallback.pixelFormat == .rgba16Unorm && fallback.buffer == nil)
    var observed = Array(repeating: SIMD4<UInt16>.zero, count: 2)
    observed.withUnsafeMutableBytes {
        fallback.getBytes($0.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0)
    }
    #expect(observed == [opaque, faint])
}
