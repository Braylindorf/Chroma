import ChromaCore
import Foundation
import simd
import Testing
@testable import ChromaRender

private func canvas(_ document: Document) throws -> PixelBuffer {
    let compositor = Compositor()
    let target = CanvasTarget(rect: document.bounds, grid: .full)
    let texture = try compositor.renderForDisplay(document, dirty: nil, target: target)
    return try readPrivateDrawable(texture, compositor: compositor)
}

@Test(arguments: [(ColorMode.rgb, PixelFormat.rgba8, false), (.rgb, .rgba16u, false), (.rgb, .rgba32f, false),
                  (.grayscale, .rgba16u, false), (.lab, .rgba16u, false), (.rgb, .rgba8, true)])
func layerStyleShadowKeepsStrokeAtEllipseEdge(configuration: (ColorMode, PixelFormat, Bool)) throws {
    let (mode, format, wordMask) = configuration
    var document = Document(size: IntSize(width: 260, height: 220), pixelFormat: format)
    document.convertColorMode(to: mode, depth: format.bitDepth)
    try #require(document.colorMode == mode && document.pixelFormat == format)
    let shape = ShapeContent(kind: .ellipse, rect: CGRect(x: 110, y: 90, width: 40, height: 40), fill: RGBA(white: 0.5))
    let raster = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: format)
    var layer = Layer(name: "Ellipse", content: .shape(shape, rendered: raster))
    if wordMask {
        layer.mask = LayerMask(size: document.size)
        layer.mask?.promoteTo16Bit()
    }
    layer.style = LayerStyle()
    layer.style?.dropShadow = DropShadowEffect()
    layer.style?.stroke = StrokeEffect()
    document.layers.append(layer)

    let display = try canvas(document)
    expectPixel(display.pixel(108, 110), RGBA.black.premultiplied)
    let shadow = display.pixel(130, 134).x
    #expect(shadow > 0.5 && shadow < 0.99)
    expectPixel(display.pixel(250, 210), RGBA.white.premultiplied)
    expectPixel(Compositor().flatten(document).pixel(250, 210), RGBA.white.premultiplied)
    try Compositor.exportSource(for: document).withBand(containing: 210) { band in
        expectPixel(band.pixel(x: 250, y: 210), RGBA.white.premultiplied)
    }
}

@Test func layerStyleMattesPreserveDistancesAcrossDepths() throws {
    typealias Effect = (name: String, apply: (inout LayerStyle) -> Void)
    let mattes: [Effect] = [
        ("drop shadow", { $0.dropShadow = DropShadowEffect() }),
        ("outer glow", { $0.outerGlow = OuterGlowEffect() }),
        ("satin", { $0.satin = SatinEffect() }),
        ("inner glow", { $0.innerGlow = InnerGlowEffect() }),
        ("inner shadow", { $0.innerShadow = InnerShadowEffect() }),
        ("bevel", { $0.bevelEmboss = BevelEmbossEffect(); $0.bevelEmboss?.soften = 2 })
    ]
    let distances: [Effect] = [
        ("stroke", { $0.stroke = StrokeEffect() }),
        ("bevel", { $0.bevelEmboss = BevelEmbossEffect() }),
        ("spread shadow", { $0.dropShadow = DropShadowEffect(); $0.dropShadow?.spread = 0.5 }),
        ("spread glow", { $0.outerGlow = OuterGlowEffect(); $0.outerGlow?.spread = 0.5 }),
        ("choked glow", { $0.innerGlow = InnerGlowEffect(); $0.innerGlow?.choke = 0.5 }),
        ("choked shadow", { $0.innerShadow = InnerShadowEffect(); $0.innerShadow?.choke = 0.5 }),
        ("precise outer glow", { $0.outerGlow = OuterGlowEffect(); $0.outerGlow?.technique = .precise }),
        ("precise inner glow", { $0.innerGlow = InnerGlowEffect(); $0.innerGlow?.technique = .precise })
    ]
    let size = IntSize(width: 80, height: 80)
    let pixels = PixelBuffer(width: 20, height: 20, fill: RGBA(white: 0.4))
    for matte in mattes {
        for distance in distances {
            var style = LayerStyle()
            matte.apply(&style)
            distance.apply(&style)
            // A single style cannot hold two versions of the same effect.
            guard LayerStyleParameters(style, light: GlobalLight()).sliceCount == 2 else { continue }
            func document(_ format: PixelFormat) -> Document {
                var layer = Layer.pixels("Square", buffer: pixels, at: IntPoint(x: 30, y: 30), format: format)
                layer.style = style
                return Document(size: size, pixelFormat: format, layers: [layer])
            }

            // The 8-bit canvas uses a half-float matte and a Float32 distance field.
            let reference = try canvas(document(.rgba8))
            expectPixel(reference.pixel(0, 40), .zero)
            for format in [PixelFormat.rgba8, .rgba16u, .rgba32f] {
                try autoreleasepool {
                    let doc = document(format)
                    let display = format == .rgba8 ? reference : try canvas(doc)
                    let source = try Compositor.exportSource(for: doc)
                    try source.withBand(containing: 40) { band in
                        // Cross both edges, the interior and the untouched background.
                        for x in 0..<size.width {
                            let expected = reference.pixel(x, 40)
                            let actual = display.pixel(x, 40)
                            let exported = band.pixel(x: x, y: 40)
                            guard simd_reduce_max(simd_abs(actual - expected)) <= 0.004,
                                  simd_reduce_max(simd_abs(exported - expected)) <= 0.004 else {
                                let label = "\(matte.name) + \(distance.name), \(format)"
                                Issue.record("\(label) at x=\(x): canvas \(actual), export \(exported), expected \(expected)")
                                break
                            }
                        }
                    }
                }
            }
        }
    }
}

@Test func layerStyleInsetBoundaryAndChokeFollowPartialMask() {
    for alpha: UInt8 in [64, 128, 191] {
        var layer = Layer.pixels("Inset", buffer: PixelBuffer(width: 16, height: 16, fill: .white))
        var mask = LayerMask(size: IntSize(width: 16, height: 16))
        for y in 0..<16 { mask.buffer.data[y * 16] = alpha }
        layer.mask = mask
        var stroke = StrokeEffect()
        stroke.position = .inside
        stroke.size = 3
        var shadow = InnerShadowEffect()
        shadow.size = 3
        shadow.distance = 0
        shadow.choke = 1
        shadow.opacity = 1
        for inset in [false, true] {
            layer.style = LayerStyle()
            if inset { layer.style?.stroke = stroke } else { layer.style?.innerShadow = shadow }
            let doc = Document(size: IntSize(width: 16, height: 16), layers: [layer])
            let image = Compositor().flatten(doc)
            #expect(abs(image.pixel(3, 8).x * 255 - Float(alpha)) < 1)
            #expect(image.pixel(4, 8).x == 1)
        }
    }
}
