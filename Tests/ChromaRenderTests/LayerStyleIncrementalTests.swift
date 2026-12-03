import ChromaCore
import Foundation
import Metal
import Testing
@testable import ChromaRender

@Test func layerStyleTileEditsMatchFullDisplayAndMipmaps() throws {
    let size = IntSize(width: 540, height: 280)
    var paint = Layer.pixels("Paint", buffer: PixelBuffer(width: 78, height: 54, fill: .white),
                             at: IntPoint(x: 231, y: 81))
    paint.style = combinedStyle()
    var group = Layer.group("Styled group", children: [paint])
    group.style = LayerStyle()
    group.style?.outerGlow = OuterGlowEffect()
    let backdrop = Layer(name: "Backdrop", content: .solidColor(RGBA(white: 0.5)))
    var doc = Document(size: size, layers: [backdrop, group])
    let compositor = Compositor()
    _ = try compositor.renderForDisplay(doc, dirty: nil)

    func verify(_ dirty: IntRect?) throws {
        let actual = try compositor.renderForDisplay(doc, dirty: dirty)
        let reference = Compositor()
        let expected = try reference.renderForDisplay(doc, dirty: nil)
        _ = reference.flatten(doc)
        _ = compositor.flatten(doc)
        for level in 0..<actual.mipmapLevelCount {
            let levels = level..<(level + 1)
            let lhs = try #require(actual.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2D,
                                                          levels: levels, slices: 0..<1))
            let rhs = try #require(expected.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2D,
                                                            levels: levels, slices: 0..<1))
            #expect(compositor.context.readback(lhs) == reference.context.readback(rhs), "Mip \(level)")
        }
    }

    let point = IntPoint(x: 254, y: 78)
    doc.updateLayer(paint.id) {
        $0.withRaster { $0.write(PixelBuffer(width: 4, height: 4, fill: .black), atDocument: point) }
    }
    try verify(IntRect(origin: point, size: IntSize(width: 4, height: 4)))

    doc.updateLayer(paint.id) { $0.withRaster { $0.surface.setTile(nil, at: TileCoord(x: 0, y: -1)) } }
    try verify(nil)
    doc.updateLayer(paint.id) { $0.style?.dropShadow?.spread = 0.5 }
    try verify(nil)
    doc.globalLight.angle = 20
    try verify(nil)
}

@Test func layerStyleOffCanvasPixelsStillCastOntoCanvas() {
    let square = PixelBuffer(width: 3, height: 3, fill: .white)
    var layer = Layer.pixels("Outside")
    layer.withRaster { $0.write(square, atDocument: IntPoint(x: -8, y: 8)) }
    layer.fillOpacity = 0
    var shadow = DropShadowEffect()
    shadow.useGlobalLight = false
    shadow.angle = 180
    shadow.distance = 8
    shadow.size = 0
    shadow.opacity = 1
    layer.style = LayerStyle()
    layer.style?.dropShadow = shadow
    var doc = Document(size: IntSize(width: 12, height: 12), layers: [layer])
    let compositor = Compositor()
    expectPixel(compositor.flatten(doc).pixel(0, 8), RGBA.black.premultiplied)
    doc.updateLayer(layer.id) { $0.withRaster { $0.surface.setTile(nil, at: TileCoord(x: -1, y: 0)) } }
    expectPixel(compositor.flatten(doc).pixel(0, 8), .zero)
}

@Test func layerStyleTimesFourKOneTileEdit() throws {
    let size = IntSize(width: 4_000, height: 3_000)
    let pixels = PixelBuffer(width: size.width, height: size.height, fill: RGBA(white: 0.5))
    var paint = Layer.pixels("4K paint", buffer: pixels, at: IntPoint(x: 32, y: 32))
    paint.style = combinedStyle()
    let backdrop = Layer(name: "Backdrop", content: .solidColor(RGBA(white: 0.8)))
    var doc = Document(size: size, layers: [backdrop, paint])
    let compositor = Compositor()
    let chip = compositor.context.device.name

    func measure(_ dirty: IntRect?) throws -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        _ = try compositor.renderForDisplay(doc, dirty: dirty)
        let end = try #require(compositor.context.queue.makeCommandBuffer())
        end.commit()
        end.waitUntilCompleted()
        try #require(end.status == .completed)
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    let full = try measure(nil)
    let dirty = IntRect(x: 32, y: 1024, width: 16, height: 16)
    var samples: [Double] = []
    for sample in 0..<7 {
        let pixel = PixelBuffer(width: 1, height: 1, fill: sample.isMultiple(of: 2) ? .clear : .white)
        doc.updateLayer(paint.id) { $0.withRaster { $0.write(pixel, atDocument: dirty.origin) } }
        samples.append(try measure(dirty))
    }
    samples.sort()
    print(String(format: "%@ styled 4000 × 3000: full %.1f ms, one tile %.2f ms median (%.2f–%.2f ms)",
                 chip, full, samples[3], samples[0], samples[6]))
}

private func combinedStyle() -> LayerStyle {
    var style = LayerStyle()
    style.dropShadow = DropShadowEffect()
    style.dropShadow?.size = 30
    style.stroke = StrokeEffect()
    style.bevelEmboss = BevelEmbossEffect()
    return style
}
