import ChromaCore
import Metal
import Testing
@testable import ChromaRender

@Test func incrementalTileAndMaskEditsMatchFullRenderAndMipmaps() throws {
    let size = IntSize(width: 521, height: 269)
    let base = Layer(name: "Base", content: .solidColor(RGBA(white: 0.43, a: 0.75)))
    let initial = PixelBuffer(width: 300, height: 120, fill: RGBA(r: 0.25, g: 0.81, b: 0.23, a: 0.62))
    var paint = Layer.pixels("Paint", buffer: initial, at: IntPoint(x: -13, y: 23))
    paint.mask = LayerMask(size: IntSize(width: 30, height: 20), fill: 255, origin: IntPoint(x: 254, y: 33))
    var document = Document(size: size, layers: [base, paint])
    let compositor = Compositor()
    let oldTexture = try compositor.renderForDisplay(document, dirty: nil)

    func compareToFull(_ hint: IntRect? = nil) throws {
        let update = try compositor.renderForDisplay(document, dirty: hint)
        let full = Compositor()
        let expected = try full.renderForDisplay(document, dirty: nil)
        _ = full.flatten(document)
        _ = compositor.flatten(document)
        #expect(oldTexture === update)
        for level in 0..<update.mipmapLevelCount {
            let lhs = try #require(update.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2D,
                                                          levels: level..<(level + 1), slices: 0..<1))
            let rhs = try #require(expected.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2D,
                                                            levels: level..<(level + 1), slices: 0..<1))
            #expect(compositor.context.readback(lhs) == full.context.readback(rhs), "Mip level \(level)")
        }
    }

    // No hint: a changed tile identifies the affected region even with a negative raster offset.
    let point = IntPoint(x: 271, y: 41)
    document.updateLayer(paint.id) {
        $0.withRaster { $0.write(PixelBuffer(width: 1, height: 1, fill: .white), atDocument: point) }
    }
    try compareToFull()
    expectPixel(compositor.flatten(document).pixel(point.x, point.y), RGBA.white.premultiplied)

    document.updateLayer(paint.id) {
        $0.mask?.buffer[point.x - 254, point.y - 33] = 0
        $0.mask?.touch()
    }
    try compareToFull(IntRect(x: 0, y: 0, width: 1, height: 1))
    expectPixel(compositor.flatten(document).pixel(point.x, point.y), RGBA(white: 0.43, a: 0.75).premultiplied)

    document.updateLayer(paint.id) { $0.withRaster { $0.surface.setTile(nil, at: TileCoord(x: 1, y: 0)) } }
    try compareToFull()
    document.updateLayer(paint.id) { $0.withRaster { $0.offset = IntPoint(x: 400, y: -42) } }
    try compareToFull()
    document.removeLayer(paint.id)
    try compareToFull()
}

@Test func maskExpansionInvalidatesOldLocalCrops() throws {
    let size = IntSize(width: 1536, height: 512)
    var layer = Layer(name: "White", content: .solidColor(.white))
    var mask = LayerMask(size: IntSize(width: 512, height: 512), origin: IntPoint(x: 512, y: 0))
    mask.buffer[12, 18] = 0
    mask.touch()
    layer.mask = mask
    var document = Document(size: size, layers: [layer])
    let target = CanvasTarget(rect: document.bounds, grid: .full)
    let compositor = Compositor()
    let initial = try compositor.renderForDisplay(document, dirty: nil, target: target)
    let before = try readPrivateDrawable(initial, compositor: compositor)
    #expect(before.pixel(524, 18).w == 0)

    // The first and second chunks now both have stored coverage, with (0, 0) in the first.
    let dab = IntRect(x: 1500, y: 12, width: 1, height: 1)
    _ = mask.containPaintArea(dab, canvas: document.bounds)
    mask.buffer[dab.x, dab.y] = 0
    mask.touch(paintRect: dab)
    document.updateLayer(layer.id) { $0.mask = mask }
    let texture = try compositor.renderForDisplay(document, dirty: document.bounds, target: target)
    let after = try readPrivateDrawable(texture, compositor: compositor)
    #expect(after.pixel(12, 18).w == 1)
    #expect(after.pixel(524, 18).w == 0)
    #expect(after.pixel(dab.x, dab.y).w == 0)
    let matches = after == Compositor().flatten(document)
    #expect(matches)
}

