import ChromaCore
import CoreGraphics
import Foundation
import Metal
import Testing
@testable import ChromaRender

/// Skipped (not passed) on GPUs without the Metal 4 family.
private let metal4Available = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true

@Test(.enabled(if: metal4Available), arguments: PixelFormat.allCases)
func metal4ViewportMatchesLegacyBytes(format: PixelFormat) throws {
    let modern = try MetalContext(frameBackend: "metal4")
    try #require(modern.metal4Frames != nil)
    let legacy = try MetalContext(frameBackend: "legacy")
    let renderers = [Compositor(context: legacy), Compositor(context: modern)]
    let size = IntSize(width: 1537, height: 1025)
    let view = CGSize(width: 400, height: 280)
    let background = Layer(name: "Paper", content: .solidColor(RGBA(r: 0.4, g: 0.5, b: 0.6)))
    var pixels = PixelBuffer(width: 599, height: 411, fill: RGBA(r: 0.8, g: 0.3, b: 0.2, a: 0.85))
    pixels.setPixel(8, 4, .zero)
    var paint = Layer.pixels("Paint", buffer: pixels, at: IntPoint(x: 415, y: 321), format: format)
    var shadow = DropShadowEffect()
    shadow.distance = 16
    shadow.size = 18
    paint.style = LayerStyle()
    paint.style?.dropShadow = shadow
    var clip = Layer(name: "Clip", content: .solidColor(RGBA(r: 0.2, g: 0.7, b: 1, a: 0.6)))
    clip.isClippingMask = true
    clip.blendMode = .screen
    var group = Layer.group("Group", children: [paint, clip])
    group.mask = LayerMask(size: IntSize(width: 723, height: 610), fill: 192, origin: IntPoint(x: 350, y: 280))
    var adjust = Layer(name: "Hue", content: .adjustment(.hueSaturation(HueSaturationParams())))
    adjust.mask = LayerMask(size: size, fill: 160)
    var document = Document(size: size, pixelFormat: format, layers: [background, group, adjust])
    document.selection = Selection(rect: IntRect(x: 600, y: 350, width: 103, height: 87), canvas: size)

    func compare(_ viewport: Viewport, dirty: IntRect?) throws {
        let frames = try renderers.map { renderer in
            _ = try renderer.renderViewportFramesUntilRefined(document, viewport: viewport, viewSize: view, dirty: dirty)
            try #require(renderer.benchmarkFrameIsFinal)
            return try frameBytes(#require(renderer.benchmarkDrawable), context: renderer.context, bytesPerPixel: 8)
        }
        #expect(frames[0] == frames[1], "Canvas attachments differ")
        let overlays = try renderers.map { renderer in
            try frameBytes(#require(renderer.benchmarkAntsDrawable), context: renderer.context, bytesPerPixel: 4)
        }
        #expect(overlays[0] == overlays[1], "Selection attachments differ")
    }

    let fit = Viewport.fit(size, in: view)
    try compare(fit, dirty: nil)
    var zoom = Viewport(zoom: 1, center: CGPoint(x: 750, y: 500))
    try compare(zoom, dirty: .zero)
    zoom.center.x += 137
    try compare(zoom, dirty: .zero)
    document.updateLayer(group.id) { $0.opacity = 0.63 }
    var hue = HueSaturationParams()
    hue.hue = 31
    hue[.reds].hue = -53
    hue[.reds].saturation = 15
    hue[.reds].lightness = 10
    document.updateLayer(adjust.id) { $0.content = .adjustment(.hueSaturation(hue)) }
    try compare(zoom, dirty: nil)
    let dab = IntRect(x: 701, y: 483, width: 8, height: 12)
    document.updateLayer(paint.id) { layer in
        layer.withRaster { $0.write(PixelBuffer(width: dab.width, height: dab.height, fill: .white), atDocument: dab.origin) }
    }
    try compare(zoom, dirty: dab)
    try compare(fit, dirty: .zero)

    let panels = try renderers.map { try $0.displayPreview(document, maxDimension: 224) }
    let preview = panels.map { $0.pixels.data.withUnsafeBytes { Data($0) } }
    #expect(preview[0] == preview[1], "Panel overview differs")
    #expect(panels[0].histogram.red == panels[1].histogram.red)
    #expect(panels[0].histogram.green == panels[1].histogram.green)
    #expect(panels[0].histogram.blue == panels[1].histogram.blue)
    #expect(panels[0].histogram.luminosity == panels[1].histogram.luminosity)
}

@Test(.enabled(if: metal4Available), arguments: PixelFormat.allCases)
func metal4CoarseViewportMatchesLegacyThroughRefinement(format: PixelFormat) throws {
    let size = IntSize(width: 4200, height: 2000)
    let view = CGSize(width: 920, height: 520)
    let fit = Viewport.fit(size, in: view)
    let background = Layer(name: "Paper", content: .solidColor(.white))
    var pixels = PixelBuffer(width: 433, height: 327, fill: RGBA(r: 0.3, g: 0.6, b: 0.8, a: 0.9))
    pixels.setPixel(80, 82, .zero)
    let paint = Layer.pixels("Paint", buffer: pixels, at: IntPoint(x: 1721, y: 801), format: format)
    var document = Document(size: size, pixelFormat: format, layers: [background, paint])
    document.selection = Selection(rect: IntRect(x: 80, y: 100, width: 3800, height: 1450), canvas: size)

    let frames = try ["legacy", "metal4"].map { backend in
        let context = try MetalContext(frameBackend: backend)
        let compositor = Compositor(context: context)
        try compositor.renderViewportFrame(document, viewport: fit, viewSize: view, dirty: nil)
        #expect(!compositor.benchmarkFrameIsFinal)
        let first = try frameBytes(#require(compositor.benchmarkDrawable), context: context, bytesPerPixel: 8)
        let outline = try frameBytes(#require(compositor.benchmarkAntsDrawable), context: context, bytesPerPixel: 4)
        _ = try compositor.renderViewportFramesUntilRefined(document, viewport: fit, viewSize: view, dirty: .zero)
        #expect(compositor.benchmarkFrameIsFinal)
        let final = try frameBytes(#require(compositor.benchmarkDrawable), context: context, bytesPerPixel: 8)
        return [first, outline, final]
    }
    #expect(frames[0] == frames[1])
}

private func frameBytes(_ texture: any MTLTexture, context: MetalContext, bytesPerPixel: Int) throws -> Data {
    let size = IntSize(width: texture.width, height: texture.height)
    let destination = try context.makeTexture(width: size.width, height: size.height, format: texture.pixelFormat)
    let command = try context.makeFrameCommand(label: "Chroma parity readback")
    try ViewportComposite.copy(IntRect(size: size), from: CompositePlane(texture: texture, origin: .zero),
                               to: CompositePlane(texture: destination, origin: .zero), command: command)
    try command.complete()
    let row = size.width * bytesPerPixel
    var result = Data(count: row * size.height)
    result.withUnsafeMutableBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        destination.getBytes(base, bytesPerRow: row, from: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0)
    }
    return result
}

@Test(.enabled(if: metal4Available)) func queueResidencyRetainsAnEvictedTextureThroughSubmission() throws {
    let context = try MetalContext(frameBackend: "metal4")
    let residency = try #require(context.metal4Frames?.persistentResidency)
    let size = IntSize(width: 32, height: 32)
    let texture = try context.makeCompositeTexture(size, storage: .private)
    var cached: Metal4Residency.Lease? = residency.register(texture)
    _ = residency.commitChanges()
    #expect(residency.set.containsAllocation(texture))

    // The slot takes the cache's lease before the cache entry is evicted.
    let id = ObjectIdentifier(texture)
    var inFlight: [Metal4Residency.Lease] = []
    var transient: [any MTLAllocation] = []
    residency.resolve([id: texture], leases: &inFlight, transient: &transient)
    try #require(cached != nil)
    cached = nil
    _ = residency.commitChanges()
    #expect(transient.isEmpty)
    #expect(residency.set.containsAllocation(texture))

    inFlight.removeAll()
    _ = residency.commitChanges()
    #expect(!residency.set.containsAllocation(texture))
    residency.resolve([id: texture], leases: &inFlight, transient: &transient)
    #expect(inFlight.isEmpty)
    #expect(transient.count == 1)
}

@Test(.enabled(if: metal4Available)) func layerCachePurgeDropsResidencyBeforeTheCallerDrainsItsAutoreleasePool() throws {
    let context = try MetalContext(frameBackend: "metal4")
    let residency = try #require(context.metal4Frames?.persistentResidency)
    let tile = Tile(format: .rgba8)

    func useCachedTile() throws -> any MTLResource {
        _ = try context.layerTextures.binding(for: tile, context: context)
        let binding = try context.layerTextures.binding(for: tile, context: context)
        let lease = try #require(binding.residency)
        var inFlight: [Metal4Residency.Lease] = []
        var transient: [any MTLAllocation] = []
        residency.resolve([:], pinned: [lease], leases: &inFlight, transient: &transient)
        _ = residency.commitChanges()
        return Metal4Residency.backing(of: binding.texture)
    }

    try autoreleasepool {
        let backing = try useCachedTile()
        #expect(residency.set.containsAllocation(backing))
        context.layerTextures.removeAll()
        _ = residency.commitChanges()
        #expect(!residency.set.containsAllocation(backing))
    }
}

@Test(.enabled(if: metal4Available)) func displayHeapRetiresAfterTheLastTextureAndSubmissionComplete() throws {
    let context = try MetalContext(frameBackend: "metal4")
    let pool = try #require(context.metal4Frames?.displayHeaps)
    let residency = try #require(context.metal4Frames?.persistentResidency)
    let size = IntSize(width: 32, height: 32)
    let heap = try autoreleasepool {
        let texture = try context.makeCompositeTexture(size, storage: .private, forDisplay: true)
        let heap = try #require(texture.heap)
        let target = try context.makeCompositeTexture(size, storage: .private)
        let command = try context.makeFrameCommand(label: "Heap residency check")
        try ViewportComposite.copy(IntRect(size: size), from: CompositePlane(texture: texture, origin: .zero),
                                   to: CompositePlane(texture: target, origin: .zero), command: command)
        try command.complete()
        #expect(residency.set.containsAllocation(heap))
        #expect(!residency.set.containsAllocation(texture))
        pool.purgeUnused()
        #expect(residency.set.containsAllocation(heap))
        return heap
    }
    pool.purgeUnused()
    #expect(!residency.set.containsAllocation(heap))
}

@Test(.enabled(if: metal4Available))
func gradientFillViewportMatchesBothBackendsThroughPanAndEdits() throws {
    let size = IntSize(width: 2301, height: 1249)
    let view = CGSize(width: 425, height: 270)
    let fill = GradientFill(gradient: .twoColor(.clear, RGBA(r: 2.713, g: 0.37, b: 0.29)), style: .radial,
                            angle: 22, scale: 0.8, dither: true, offset: SIMD2(0.08, -0.0925))
    var gradient = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    gradient.mask = LayerMask(size: IntSize(width: 1500, height: 970), fill: 167, origin: IntPoint(x: 290, y: 141))
    gradient.mask?.defaultValue = 0
    let paint = Layer.pixels("Paint", format: .rgba32f)
    var doc = Document(size: size, pixelFormat: .rgba32f, layers: [gradient, paint])
    doc.activeLayerID = paint.id
    let renderers = try ["legacy", "metal4"].map { Compositor(context: try MetalContext(frameBackend: $0)) }
    try #require(renderers[1].context.metal4Frames != nil)
    @discardableResult
    func compare(_ vp: Viewport, dirty: IntRect?) throws -> Data {
        let data = try renderers.map { renderer in
            _ = try renderer.renderViewportFramesUntilRefined(doc, viewport: vp, viewSize: view, dirty: dirty)
            try #require(renderer.benchmarkFrameIsFinal)
            return try frameBytes(#require(renderer.benchmarkDrawable), context: renderer.context, bytesPerPixel: 8)
        }
        #expect(data[0] == data[1])
        return data[0]
    }
    let fit = Viewport.fit(size, in: view)
    try compare(fit, dirty: nil)
    var zoom = Viewport(zoom: 1, center: CGPoint(x: 1291, y: 650))
    try compare(zoom, dirty: .zero)
    zoom.center.x += 89
    let panned = try compare(zoom, dirty: .zero)
    let dab = IntRect(x: 1367, y: 654, width: 12, height: 8)
    doc.updateLayer(paint.id) { layer in
        layer.withPixels { $0.surface.fill(premultiplied: RGBA.white.premultiplied, in: dab) }
    }
    let painted = try compare(zoom, dirty: dab)
    #expect(panned != painted)
    var changed = fill
    changed.offset.x += 0.13
    doc.updateLayer(gradient.id) { $0.content = .gradientFill(changed) }
    let edited = try compare(zoom, dirty: dab)
    #expect(painted != edited)
    let fresh = Compositor(context: renderers[0].context)
    _ = try fresh.renderViewportFramesUntilRefined(doc, viewport: zoom, viewSize: view, dirty: nil)
    #expect(edited == (try frameBytes(#require(fresh.benchmarkDrawable), context: fresh.context, bytesPerPixel: 8)))
}
