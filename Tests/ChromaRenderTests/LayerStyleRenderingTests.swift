import ChromaCore
import CoreGraphics
import Foundation
import simd
import Testing
@testable import ChromaRender

private let red = RGBA(r: 1, g: 0, b: 0)
private let green = RGBA(r: 0, g: 1, b: 0)

private func square(_ color: RGBA = .white) -> Layer {
    Layer.pixels("Square", buffer: PixelBuffer(width: 8, height: 8, fill: color), at: IntPoint(x: 8, y: 8))
}

private func document(_ layers: Layer...) -> Document {
    Document(size: IntSize(width: 24, height: 24), layers: layers)
}

@Test func layerStyleShadowOffsetGlobalLightAndKnockout() {
    var layer = Layer.pixels("One pixel", buffer: PixelBuffer(width: 1, height: 1, fill: .white),
                            at: IntPoint(x: 8, y: 8))
    layer.fillOpacity = 0
    var shadow = DropShadowEffect()
    shadow.size = 0
    shadow.distance = 4
    shadow.opacity = 1
    layer.style = LayerStyle()
    layer.style?.dropShadow = shadow

    let compositor = Compositor()
    var doc = document(layer)
    let defaultLight = compositor.flatten(doc)
    // An upper-left light at 120° casts (+2, +2√3) in y-down coordinates.
    expectPixel(defaultLight.pixel(10, 11), SIMD4(0, 0, 0, 0.536), tolerance: 0.004)
    expectPixel(defaultLight.pixel(10, 12), SIMD4(0, 0, 0, 0.464), tolerance: 0.004)
    expectPixel(defaultLight.pixel(8, 8), .zero)
    expectPixel(defaultLight.pixel(6, 5), .zero)

    doc.globalLight.angle = 0
    let rightLight = compositor.flatten(doc)
    expectPixel(rightLight.pixel(4, 8), RGBA.black.premultiplied)
    expectPixel(rightLight.pixel(10, 11), .zero)

    doc.updateLayer(layer.id) { $0.style?.dropShadow?.distance = 0 }
    expectPixel(compositor.flatten(doc).pixel(8, 8), .zero)
    doc.updateLayer(layer.id) { $0.style?.dropShadow?.layerKnocksOut = false }
    expectPixel(compositor.flatten(doc).pixel(8, 8), RGBA.black.premultiplied)
    doc.updateLayer(layer.id) {
        $0.style?.dropShadow?.useGlobalLight = false
        $0.style?.dropShadow?.angle = 180
        $0.style?.dropShadow?.distance = 2
    }
    expectPixel(compositor.flatten(doc).pixel(10, 8), RGBA.black.premultiplied)
}

@Test(arguments: StrokeAlignment.allCases)
func layerStyleStrokePositionsAndFractionalCoverage(position: StrokeAlignment) {
    var layer = square()
    layer.fillOpacity = 0
    var stroke = StrokeEffect()
    stroke.size = 3
    stroke.position = position
    stroke.color = red
    layer.style = LayerStyle()
    layer.style?.stroke = stroke
    let result = Compositor().flatten(document(layer))

    let expected: [Float]
    switch position {
    case .inside: expected = [0, 0, 0, 0, 1, 1, 1, 0]
    case .center: expected = [0, 0, 0.5, 1, 1, 0.5, 0, 0]
    case .outside: expected = [0, 1, 1, 1, 0, 0, 0, 0]
    }
    for (index, alpha) in expected.enumerated() {
        expectPixel(result.pixel(index + 4, 11), red.premultiplied * alpha)
    }
    // A fractional first column moves the outer and inner limits in opposite directions.
    var mask = LayerMask(size: .init(width: 8, height: 8), origin: .init(x: 8, y: 8))
    for y in 0..<8 { mask.buffer.data[y * 8] = 64 }
    layer.mask = mask
    let partial = Compositor().flatten(document(layer))
    switch position {
    case .outside: expectPixel(partial.pixel(5, 11), red.premultiplied * (64.0 / 255))
    case .inside: expectPixel(partial.pixel(11, 11), red.premultiplied * (191.0 / 255))
    case .center: expectPixel(partial.pixel(7, 11), red.premultiplied * (0.5 + 64.0 / 255))
    }
}

