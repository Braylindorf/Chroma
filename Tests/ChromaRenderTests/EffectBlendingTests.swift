import ChromaCore
import Foundation
import Metal
import simd
import Testing
@testable import ChromaRender

/// Effects on layers that aren't Normal or have Fill below 100%.
@Suite struct EffectBlendingTests {
    private static let size = IntSize(width: 24, height: 4)
    private static let ground = RGBA(r: 0.8, g: 0.6, b: 0.4), paint = RGBA(r: 0.3, g: 0.55, b: 0.9), cover = RGBA(r: 0.6, g: 0.2, b: 0.35)
    private static let blends: [BlendMode] = BlendMode.allCases.filter { $0 != .passThrough && $0 != .dissolve }

    enum Overlay: CaseIterable { case color, gradient, pattern }

    private func style(_ overlay: Overlay, _ mode: BlendMode, _ opacity: Float = 1, color: RGBA = cover) -> LayerStyle {
        var style = LayerStyle()
        switch overlay {
        case .color:
            var effect = ColorOverlayEffect()
            (effect.color, effect.blendMode, effect.opacity) = (color, mode, opacity)
            style.colorOverlay = effect
        case .gradient:
            var effect = GradientOverlayEffect()
            effect.gradient = Gradient(stops: [.init(location: 0, color: color), .init(location: 1, color: color)])
            (effect.blendMode, effect.opacity) = (mode, opacity)
            style.gradientOverlay = effect
        case .pattern:
            let codes = [color.r, color.g, color.b, 1].map { UInt8(($0 * 255).rounded()) }
            var effect = PatternOverlayEffect(pattern: ChromaCore.Pattern(name: "Flat", width: 1, height: 1, rgba8: Data(codes)))
            (effect.blendMode, effect.opacity) = (mode, opacity)
            style.patternOverlay = effect
        }
        return style
    }

    /// Opaque in the first eight columns, 40% in the next eight, empty after them.
    private func layer(_ color: RGBA = paint, _ format: PixelFormat = .rgba16f) -> Layer {
        var buffer = PixelBuffer(size: Self.size)
        for y in 0..<Self.size.height {
            for x in 0..<16 { buffer.setPixel(x, y, RGBA(r: color.r, g: color.g, b: color.b, a: x < 8 ? 1 : 0.4).premultiplied) }
        }
        return .pixels("Paint", buffer: buffer, format: format)
    }

    private func bottom(_ format: PixelFormat = .rgba16f) -> Layer {
        var buffer = PixelBuffer(size: Self.size)
        buffer.fill(Self.ground)
        return .pixels("Ground", buffer: buffer, format: format)
    }

    private func rgb(_ color: RGBA) -> SIMD3<Float> { SIMD3(color.r, color.g, color.b) }

    /// The layer on the backdrop with its Fill, then the effect on that, then the layer's coverage and opacity.
    private func expected(_ mode: BlendMode, _ fill: Float, _ effect: BlendMode, _ strength: Float, coverage: Float) -> SIMD3<Float> {
        let below = rgb(Self.ground), content = rgb(Self.paint)
        let blended = mode.fillNeutral.map { BlendMath.blendColor(below, $0 + (content - $0) * fill, mode) }
            ?? below + (BlendMath.blendColor(below, content, mode) - below) * fill
        let result = BlendMath.compositeEffect(src: SIMD4(rgb(Self.cover) * strength, strength), dst: SIMD4(blended, 1), mode: effect)
        let covered = SIMD3(result.x, result.y, result.z)
        return below + (covered - below) * coverage
    }

    private func check(_ color: SIMD4<Float>, _ expected: SIMD3<Float>, _ note: String, tolerance: Float = 1.5,
                       sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(simd_reduce_max(simd_abs(SIMD3(color.x, color.y, color.z) - expected)) <= tolerance / 255 && color.w > 0.999,
                "\(note): \(color), expected \(expected)", sourceLocation: sourceLocation)
    }

