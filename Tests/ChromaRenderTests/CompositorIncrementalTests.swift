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