@Test func layerStyleOverlaysKeepAlphaAndFollowBounds() {
    let input = RGBA(r: 0.2, g: 0.4, b: 0.8, a: 0.5)
    var layer = square(input)
    layer.style = LayerStyle()
    layer.style?.colorOverlay = ColorOverlayEffect()
    let compositor = Compositor()
    var doc = document(layer)
    expectPixel(compositor.flatten(doc).pixel(10, 10), red.premultiplied * 0.5)
    expectPixel(compositor.flatten(doc).pixel(7, 10), .zero)

    var gradient = GradientOverlayEffect()
    gradient.angle = 0
    doc.updateLayer(layer.id) {
        $0.style?.gradientOverlay = gradient
        $0.style?.colorOverlay?.isEnabled = false
    }
    expectPixel(compositor.flatten(doc).pixel(8, 10), SIMD4(0.03125, 0.03125, 0.03125, 0.5))
    expectPixel(compositor.flatten(doc).pixel(15, 10), SIMD4(0.46875, 0.46875, 0.46875, 0.5))
    doc.updateLayer(layer.id) {
        $0.style?.gradientOverlay?.reverse = true
        $0.style?.gradientOverlay?.alignWithLayer = false
    }
    let gray = (1 - 8.5 / Float(doc.size.width)) * 0.5
    expectPixel(compositor.flatten(doc).pixel(8, 10), SIMD4(gray, gray, gray, 0.5))

    doc.updateLayer(layer.id) { $0.style?.isEnabled = false }
    expectPixel(compositor.flatten(doc).pixel(10, 10), input.premultiplied)
    doc.updateLayer(layer.id) {
        $0.style?.isEnabled = true
        $0.style?.colorOverlay?.isEnabled = false
        $0.style?.gradientOverlay?.isEnabled = false
    }
    expectPixel(compositor.flatten(doc).pixel(10, 10), input.premultiplied)
}

@Test func layerStyleCenteredStrokeCoversBothSidesOfAnAntialiasedEdge() {
    var layer = square(RGBA(white: 1, a: 0.5))
    layer.fillOpacity = 0
    var stroke = StrokeEffect()
    stroke.position = .center
    stroke.color = red
    layer.style = LayerStyle()
    layer.style?.stroke = stroke
    expectPixel(Compositor().flatten(document(layer)).pixel(8, 11), red.premultiplied)
}

@Test func layerStyleInnerShadowAndSatinUseShiftedAlpha() {
    var layer = square()
    var shadow = InnerShadowEffect()
    shadow.useGlobalLight = false
    shadow.angle = 180
    shadow.distance = 2
    shadow.size = 0
    shadow.opacity = 1
    layer.style = LayerStyle()
    layer.style?.innerShadow = shadow

    let compositor = Compositor()
    var doc = document(layer)
    let inner = compositor.flatten(doc)
    expectPixel(inner.pixel(7, 11), .zero)
    expectPixel(inner.pixel(8, 11), RGBA.black.premultiplied)
    expectPixel(inner.pixel(9, 11), RGBA.black.premultiplied)
    expectPixel(inner.pixel(10, 11), RGBA.white.premultiplied)

    var satin = SatinEffect()
    satin.angle = 0
    satin.distance = 2
    satin.size = 0
    satin.invert = false
    satin.opacity = 1
    satin.contour = .linear
    doc.updateLayer(layer.id) {
        $0.style?.innerShadow = nil
        $0.style?.satin = satin
    }
    let shiftedDifference = compositor.flatten(doc)
    expectPixel(shiftedDifference.pixel(7, 11), .zero)
    expectPixel(shiftedDifference.pixel(8, 11), RGBA.black.premultiplied)
    expectPixel(shiftedDifference.pixel(11, 11), RGBA.white.premultiplied)
    expectPixel(shiftedDifference.pixel(15, 11), RGBA.black.premultiplied)
    doc.updateLayer(layer.id) { $0.style?.satin?.invert = true }
    expectPixel(compositor.flatten(doc).pixel(11, 11), RGBA.black.premultiplied)
}

@Test func layerStylePreciseGlowsUseOppositeSidesOfTheEdge() {
    var layer = square()
    layer.fillOpacity = 0
    var outer = OuterGlowEffect()
    outer.technique = .precise
    outer.color = red
    outer.size = 2
    outer.opacity = 1
    outer.antiAliased = true
    var inner = InnerGlowEffect()
    inner.technique = .precise
    inner.size = 2
    inner.color = green
    inner.opacity = 1
    inner.antiAliased = true
    layer.style = LayerStyle()
    layer.style?.outerGlow = outer
    layer.style?.innerGlow = inner

    let compositor = Compositor()
    var doc = document(layer)
    let result = compositor.flatten(doc)
    expectPixel(result.pixel(5, 11), .zero)
    expectPixel(result.pixel(6, 11), red.premultiplied * 0.25)
    expectPixel(result.pixel(7, 11), red.premultiplied * 0.75)
    expectPixel(result.pixel(8, 11), green.premultiplied * 0.75)
    expectPixel(result.pixel(9, 11), green.premultiplied * 0.25)
    expectPixel(result.pixel(11, 11), .zero)

    doc.updateLayer(layer.id) { $0.style?.innerGlow?.source = .center }
    expectPixel(compositor.flatten(doc).pixel(11, 11), green.premultiplied)
}