    @Test(arguments: Overlay.allCases)
    func anOverlayBlendsWithTheLayerOnItsBackdrop(_ overlay: Overlay) {
        for mode in Self.blends {
            for effect in [BlendMode.normal, .multiply, .colorDodge, .linearDodge, .difference] {
                for fill in [Float(1), 0.5, 0] {
                    var top = layer()
                    (top.blendMode, top.fillOpacity, top.opacity) = (mode, fill, 0.75)
                    top.style = style(overlay, effect, 0.8)
                    let document = Document(size: Self.size, layers: [bottom(), top])
                    let metal = Compositor().flatten(document), cpu = CPUComposite(document)
                    for (x, coverage) in [(4, Float(0.75)), (12, 0.3), (20, 0)] {
                        let color = expected(mode, fill, effect, 0.8, coverage: coverage), note = "\(effect) \(overlay) on \(mode) at \(fill), column \(x)"
                        check(metal.pixel(x, 2), color, note)
                        if overlay != .color { check(cpu.pixel(at: IntPoint(x: x, y: 2)), color, note + " on the CPU") }
                    }
                }
            }
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func theLayerMaskAndEveryDepthKeepTheOrder(_ format: PixelFormat) {
        for hidesEffects in [false, true] {
            for mode in [BlendMode.multiply, .linearDodge, .colorBurn, .luminosity] {
                var top = layer(Self.paint, format)
                (top.blendMode, top.fillOpacity) = (mode, 0.6)
                top.style = style(.gradient, .screen)
                var mask = LayerMask(size: Self.size)
                for y in 0..<Self.size.height { for x in 0..<Self.size.width { mask.buffer[x, y] = 102 } }
                (top.mask, top.layerMaskHidesEffects) = (mask, hidesEffects)
                for colors in [ColorMode.rgb, .grayscale] {
                    var document = Document(size: Self.size, pixelFormat: format, layers: [bottom(format), top])
                    document.colorMode = colors
                    let image = Compositor().flatten(document)
                    for (x, coverage) in [(4, Float(0.4)), (12, 0.16)] {
                        var color = expected(mode, 0.6, .screen, 1, coverage: coverage)
                        if colors == .grayscale { color = SIMD3(repeating: simd_dot(color, SIMD3(0.299, 0.587, 0.114))) }
                        check(image.pixel(x, 2), color, "\(mode) in \(format), \(colors), column \(x), \(hidesEffects)")
                    }
                }
            }
        }
    }

    /// Codes measured in a file: a Multiply overlay on a Linear Dodge layer with 128 of 255 Fill, at two Opacities.
    @Test func anOverlayMatchesMeasuredPixels() {
        var top = layer(RGBA(r: 200.0 / 255, g: 120.0 / 255, b: 60.0 / 255))
        (top.blendMode, top.fillOpacity) = (.linearDodge, 128.0 / 255)
        top.style = style(.gradient, .multiply, color: RGBA(r: 60.0 / 255, g: 140.0 / 255, b: 220.0 / 255))
        for (opacity, ground, stored) in [(Float(255), SIMD3<Float>(136, 113, 120), SIMD3<Float>(56, 95, 129)), (255, SIMD3(160, 146, 120), SIMD3(60, 113, 129)),
                                          (153, SIMD3(136, 113, 120), SIMD3(88, 102, 125)), (153, SIMD3(160, 146, 120), SIMD3(100, 126, 125))] {
            top.opacity = opacity / 255
            let color = RGBA(r: ground.x / 255, g: ground.y / 255, b: ground.z / 255)
            let image = Compositor().flatten(Document(size: Self.size, layers: [Layer(name: "Ground", content: .solidColor(color)), top]))
            check(image.pixel(4, 2), stored / 255, "\(ground) at \(opacity)", tolerance: 1.6)
        }
    }

    @Test func effectsOutsideTheShapeIgnoreTheLayersMode() {
        var stroke = StrokeEffect()
        (stroke.size, stroke.color) = (4, Self.cover)
        for mode in Self.blends {
            var top = layer()
            top.content = .pixels(RasterContent(buffer: PixelBuffer(width: 8, height: 4, fill: Self.paint), format: .rgba16f))
            top.blendMode = mode
            top.style = LayerStyle()
            top.style?.stroke = stroke
            let image = Compositor().flatten(Document(size: Self.size, layers: [bottom(), top]))
            check(image.pixel(9, 2), rgb(Self.cover), "stroke outside \(mode)")
            check(image.pixel(3, 2), BlendMath.blendColor(rgb(Self.ground), rgb(Self.paint), mode), "content of \(mode)")
            check(image.pixel(20, 2), rgb(Self.ground), "beside \(mode)")
        }
    }

    /// Outside the shape the effect is a child of the group in its own blend mode.
    @Test(arguments: [BlendMode.normal, .screen])
    func exteriorEffectsSeeThroughReducedGroupFill(_ mode: BlendMode) {
        var shadow = DropShadowEffect(), glow = OuterGlowEffect(), stroke = StrokeEffect()
        (shadow.useGlobalLight, shadow.angle, shadow.distance, shadow.size) = (false, 180, 4, 0)
        (shadow.color, shadow.opacity) = (Self.cover, 0.8)
        (glow.color, glow.opacity, glow.blendMode) = (Self.cover, 0.8, .multiply)
        (stroke.color, stroke.opacity, stroke.blendMode) = (Self.cover, 0.8, .multiply)
        for kind in ["shadow", "glow", "stroke"] {
            var top = Layer.pixels("Paint", buffer: PixelBuffer(width: 8, height: 4, fill: Self.paint))
            top.blendMode = mode
            top.style = LayerStyle()
            if kind == "shadow" { top.style?.dropShadow = shadow }
            if kind == "glow" { top.style?.outerGlow = glow }
            if kind == "stroke" { top.style?.stroke = stroke }
            let compositor = Compositor()
            let alpha = compositor.flatten(Document(size: Self.size, layers: [top])).pixel(9, 2).w
            #expect(alpha > 0)
            for opacity in [Float(1), 0.4] {
                top.opacity = opacity
                var group = Layer.group("Group", children: [top])
                group.fillOpacity = 0.5
                let image = compositor.flatten(Document(size: Self.size, layers: [bottom(), group]))
                var reference = Layer(name: "Paint", content: .solidColor(Self.cover))
                reference.blendMode = .multiply
                reference.opacity = alpha * opacity
                group = .group("Group", children: [reference])
                group.fillOpacity = 0.5
                let expected = compositor.flatten(Document(size: Self.size, layers: [bottom(), group])).pixel(9, 2)
                check(image.pixel(9, 2), SIMD3(expected.x, expected.y, expected.z), "\(kind) on \(mode) at \(opacity)")
            }
        }
    }

    @Test func aSolidFillCanHideTheShadowOrLetItReachTheGroup() {
        let compositor = Compositor()
        func sample(_ layer: Layer) -> SIMD4<Float> {
            var group = Layer.group("Group", children: [layer])
            group.fillOpacity = 0.5
            return compositor.flatten(Document(size: Self.size, layers: [bottom(), group])).pixel(9, 2)
        }
        var shadow = DropShadowEffect()
        (shadow.useGlobalLight, shadow.angle, shadow.distance, shadow.size) = (false, 180, 4, 0)
        (shadow.color, shadow.opacity) = (Self.cover, 1)
        var top = Layer(name: "Fill", content: .solidColor(.white))
        top.fillOpacity = 0
        top.style = LayerStyle()
        top.style?.dropShadow = shadow
        check(sample(top), rgb(Self.ground), "opaque shape knocks out its shadow")
        var paint = Layer(name: "Shadow", content: .solidColor(Self.cover))
        paint.blendMode = .multiply
        let color = sample(paint), expected = SIMD3(color.x, color.y, color.z)
        top.style?.dropShadow?.layerKnocksOut = false
        check(sample(top), expected, "shadow shows through zero Fill")
        top.style?.dropShadow?.layerKnocksOut = true
        top.mask = LayerMask(size: IntSize(width: 8, height: 4))
        top.mask?.defaultValue = 0
        check(sample(top), expected, "shadow outside the mask")
    }

    /// A shadow shows under content that lets it through, unless the layer knocks it out.
    @Test func contentBlendsWithAShadowThatIsNotKnockedOut() {
        var shadow = DropShadowEffect()
        (shadow.distance, shadow.size, shadow.opacity, shadow.color, shadow.blendMode) = (0, 0, 1, Self.cover, .normal)
        for knocksOut in [true, false] {
            shadow.layerKnocksOut = knocksOut
            var top = layer()
            top.blendMode = .screen
            top.style = LayerStyle()
            top.style?.dropShadow = shadow
            let image = Compositor().flatten(Document(size: Self.size, layers: [bottom(), top]))
            let below = knocksOut ? Self.ground : Self.cover
            check(image.pixel(3, 2), BlendMath.blendColor(rgb(below), rgb(Self.paint), .screen), "knocks out \(knocksOut)")
        }
    }

    /// Inside the shape's coverage lie the content and the inner part of a Stroke, outside it the shadow and then the outer part.
    /// A part covers only what lies in it, whatever the Fill.
    @Test(arguments: [nil] + StrokeAlignment.allCases, ["layer", "group", "in a group", "clipped"])
    func aStrokeCoversAShadowOnlyWhereBothAre(_ position: StrokeAlignment?, _ kind: String) {
        let line = RGBA(r: 0.1, g: 0.85, b: 0.25)
        var shadow = DropShadowEffect()
        (shadow.distance, shadow.size, shadow.opacity, shadow.color, shadow.blendMode) = (0, 0, 0.9, Self.cover, .normal)
        for (fill, strength, knocksOut) in [Float(1), 0.5, 0].flatMap({ f in [Float(1), 0.5].flatMap { s in [true, false].map { (f, s, $0) } } }) {
            shadow.layerKnocksOut = knocksOut
            var top = layer(), stroke = StrokeEffect()
            if kind == "group" { top = .group("Group", children: [top]) }
            top.fillOpacity = fill
            top.style = LayerStyle()
            top.style?.dropShadow = shadow
            if let position {
                (stroke.size, stroke.position, stroke.color, stroke.opacity) = (2, position, line, strength)
                top.style?.stroke = stroke
            }
            var layers = [top], content = Self.paint
            if kind == "clipped" {
                content = RGBA(r: 0.9, g: 0.8, b: 0.1)
                var clip = Layer(name: "Clip", content: .solidColor(content))
                clip.isClippingMask = true
                layers.append(clip)
            } else if kind == "in a group" {
                var group = Layer.group("Group", children: layers)
                group.blendMode = .normal
                layers = [group]
            }
            for hasGround in [true, false] {
                let image = Compositor().flatten(Document(size: Self.size, layers: (hasGround ? [bottom()] : []) + layers))
                let ground = hasGround ? Self.ground.premultiplied : .zero
                func over(_ color: RGBA, _ amount: Float, _ below: SIMD4<Float>) -> SIMD4<Float> { below + (color.premultiplied - below) * amount }
                let shaded = over(Self.cover, 0.4 * 0.9, ground)
                let inside = over(line, position == nil || position == .outside ? 0 : strength, over(content, fill, knocksOut ? ground : shaded))
                let outside = over(line, position == nil || position == .inside ? 0 : strength, shaded)
                let expected = inside * 0.4 + outside * 0.6, actual = image.pixel(12, 2)
                #expect(simd_reduce_max(simd_abs(actual - expected)) < 1.5 / 255,
                        "Fill \(fill), Stroke \(strength), knocks out \(knocksOut), ground \(hasGround): \(actual), expected \(expected)")
            }
        }
    }

    /// Drawing the effects on the composite gives a Normal layer the same picture as blending its appearance.
    @Test func bothWaysOfDrawingExteriorEffectsAgree() {
        var shadow = DropShadowEffect(), glow = OuterGlowEffect(), stroke = StrokeEffect()
        (shadow.distance, shadow.size, shadow.opacity, shadow.color) = (2, 3, 0.8, Self.cover)
        (glow.size, glow.opacity) = (4, 0.7)
        (stroke.size, stroke.color, stroke.opacity) = (2, RGBA(r: 0.1, g: 0.85, b: 0.25), 0.6)
        var styles: [(String, LayerStyle)] = []
        for (hasGlow, knocksOut) in [(false, true), (true, true), (true, false)] {
            shadow.layerKnocksOut = knocksOut
            var base = LayerStyle()
            (base.dropShadow, base.outerGlow) = (shadow, hasGlow ? glow : nil)
            let name = "glow \(hasGlow), knocks out \(knocksOut)"
            styles.append((name, base))
            for position in StrokeAlignment.allCases {
                var style = base
                stroke.position = position
                style.stroke = stroke
                styles.append(("\(name), \(position) stroke", style))
            }
            for bevel in BevelStyle.allCases {
                var style = base, effect = BevelEmbossEffect()
                (effect.style, effect.size, effect.highlightMode, effect.shadowMode) = (bevel, 3, .normal, .normal)
                style.bevelEmboss = effect
                stroke.position = .center
                style.stroke = bevel == .strokeEmboss ? stroke : nil
                styles.append(("\(name), \(bevel)", style))
            }
        }
        var clip = Layer.pixels("Empty", buffer: PixelBuffer(size: Self.size))
        clip.isClippingMask = true
        for (name, style) in styles {
            for fill in [Float(1), 0.5, 0] {
                var top = layer()
                (top.fillOpacity, top.style) = (fill, style)
                let alone = Compositor().flatten(Document(size: Self.size, layers: [bottom(), top]))
                #expect(!top.drawsEffectsOnComposite())
                top.blendsClippedLayersAsGroup = false
                #expect(top.drawsEffectsOnComposite(hasClips: true) == (fill < 1))
                let composite = Compositor().flatten(Document(size: Self.size, layers: [bottom(), top, clip]))
                var worst: Float = 0
                for y in 0..<Self.size.height {
                    for x in 0..<Self.size.width { worst = max(worst, simd_reduce_max(simd_abs(alone.pixel(x, y) - composite.pixel(x, y)))) }
                }
                #expect(worst < 1.5 / 255, "\(name), Fill \(fill): \(worst * 255) codes")
            }
        }
    }

    @Test func anEarlierDocumentKeepsItsLook() {
        for mode in Self.blends {
            var top = layer()
            (top.blendMode, top.fillOpacity, top.opacity) = (mode, 0.5, 0.75)
            top.style = style(.pattern, .linearDodge)
            top.style?.usesCoverageDrawing = nil
            let document = Document(size: Self.size, layers: [bottom(), top])
            let inside = BlendMath.composite(src: SIMD4(rgb(Self.cover), 1), dst: SIMD4(rgb(Self.paint) * 0.5, 0.5), mode: .linearDodge)
            for (x, alpha) in [(4, Float(1)), (12, 0.4)] {
                let color = BlendMath.composite(src: inside * alpha, dst: SIMD4(rgb(Self.ground), 1), mode: mode, opacity: 0.75)
                let expected = SIMD3(color.x, color.y, color.z)
                check(Compositor().flatten(document).pixel(x, 2), expected, "\(mode), column \(x)")
                check(CPUComposite(document).pixel(at: IntPoint(x: x, y: 2)), expected, "\(mode) on the CPU, column \(x)")
            }
        }
    }

    /// Where the two orders give the same picture, effects take the shorter one.
    /// PSD stores a solid color's transparency as Opacity. `followsShapeOpacity` names the effects that look different for it.
    @Test func transparencyAndOpacityDifferForEffectsThatFollowTheShape() {
        let compositor = Compositor(), size = IntSize(width: 32, height: 16), id = LayerID(patternSeed: 1)
        var styles: [(String, LayerStyle)] = []
        func add(_ name: String, _ edit: (inout LayerStyle) -> Void) {
            var style = LayerStyle()
            edit(&style)
            styles.append((name, style))
        }
        for opacity in [Float(1), 0] {
            add("shadow") { $0.dropShadow = DropShadowEffect(); $0.dropShadow?.opacity = opacity }
            add("inner shadow") { $0.innerShadow = InnerShadowEffect(); $0.innerShadow?.opacity = opacity }
            add("satin") { $0.satin = SatinEffect(); $0.satin?.opacity = opacity }
            for technique in GlowTechnique.allCases {
                add("glow \(technique)") { $0.outerGlow = OuterGlowEffect(); $0.outerGlow?.technique = technique; $0.outerGlow?.opacity = opacity }
                for source in GlowSource.allCases {
                    add("inner glow \(technique), \(source)") {
                        var glow = InnerGlowEffect()
                        (glow.technique, glow.source, glow.opacity) = (technique, source, opacity)
                        $0.innerGlow = glow
                    }
                }
            }
            for position in StrokeAlignment.allCases {
                add("stroke \(position)") { $0.stroke = StrokeEffect(); $0.stroke?.position = position; $0.stroke?.opacity = opacity }
            }
            for bevel in BevelStyle.allCases {
                for technique in BevelTechnique.allCases {
                    add("\(bevel), \(technique)") {
                        var effect = BevelEmbossEffect()
                        (effect.style, effect.technique, effect.highlightOpacity, effect.shadowOpacity) = (bevel, technique, opacity, opacity)
                        $0.bevelEmboss = effect
                    }
                }
            }
            for mode in [BlendMode.normal, .multiply, .dissolve] {
                for overlay in Overlay.allCases { styles.append(("\(overlay), \(mode)", style(overlay, mode, opacity * 0.6))) }
            }
        }
        for (name, style) in styles {
            var difference: Float = 0
            for isMasked in [false, true] {
                func image(_ alpha: Float, _ opacity: Float) -> PixelBuffer {
                    var layer = Layer(name: "Color", content: .solidColor(RGBA(r: 0.7, g: 0.6, b: 0.8, a: alpha)))
                    (layer.id, layer.opacity, layer.style) = (id, opacity, style)
                    if isMasked {
                        var mask = LayerMask(size: size)
                        for y in 0..<size.height { for x in 0..<16 { mask.buffer[x, y] = 255 } }
                        layer.mask = mask
                    }
                    return compositor.flatten(Document(size: size, layers: [Layer(name: "Ground", content: .solidColor(Self.ground)), layer]))
                }
                let color = image(0.5, 1), moved = image(1, 0.5)
                for y in 0..<size.height { for x in 0..<size.width { difference = max(difference, simd_reduce_max(simd_abs(color.pixel(x, y) - moved.pixel(x, y)))) } }
            }
            #expect(style.followsShapeOpacity == (difference > 1 / 255), "\(name): \(difference * 255) codes")
        }
    }

    @Test func dissolveAndNormalKeepTheAppearanceTogether() {
        var top = layer()
        for overlay in Overlay.allCases {
            top.style = style(overlay, .multiply)
            for mode in [BlendMode.normal, .dissolve] { top.blendMode = mode; #expect(!top.drawsEffectsOnComposite()) }
            (top.blendMode, top.fillOpacity) = (.normal, 0.5)
            #expect(top.drawsEffectsOnComposite())
            top.style = style(overlay, .normal)
            #expect(!top.drawsEffectsOnComposite())
            top.blendMode = .screen
            #expect(top.drawsEffectsOnComposite())
            top.style?.usesCoverageDrawing = nil
            #expect(!top.drawsEffectsOnComposite())
            top.fillOpacity = 1
        }
    }

    @Test func renderersAgreeInGroups() {
        for mode in Self.blends {
            for fill in [Float(1), 0.4] {
                var top = layer()
                (top.blendMode, top.fillOpacity, top.opacity) = (mode, fill, 0.8)
                top.style = style(.pattern, .linearDodge, 0.7)
                var mask = LayerMask(size: Self.size)
                for y in 0..<Self.size.height { for x in 0..<4 { mask.buffer[x, y] = 90 } }
                top.mask = mask
                var clip = layer(RGBA(r: 0.9, g: 0.1, b: 0.3))
                (clip.isClippingMask, clip.opacity) = (true, 0.5)
                for groupFill in [Float(1), 0.35] {
                    for layers in [[top], [top, clip]] {
                        var group = Layer.group("Group", children: layers)
                        group.fillOpacity = groupFill
                        let document = Document(size: Self.size, layers: [bottom(), group])
                        let metal = Compositor().flatten(document), cpu = CPUComposite(document)
                        for x in [2, 6, 12, 20] {
                            let color = cpu.pixel(at: IntPoint(x: x, y: 1))
                            check(metal.pixel(x, 1), SIMD3(color.x, color.y, color.z), "\(mode) at \(fill) in a group at \(groupFill), \(layers.count) layers, column \(x)")
                        }
                    }
                }
            }
        }
    }

    /// Tiles, cached geometry and both display backends give the picture of a fresh compositor, also in a reduced view.
    @Test(arguments: frameBackends, [1, 4])
    func editsRedrawWhatTheyChange(_ backend: String, factor: Int) throws {
        let size = IntSize(width: 300, height: 280), context = try MetalContext(frameBackend: backend)
        var top = Layer.pixels("Paint", buffer: PixelBuffer(width: 280, height: 260, fill: Self.paint), at: IntPoint(x: 7, y: 9))
        (top.blendMode, top.style) = (.multiply, style(.gradient, .linearDodge))
        var shadow = DropShadowEffect()
        (shadow.size, shadow.distance) = (8, 6)
        top.style?.dropShadow = shadow
        var document = Document(size: size, layers: [Layer(name: "Ground", content: .solidColor(Self.ground)), top])
        let compositor = Compositor(context: context), target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: factor))
        var seen: [SIMD4<Float>] = []
        func compare(_ note: String) throws {
            let edited = try read(try compositor.renderForDisplay(document, dirty: nil, target: target), context)
            let whole = Compositor(context: context).flatten(document)
            for (x, y) in [(100, 100), (200, 252), (256, 256), (260, 20), (296, 120)] {
                let color = edited.pixel(x / factor, y / factor)
                #expect(simd_reduce_max(simd_abs(color - whole.pixel(x, y))) < (factor == 1 ? 1.5 : 3) / 255, "\(note) at \(x), \(y): \(color)")
            }
            #expect(!seen.contains(edited.pixel(100 / factor, 100 / factor)), "\(note) changes nothing")
            seen.append(edited.pixel(100 / factor, 100 / factor))
        }
        try compare("first")
        document.updateLayer(top.id) { $0.fillOpacity = 0.4 }
        try compare("fill")
        document.updateLayer(top.id) { $0.blendMode = .colorBurn }
        try compare("mode")
        document.updateLayer(top.id) { $0.style?.gradientOverlay?.blendMode = .difference }
        try compare("effect mode")
        document.updateLayer(top.id) { $0.style?.usesCoverageDrawing = nil }
        try compare("earlier drawing")
    }