@Test func failedCanvasPreparationKeepsTheFrameAndRetriesOnce() throws {
    let compositor = Compositor()
    let worker = CanvasPreparation(compositor: compositor)
    let document = Document(size: IntSize(width: 32, height: 32))
    let oversized = CanvasTarget(rect: IntRect(x: 0, y: 0, width: 16_385, height: 1), grid: .full)
    func prepare(_ doc: Document?, target: CanvasTarget? = nil) -> Result<CanvasFrame?, any Error> {
        Result { try worker.prepare(doc, dirty: nil, selection: nil, pixelFormat: .rgba16Float, target: target) }
    }
    var canvas = PreparedCanvas()
    let installed = canvas.accept(prepare(document))
    try #require(installed)
    let original = try #require(canvas.frame)
    let failed = prepare(document, target: oversized)
    let replaced = canvas.accept(failed)
    #expect(!replaced)
    #expect(canvas.frame?.image === original.image)
    #expect(canvas.retry)
    let replacedAgain = canvas.accept(failed)
    #expect(!replacedAgain)
    #expect(canvas.frame?.image === original.image)
    #expect(!canvas.retry)
    let recovered = canvas.accept(prepare(document))
    try #require(recovered)
    let image = try #require(canvas.frame?.image)
    #expect(try readPrivateDrawable(image, compositor: compositor) == Compositor().flatten(document))
    let cleared = canvas.accept(prepare(nil))
    #expect(cleared)
    #expect(canvas.frame == nil)
}

@Test func aCoarseFrameDoesNotRenewTheRetryForFailedRefinement() throws {
    let compositor = Compositor()
    let worker = CanvasPreparation(compositor: compositor)
    let document = Document(size: IntSize(width: 8000, height: 8000))
    let target = CanvasTarget(rect: IntRect(x: 0, y: 0, width: 3072, height: 2048), grid: DisplayGrid(factor: 2))
    var canvas = PreparedCanvas()
    for attempt in 0..<2 {
        let frame = try worker.prepare(document, dirty: document.bounds, selection: nil,
                                       pixelFormat: .rgba16Float, target: target, viewport: Viewport())
        let coarse = try #require(frame)
        try #require(!coarse.isFinal)
        let installed = canvas.accept(.success(coarse))
        try #require(installed)
        // A failed fine allocation drops the viewport cache, so the next attempt starts coarse again.
        compositor.purgeCaches()
        let replaced = canvas.accept(.failure(RenderError.textureAllocation(target.size)))
        #expect(!replaced)
        #expect(canvas.frame?.image === coarse.image)
        #expect(canvas.retry == (attempt == 0))
    }
}

@Test func newCanvasInputGetsItsOwnRetry() {
    let failed: Result<CanvasFrame?, any Error> = .failure(RenderError.commandFailure(nil))
    var canvas = PreparedCanvas()
    _ = canvas.accept(failed)
    #expect(canvas.retry)
    // New input between attempts supersedes the old retry.
    canvas.resetRetry()
    _ = canvas.accept(failed)
    #expect(canvas.retry)
    // A change during preparation queues a fresh request, so this failure needs no retry.
    _ = canvas.accept(failed, pending: true)
    #expect(!canvas.retry)
    _ = canvas.accept(failed)
    #expect(canvas.retry)
    _ = canvas.accept(.success(nil))
    #expect(!canvas.retry)
}

@Test func canvasDimensionLimitHasAClearError() throws {
    let layer = Layer(name: "Solid", content: .solidColor(.white))
    let maxCanvas = Document(size: IntSize(width: 16_384, height: 1), layers: [layer])
    let composer = Compositor()
    let pixels = composer.flatten(maxCanvas)
    try #require(pixels.size == maxCanvas.size)
    expectPixel(pixels.pixel(16_383, 0), RGBA.white.premultiplied)
    let tooWide = Document(size: IntSize(width: 16_385, height: 1), layers: [layer])
    #expect(throws: RenderError.self) { try composer.render(tooWide) }
}