@Test func layerStyleBevelShadesTheSlopeAndLeavesTheFlatInterior() {
    var layer = square(RGBA(white: 0.5))
    var bevel = BevelEmbossEffect()
    bevel.useGlobalLight = false
    bevel.angle = 180
    bevel.altitude = 0
    bevel.depth = 1
    bevel.size = 2
    bevel.technique = .chiselHard
    bevel.highlightOpacity = 1
    bevel.shadowOpacity = 1
    bevel.antiAliased = true
    layer.style = LayerStyle()
    layer.style?.bevelEmboss = bevel
    let compositor = Compositor()
    var doc = document(layer)
    let result = compositor.flatten(doc)
    // At x=9, the neighboring heights are 0.25 and 1. The surface
    // normal is normalize((-0.75, 0, 1)), giving a lighting term of 0.6.
    expectPixel(result.pixel(9, 11), RGBA(white: 0.8).premultiplied)
    expectPixel(result.pixel(14, 11), RGBA(white: 0.2).premultiplied)
    expectPixel(result.pixel(11, 11), RGBA(white: 0.5).premultiplied)
    expectPixel(result.pixel(7, 11), .zero)
    doc.updateLayer(layer.id) { $0.style?.bevelEmboss?.direction = .down }
    expectPixel(compositor.flatten(doc).pixel(9, 11), RGBA(white: 0.2).premultiplied)
}

@Test func layerStyleGroupMaskOpacityAndSubsetBakeTheSameAppearance() {
    let child = square()
    var group = Layer.group("Group", children: [child])
    group.style = LayerStyle()
    group.style?.stroke = StrokeEffect()
    group.style?.stroke?.color = red
    group.opacity = 0.5
    group.mask = LayerMask(size: IntSize(width: 1, height: 1), fill: 0, origin: IntPoint(x: 7, y: 11))
    group.mask?.defaultValue = 255
    let doc = document(group)
    let compositor = Compositor()
    let result = compositor.flatten(doc)
    expectPixel(result.pixel(7, 11), red.premultiplied * 0.5)
    expectPixel(result.pixel(6, 11), red.premultiplied * 0.5)
    expectPixel(result.pixel(9, 11), RGBA.white.premultiplied * 0.5)
    #expect(result == compositor.flatten(doc, only: [group.id]))
    expectPixel(compositor.flatten(doc, only: [child.id]).pixel(6, 11), .zero)
}

@Test func layerStyleExteriorBlendAndClippedLayersRespectBaseTransparency() {
    var layer = square()
    var baseStroke = StrokeEffect()
    baseStroke.color = RGBA(r: 0.5, g: 1, b: 0.5)
    baseStroke.blendMode = .multiply
    layer.style = LayerStyle()
    layer.style?.stroke = baseStroke
    let backdrop = Layer(name: "Backdrop", content: .solidColor(RGBA(white: 0.5)))

    var clip = Layer(name: "Clipped", content: .solidColor(.white))
    clip.style = LayerStyle()
    clip.style?.colorOverlay = ColorOverlayEffect()
    clip.isClippingMask = true
    let result = Compositor().flatten(document(backdrop, layer, clip))
    expectPixel(result.pixel(6, 11), SIMD4(0.25, 0.5, 0.25, 1))
    expectPixel(result.pixel(11, 11), red.premultiplied)
    expectPixel(result.pixel(4, 11), RGBA(white: 0.5).premultiplied)
}

@Test func layerStyleRendersTextShapeAndSolidFillAndSkipsAdjustments() {
    let raster = RasterContent(buffer: PixelBuffer(width: 2, height: 2, fill: .white), at: IntPoint(x: 3, y: 3))
    let contents: [LayerContent] = [
        .text(TextContent(string: "T"), rendered: raster),
        .shape(ShapeContent(kind: .ellipse, rect: CGRect(x: 3, y: 3, width: 2, height: 2)), rendered: raster),
        .solidColor(.white)
    ]
    let compositor = Compositor()

    for content in contents {
        var layer = Layer(name: "Styled", content: content)
        layer.fillOpacity = 0
        layer.style = LayerStyle()
        layer.style?.colorOverlay = ColorOverlayEffect()
        let result = compositor.flatten(document(layer))
        expectPixel(result.pixel(3, 3), red.premultiplied)
        expectPixel(result.pixel(0, 0), layer.kind == .solidColor ? red.premultiplied : .zero)
    }

    var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
    adjustment.style = LayerStyle()
    adjustment.style?.colorOverlay = ColorOverlayEffect()
    let backdrop = Layer(name: "White", content: .solidColor(.white))
    expectPixel(compositor.flatten(document(backdrop, adjustment)).pixel(3, 3), RGBA.black.premultiplied)
}