    private func read(_ texture: any MTLTexture, _ context: MetalContext) throws -> PixelBuffer {
        let copy = try context.makeTexture(width: texture.width, height: texture.height, format: .rgba16Float)
        let command = try context.makeFrameCommand(label: "Read effects")
        try ViewportComposite.copy(IntRect(x: 0, y: 0, width: copy.width, height: copy.height),
                                   from: CompositePlane(texture: texture, origin: .zero),
                                   to: CompositePlane(texture: copy, origin: .zero), command: command)
        try command.complete()
        return context.readback(copy)
    }

    /// The eight special blend modes scale the effect color inside the blend at partial opacity,
    /// while earlier documents keep the old linear fade.
    @Test func specialModeEffectOpacityScalesInsideTheBlend() {
        let modes: [BlendMode] = [.colorBurn, .linearBurn, .colorDodge, .linearDodge,
                                  .vividLight, .linearLight, .hardMix, .difference]
        let backdrop = RGBA(r: 153.0 / 255, g: 119.0 / 255, b: 150.0 / 255)
        let swatch = RGBA(r: 200.0 / 255, g: 40.0 / 255, b: 40.0 / 255)
        let opacity: Float = 0.5
        let b = rgb(backdrop), s = rgb(swatch)
        func expectedColor(_ mode: BlendMode) -> SIMD3<Float> {
            switch mode {
            case .colorBurn, .linearBurn: return BlendMath.blendColor(b, 1 + (s - 1) * opacity, mode)
            case .colorDodge, .linearDodge, .difference: return BlendMath.blendColor(b, s * opacity, mode)
            case .vividLight, .linearLight: return BlendMath.blendColor(b, 0.5 + (s - 0.5) * opacity, mode)
            case .hardMix: return simd_clamp((b - (1 - s) * opacity) / (1 - opacity), .zero, SIMD3(repeating: 1))
            default: return b
            }
        }
        let compositor = Compositor()
        let ground = Layer(name: "Ground", content: .solidColor(backdrop))
        let base = Layer.pixels("Shape", buffer: PixelBuffer(width: 8, height: 4, fill: backdrop))
        for mode in modes {
            let target = expectedColor(mode)
            // Drop Shadow outside the shape (distance 6, size 0 -> full shadow matte outside, weight = opacity).
            var shadowLayer = base
            var shadow = DropShadowEffect()
            (shadow.useGlobalLight, shadow.angle, shadow.distance, shadow.size) = (false, 180, 6, 0)
            (shadow.color, shadow.blendMode, shadow.opacity) = (swatch, mode, opacity)
            shadowLayer.style = LayerStyle()
            shadowLayer.style?.dropShadow = shadow
            let shadowImg = compositor.flatten(Document(size: Self.size, layers: [ground, shadowLayer]))
            check(shadowImg.pixel(10, 2), target, "drop shadow \(mode)")

            // Outside Stroke.
            var strokeLayer = base
            var stroke = StrokeEffect()
            (stroke.position, stroke.size, stroke.color, stroke.blendMode, stroke.opacity) = (.outside, 4, swatch, mode, opacity)
            strokeLayer.style = LayerStyle()
            strokeLayer.style?.stroke = stroke
            let strokeImg = compositor.flatten(Document(size: Self.size, layers: [ground, strokeLayer]))
            check(strokeImg.pixel(10, 2), target, "stroke \(mode)")

            // Inner Shadow inside the shape (distance 6, size 0 -> full inner shadow matte near the left edge).
            var innerShadowLayer = base
            var innerShadow = InnerShadowEffect()
            (innerShadow.useGlobalLight, innerShadow.angle, innerShadow.distance, innerShadow.size) = (false, 180, 6, 0)
            (innerShadow.color, innerShadow.blendMode, innerShadow.opacity) = (swatch, mode, opacity)
            innerShadowLayer.style = LayerStyle()
            innerShadowLayer.style?.innerShadow = innerShadow
            let innerShadowImg = compositor.flatten(Document(size: Self.size, layers: [ground, innerShadowLayer]))
            check(innerShadowImg.pixel(2, 2), target, "inner shadow \(mode)")

            // Color, Gradient and Pattern Overlays (Metal and CPU parity).
            for overlay in Overlay.allCases {
                var overlayLayer = base
                overlayLayer.style = style(overlay, mode, opacity, color: swatch)
                let doc = Document(size: Self.size, layers: [ground, overlayLayer])
                check(compositor.flatten(doc).pixel(4, 2), target, "\(overlay) overlay \(mode)")
                if overlay != .color {
                    check(CPUComposite(doc).pixel(at: IntPoint(x: 4, y: 2)), target, "\(overlay) overlay \(mode) on CPU")
                }
            }

            // Over a transparent backdrop, opacity stays coverage.
            var overClear = base
            overClear.style = LayerStyle()
            overClear.style?.stroke = stroke
            let clearPixel = compositor.flatten(Document(size: Self.size, layers: [overClear])).pixel(10, 2)
            #expect(simd_reduce_max(simd_abs(clearPixel - SIMD4(s * opacity, opacity))) <= 1.5 / 255,
                    "stroke \(mode) over transparent: \(clearPixel)")

            // Earlier documents (usesCoverageDrawing == nil) preserve the old linear fade.
            var earlier = base
            earlier.style = style(.color, mode, opacity, color: swatch)
            earlier.style?.usesCoverageDrawing = nil
            let legacy = b + (BlendMath.blendColor(b, s, mode) - b) * opacity
            check(compositor.flatten(Document(size: Self.size, layers: [ground, earlier])).pixel(4, 2), legacy, "earlier \(mode)")
        }

        // A Dissolve layer with a special-mode exterior shadow stays off the composite finish path
        // so it does not unmix negative channels outside the shape.
        var dissolve = base
        dissolve.blendMode = .dissolve
        var shadow = DropShadowEffect()
        (shadow.useGlobalLight, shadow.angle, shadow.distance, shadow.size) = (false, 180, 6, 0)
        (shadow.color, shadow.blendMode, shadow.opacity) = (swatch, .colorBurn, opacity)
        dissolve.style = LayerStyle()
        dissolve.style?.dropShadow = shadow
        #expect(!dissolve.drawsEffectsOnComposite())
        let dissolvePixel = compositor.flatten(Document(size: Self.size, layers: [ground, dissolve])).pixel(10, 2)
        #expect(dissolvePixel.x >= 0 && dissolvePixel.y >= 0 && dissolvePixel.z >= 0 && dissolvePixel.w > 0.99,
                "dissolve drop shadow colorBurn: \(dissolvePixel)")
    }
}