@Test func layerStyleSofterGlowSpreadAndGradientStroke() {
    var layer = square()
    layer.fillOpacity = 0
    var glow = OuterGlowEffect()
    glow.size = 3
    glow.opacity = 1
    glow.color = green
    layer.style = LayerStyle()
    layer.style?.outerGlow = glow

    let compositor = Compositor()
    var doc = document(layer)
    let softer = compositor.flatten(doc)
    #expect(softer.pixel(7, 11).y > softer.pixel(6, 11).y)
    #expect(softer.pixel(6, 11).y > 0)
    expectPixel(softer.pixel(4, 11), .zero)
    doc.updateLayer(layer.id) { $0.style?.outerGlow?.spread = 1 }
    expectPixel(compositor.flatten(doc).pixel(5, 11), green.premultiplied)

    var stroke = StrokeEffect()
    stroke.gradient = .twoColor(red, green)
    stroke.gradientAngle = 0
    doc.updateLayer(layer.id) {
        $0.style?.outerGlow = nil
        $0.style?.stroke = stroke
    }
    let gradient = compositor.flatten(doc)
    expectPixel(gradient.pixel(8, 7), SIMD4(11.0 / 14, 3.0 / 14, 0, 1))
    expectPixel(gradient.pixel(15, 7), SIMD4(4.0 / 14, 10.0 / 14, 0, 1))
    doc.updateLayer(layer.id) { $0.style?.usesCoverageDrawing = nil }
    let legacy = compositor.flatten(doc)
    expectPixel(legacy.pixel(8, 7), SIMD4(0.9375, 0.0625, 0, 1))
    expectPixel(legacy.pixel(15, 7), SIMD4(0.0625, 0.9375, 0, 1))
    expectPixel(gradient.pixel(8, 8), .zero)
}

/// Effects inside a layer cover each other as the Layer Style dialog lists them: Inner Shadow on top, then Inner Glow,
/// Satin, Color Overlay, Gradient Overlay and Pattern Overlay.
@Test func layerStyleInteriorEffectsStackInTheDialogsOrder() {
    var shadow = InnerShadowEffect()
    (shadow.color, shadow.blendMode, shadow.opacity, shadow.distance, shadow.size) = (red, .normal, 1, 40, 0)
    var glow = InnerGlowEffect()
    (glow.color, glow.blendMode, glow.opacity, glow.size, glow.choke, glow.range) = (green, .normal, 1, 12, 1, 0.5)
    glow.technique = .precise
    var satin = SatinEffect()
    (satin.color, satin.blendMode, satin.opacity, satin.distance, satin.size, satin.invert) = (RGBA(r: 0, g: 0, b: 1), .normal, 1, 40, 0, true)
    var color = ColorOverlayEffect()
    (color.color, color.blendMode, color.opacity) = (RGBA(r: 1, g: 1, b: 0), .normal, 1)
    var gradient = GradientOverlayEffect()
    (gradient.gradient, gradient.blendMode, gradient.opacity) = (.twoColor(RGBA(r: 0, g: 1, b: 1), RGBA(r: 0, g: 1, b: 1)), .normal, 1)
    let pattern = PatternOverlayEffect(pattern: Pattern(name: "Violet", width: 1, height: 1, rgba8: Data([128, 0, 255, 255])))
    let effects: [(String, (inout LayerStyle) -> Void)] = [
        ("Inner Shadow", { $0.innerShadow = shadow }), ("Inner Glow", { $0.innerGlow = glow }), ("Satin", { $0.satin = satin }),
        ("Color Overlay", { $0.colorOverlay = color }), ("Gradient Overlay", { $0.gradientOverlay = gradient }),
        ("Pattern Overlay", { $0.patternOverlay = pattern })
    ]
    let compositor = Compositor()
    func shown(_ indices: [Int]) -> SIMD4<Float> {
        var layer = square(), style = LayerStyle()
        for i in indices { effects[i].1(&style) }
        layer.style = style
        return compositor.flatten(document(layer)).pixel(8, 8)
    }
    let alone = effects.indices.map { shown([$0]) }
    for upper in effects.indices {
        for lower in effects.indices where lower > upper {
            expectPixel(shown([upper, lower]), alone[upper], tolerance: 0.004)
            #expect(simd_distance(alone[upper], alone[lower]) > 0.5, "\(effects[upper].0) and \(effects[lower].0) look the same")
        }
    }
    expectPixel(shown(Array(effects.indices)), alone[0], tolerance: 0.004)
}
