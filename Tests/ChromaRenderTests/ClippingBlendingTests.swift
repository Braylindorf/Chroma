import ChromaCore
import Foundation
import Metal
import simd
import Testing
@testable import ChromaRender

/// Clipped layers and interior effects that blend together with their base or on their own.
@Suite struct ClippingBlendingTests {
    private static let size = IntSize(width: 24, height: 4)
    private static let ground = SIMD3<Float>(0.8, 0.6, 0.4), paint = SIMD3<Float>(0.3, 0.55, 0.9)
    private static let cover = SIMD3<Float>(153, 51, 90) / 255, over = SIMD3<Float>(0.2, 0.9, 0.6)
    private static let blends: [BlendMode] = BlendMode.allCases.filter { $0 != .passThrough && $0 != .dissolve }
    private static let groups = [(true, false), (false, false), (true, true), (false, true)]

    private func color(_ rgb: SIMD3<Float>, _ alpha: Float = 1) -> RGBA { RGBA(r: rgb.x, g: rgb.y, b: rgb.z, a: alpha) }

    /// Opaque in the first eight columns, 40% in the next eight, empty after them.
    private func layer(_ rgb: SIMD3<Float>, _ format: PixelFormat = .rgba16f) -> Layer {
        var buffer = PixelBuffer(size: Self.size)
        for y in 0..<Self.size.height { for x in 0..<16 { buffer.setPixel(x, y, color(rgb, x < 8 ? 1 : 0.4).premultiplied) } }
        return .pixels("Paint", buffer: buffer, format: format)
    }

    private func fill(_ rgb: SIMD3<Float>, _ format: PixelFormat = .rgba16f) -> Layer {
        var buffer = PixelBuffer(size: Self.size)
        buffer.fill(color(rgb))
        return .pixels("Fill", buffer: buffer, format: format)
    }

    private func clip(_ mode: BlendMode = .normal, opacity: Float = 1, _ format: PixelFormat = .rgba16f) -> Layer {
        var layer = fill(Self.over, format)
        (layer.name, layer.isClippingMask, layer.blendMode, layer.opacity) = ("Clip", true, mode, opacity)
        return layer
    }

    private func overlay(_ mode: BlendMode, _ opacity: Float) -> LayerStyle {
        var style = LayerStyle()
        let codes = [Self.cover.x, Self.cover.y, Self.cover.z, 1].map { UInt8(($0 * 255).rounded()) }
        var effect = PatternOverlayEffect(pattern: ChromaCore.Pattern(name: "Flat", width: 1, height: 1, rgba8: Data(codes)))
        (effect.blendMode, effect.opacity) = (mode, opacity)
        style.patternOverlay = effect
        return style
    }

    private func base(_ mode: BlendMode, _ fill: Float, _ groups: (Bool, Bool), _ format: PixelFormat = .rgba16f) -> Layer {
        var layer = layer(Self.paint, format)
        (layer.blendMode, layer.fillOpacity) = (mode, fill)
        (layer.blendsClippedLayersAsGroup, layer.blendsInteriorEffectsAsGroup) = groups
        return layer
    }

    private func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ amount: Float) -> SIMD3<Float> { a + (b - a) * amount }

    private func content(_ source: SIMD3<Float>, over below: SIMD3<Float>, _ mode: BlendMode, _ fill: Float) -> SIMD3<Float> {
        mode.fillNeutral.map { BlendMath.blendColor(below, $0 + (source - $0) * fill, mode) }
            ?? mix(below, BlendMath.blendColor(below, source, mode), fill)
    }

    private func check(_ color: SIMD4<Float>, _ expected: SIMD3<Float>, _ note: String, tolerance: Float = 1.5,
                       sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(simd_reduce_max(simd_abs(SIMD3(color.x, color.y, color.z) - expected)) <= tolerance / 255 && color.w > 0.999,
                "\(note): \(color), expected \(expected)", sourceLocation: sourceLocation)
    }

    /// Clipped layers join the content before the overlay does, and either one stays out of the content on its own.
    @Test func eachSettingDecidesWhatTheBlendModeAppliesTo() {
        for mode in Self.blends {
            for fill in [Float(1), 0.5, 0] {
                for (clipMode, effect) in [(BlendMode.normal, BlendMode.linearDodge), (.multiply, .normal), (.screen, .difference)] {
                    for groups in Self.groups {
                        var bottom = base(mode, fill, groups)
                        (bottom.opacity, bottom.style) = (0.75, overlay(effect, 0.6))
                        let top = clip(clipMode, opacity: 0.7), document = Document(size: Self.size, layers: [self.fill(Self.ground), bottom, top])
                        func clipped(_ below: SIMD3<Float>) -> SIMD3<Float> { mix(below, BlendMath.blendColor(below, Self.over, clipMode), 0.7) }
                        func covered(_ below: SIMD3<Float>) -> SIMD3<Float> {
                            effect.effectFillNeutral.map { BlendMath.blendColor(below, $0 + (Self.cover - $0) * 0.6, effect) }
                                ?? mix(below, BlendMath.blendColor(below, Self.cover, effect), 0.6)
                        }
                        var result = Self.paint
                        if groups.0 { result = clipped(result) }
                        if groups.1 { result = covered(result) }
                        result = content(result, over: Self.ground, mode, fill)
                        if !groups.0 { result = clipped(result) }
                        if !groups.1 { result = covered(result) }
                        let metal = Compositor().flatten(document), cpu = CPUComposite(document)
                        for (x, coverage) in [(4, Float(0.75)), (12, 0.3), (20, 0)] {
                            let expected = mix(Self.ground, result, coverage), note = "\(clipMode), \(effect) on \(mode) at \(fill), \(groups), column \(x)"
                            check(metal.pixel(x, 2), expected, note)
                            check(cpu.pixel(at: IntPoint(x: x, y: 2)), expected, note + " on the CPU")
                        }
                    }
                }
            }
        }
    }

    /// Without effects, a clipped layer shows at 0% Fill of its base, also when it adjusts what is below.
    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func clipsBlendWithTheBaseOnItsBackdrop(_ format: PixelFormat) {
        for mode in [BlendMode.normal, .multiply, .linearDodge, .luminosity, .dissolve] {
            for fill in [Float(1), 0.4, 0] {
                var bottom = base(mode, fill, (false, false), format)
                var mask = LayerMask(size: Self.size)
                for y in 0..<Self.size.height { for x in 0..<4 { mask.buffer[x, y] = 0 } }
                bottom.mask = mask
                var invert = Layer(name: "Invert", content: .adjustment(.invert))
                invert.isClippingMask = true
                for (top, change) in [(clip(.screen, format), { BlendMath.blendColor($0, Self.over, .screen) }), (invert, { 1 - $0 })]
                    as [(Layer, (SIMD3<Float>) -> SIMD3<Float>)] {
                    for colors in [ColorMode.rgb, .grayscale] {
                        var document = Document(size: Self.size, pixelFormat: format, layers: [self.fill(Self.ground, format), bottom, top])
                        document.colorMode = colors
                        let result = change(content(Self.paint, over: Self.ground, mode == .dissolve ? .normal : mode, fill))
                        let image = Compositor().flatten(document)
                        for (x, color) in [(2, Self.ground), (6, result), (12, mix(Self.ground, result, 0.4)), (20, Self.ground)] where mode != .dissolve || x != 12 {
                            let gray = SIMD3(repeating: simd_dot(color, SIMD3(0.299, 0.587, 0.114)))
                            check(image.pixel(x, 2), colors == .grayscale ? gray : color, "\(top.name) on \(mode) at \(fill) in \(format), \(colors), column \(x)")
                        }
                    }
                }
            }
        }
    }

    /// Content alpha still limits paint. Independently blended clips and overlays use the mask instead.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func masksAloneShapeIndependentClipsAndEffects(_ format: PixelFormat) throws {
        let compositor = Compositor()
        for styled in [false, true] {
            for grouped in [false, true] {
                var bottom = base(.multiply, 0.5, (grouped, false), format)
                bottom.transparencyShapesLayer = false
                bottom.mask = LayerMask(size: Self.size, fill: 128)
                bottom.opacity = 0.75
                if styled { bottom.style = overlay(.screen, 0.6) }
                let top = clip(.normal, opacity: 0.7, format)
                let document = Document(size: Self.size, pixelFormat: format, layers: [fill(Self.ground, format), bottom, top])
                let image = try compositor.sample(document, in: document.bounds), cpu = CPUComposite(document)
                for (x, alpha) in [(4, Float(1)), (12, 0.4), (20, 0)] {
                    let paint = grouped ? mix(Self.paint, Self.over, 0.7) : Self.paint
                    var result = mix(Self.ground, Self.ground * paint, alpha * 0.5)
                    if !grouped { result = mix(result, Self.over, 0.7) }
                    if styled { result = mix(result, BlendMath.blendColor(result, Self.cover, .screen), 0.6) }
                    let expected = mix(Self.ground, result, 0.75 * 128 / 255)
                    let note = "grouped \(grouped), styled \(styled), column \(x)"
                    check(image.pixel(x, 2), expected, note)
                    check(cpu.pixel(at: IntPoint(x: x, y: 2)), expected, note + " on the CPU")
                }
            }
        }
    }

    /// On a grouped base, a clip still changes only the paint color. Its alpha goes into Fill before Color Burn.
    @Test func transparencyCanWeakenTheColorBeforeTheBlend() {
        let ground = SIMD3<Float>(repeating: 0.75), black = SIMD3<Float>.zero
        for grouped in [false, true] {
            for styled in [false, true] {
                for fill in [Float(0.5), 1] {
                    var bottom = layer(black)
                    bottom.transparencyShapesLayer = false
                    bottom.blendMode = .colorBurn
                    bottom.fillOpacity = fill
                    if styled { bottom.style = overlay(.normal, 0.25) }
                    var layers = [self.fill(ground), bottom]
                    if grouped {
                        var clip = self.fill(black)
                        clip.isClippingMask = true
                        layers.append(clip)
                    }
                    let document = Document(size: Self.size, layers: layers)
                    let image = Compositor().flatten(document), cpu = CPUComposite(document)
                    let burned = content(black, over: ground, .colorBurn, 0.4 * fill)
                    let expected = styled ? mix(burned, Self.cover, 0.25) : burned
                    check(image.pixel(12, 2), expected, "on Metal")
                    check(cpu.pixel(at: IntPoint(x: 12, y: 2)), expected, "on the CPU")
                }
            }
        }
    }

    @Test(arguments: frameBackends)
    func aGroupCanUseItsVectorMaskAsTheShape(_ backend: String) throws {
        let context = try MetalContext(frameBackend: backend), compositor = Compositor(context: context)
        var group = Layer.group("Base", children: [layer(Self.paint)])
        let corners = [CGPoint(x: 17, y: 0), CGPoint(x: 22, y: 0), CGPoint(x: 22, y: 4), CGPoint(x: 17, y: 4)]
        group.vectorMask = VectorMask(path: VectorPath(name: "Clip", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)]))
        group.blendsClippedLayersAsGroup = false
        var document = Document(size: Self.size, layers: [fill(Self.ground), group, clip()])
        let target = CanvasTarget(rect: document.bounds, grid: .full)
        for styled in [false, true] {
            if styled { document.layers[1].style = overlay(.normal, 1) }
            for shapes in [true, false, true] {
                document.layers[1].transparencyShapesLayer = shapes
                let image = try read(try compositor.renderForDisplay(document, dirty: nil, target: target), context)
                let cpu = CPUComposite(document)
                for x in [4, 20, 23] {
                    let expected = x == 20 && !shapes ? (styled ? Self.cover : Self.over) : Self.ground
                    check(image.pixel(x, 2), expected, backend)
                    check(cpu.pixel(at: IntPoint(x: x, y: 2)), expected, "on the CPU")
                }
            }
        }
    }

    @Test func anEmptyBaseCanStillHaveEffectsAndClips() throws {
        let compositor = Compositor()
        var bottom = Layer.pixels("Empty")
        bottom.blendsClippedLayersAsGroup = false
        bottom.transparencyShapesLayer = false
        bottom.style = overlay(.normal, 1)
        var document = Document(size: Self.size, layers: [bottom])
        let point = IntPoint(x: 20, y: 2)
        func checkImage(_ expected: SIMD3<Float>) throws {
            check(try compositor.sample(document, in: document.bounds).pixel(20, 2), expected, "on Metal")
            let cpu = CPUComposite(document)
            check(cpu.pixel(at: point), expected, "on the CPU")
            #expect(cpu.coveredBounds(in: document.bounds).contains(point))
        }
        try checkImage(Self.cover)
        document.layers[0].transparencyShapesLayer = true
        #expect(try compositor.sample(document, in: document.bounds).pixel(20, 2).w == 0)
        document.layers[0].transparencyShapesLayer = false
        document.layers[0].style = nil
        document.layers.append(clip())
        try checkImage(Self.over)
        var invert = Layer(name: "Invert", content: .adjustment(.invert))
        invert.isClippingMask = true
        document.layers.append(invert)
        try checkImage(1 - Self.over)
        document = try #require(document.inputOfAdjustment(invert.id))
        try checkImage(Self.over)
    }

    @Test func aTransparentBackdropKeepsTheClips() {
        for mode in Self.blends {
            let document = Document(size: Self.size, layers: [base(mode, 0, (false, false)), clip()])
            for (x, alpha) in [(4, Float(1)), (12, 0.4), (20, 0)] {
                let expected = SIMD4(Self.over * alpha, alpha), color = Compositor().flatten(document).pixel(x, 2)
                #expect(simd_reduce_max(simd_abs(color - expected)) < 1.5 / 255, "\(mode), column \(x): \(color)")
                let reference = CPUComposite(document).pixel(at: IntPoint(x: x, y: 2))
                #expect(simd_reduce_max(simd_abs(reference - expected)) < 1.5 / 255, "\(mode) on the CPU, column \(x): \(reference)")
            }
        }
    }

    /// An Inner Shadow, a bevel and a stroke lie above clipped layers and outside the blend. An Inner Glow does not.
    @Test func onlyInteriorEffectsJoinTheContent() {
        var glow = InnerGlowEffect(), shadow = InnerShadowEffect(), stroke = StrokeEffect()
        (glow.source, glow.size, glow.opacity, glow.color, glow.blendMode) = (.center, 0, 1, color(Self.cover), .normal)
        (shadow.size, shadow.distance, shadow.angle, shadow.useGlobalLight) = (0, 40, 0, false)
        (shadow.opacity, shadow.color, shadow.blendMode) = (1, color(Self.cover), .normal)
        (stroke.size, stroke.position, stroke.color) = (20, .inside, color(Self.cover))
        var styles = [(LayerStyle(), true), (LayerStyle(), false), (LayerStyle(), false)]
        styles[0].0.innerGlow = glow
        styles[1].0.innerShadow = shadow
        styles[2].0.stroke = stroke
        for (index, (style, isInterior)) in styles.enumerated() {
            for groups in Self.groups {
                var bottom = base(.multiply, 1, groups)
                bottom.style = style
                let image = Compositor().flatten(Document(size: Self.size, layers: [fill(Self.ground), bottom, clip()]))
                let onTop = Self.cover, multiplied = Self.cover * Self.ground
                let expected = !isInterior || !groups.1 ? onTop : groups.0 ? multiplied : Self.over
                check(image.pixel(4, 2), expected, "effect \(index), \(groups)")
            }
        }
    }

    @Test func renderersAgreeInGroupsAndKnockouts() {
        for mode in Self.blends + [.dissolve] {
            for (index, groups) in Self.groups.enumerated() {
                for (groupFill, knockout) in [(Float(1), LayerKnockout.none), (0.35, .none), (1, .shallow), (1, .deep)] {
                    var bottom = base(mode, 0.6, groups)
                    // Fixed Dissolve speckles, because the renderers round a pixel right at its threshold differently.
                    bottom.id = LayerID(patternSeed: 1)
                    if knockout == .none { bottom.style = overlay(.linearDodge, 0.7) }
                    bottom.knockout = knockout
                    var background = fill(SIMD3(0.2, 0.4, 0.3))
                    background.locks = .position
                    let child = layer(SIMD3(0.6, 0.3, 0.7))
                    var group = Layer.group("Group", children: [child, bottom, clip(.overlay, opacity: 0.6)])
                    group.fillOpacity = groupFill
                    let document = Document(size: Self.size, layers: [background, fill(Self.ground), group])
                    let metal = Compositor().flatten(document), cpu = CPUComposite(document)
                    for x in [4, 12, 20] {
                        let reference = cpu.pixel(at: IntPoint(x: x, y: 1))
                        check(metal.pixel(x, 1), SIMD3(reference.x, reference.y, reference.z),
                              "\(mode), groups \(index), group Fill \(groupFill), \(knockout), column \(x)")
                    }
                }
            }
        }
    }

    /// The defaults leave every pixel of the composite as it is without the settings.
    @Test func theSettingsOnlyMatterWhereTheyCanShow() {
        var plain = base(.normal, 1, (false, true))
        #expect(!plain.separatesClippedLayers)
        plain.style = overlay(.normal, 1)
        #expect(plain.separatesClippedLayers && plain.drawsEffectsOnComposite(hasClips: true) && !plain.drawsEffectsOnComposite())
        plain.blendsClippedLayersAsGroup = true
        #expect(!plain.separatesClippedLayers && !plain.drawsEffectsOnComposite(hasClips: true))
        plain.fillOpacity = 0.5
        #expect(plain.drawsEffectsOnComposite())
    }

    /// A clipped adjustment gets the base on its backdrop, and the histogram counts only what the base covers.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func aClippedAdjustmentIsFedTheBaseOnItsBackdrop(_ format: PixelFormat) throws {
        for groups in Self.groups {
            for groupFill in [Float(1), 0.5] {
                for nested in [false, true] {
                    var bottom = base(.multiply, 0.6, groups, format)
                    (bottom.style, bottom.opacity) = (overlay(.linearDodge, 0.7), 0.5)
                    var posterize = Layer(name: "Threshold", content: .adjustment(.threshold(level: 0.5)))
                    let id = posterize.id
                    posterize.isClippingMask = !nested
                    var inner = Layer.group("Inner", children: [posterize])
                    inner.isClippingMask = true
                    var group = Layer.group("Group", children: [bottom, clip(.multiply, opacity: 0.5, format), nested ? inner : posterize])
                    group.fillOpacity = groupFill
                    let document = Document(size: Self.size, pixelFormat: format, layers: [fill(Self.ground, format), group])
                    let input = try #require(document.inputOfAdjustment(id))
                    let metal = Compositor().flatten(input), cpu = CPUComposite(input), note = "\(groups), \(groupFill), nested \(nested)"
                    for (x, alpha) in [(4, Float(1)), (12, 0.4), (20, 0)] {
                        let color = metal.pixel(x, 2), reference = cpu.pixel(at: IntPoint(x: x, y: 2))
                        #expect(simd_reduce_max(simd_abs(color - reference)) < 1.5 / 255, "\(note), column \(x): \(color), \(reference)")
                        if groups.0 == false { #expect(abs(color.w - alpha) < 1.5 / 255, "\(note), column \(x): \(color)") }
                    }
                    var expected = Self.paint
                    func covered(_ below: SIMD3<Float>) -> SIMD3<Float> { simd_min(below + Self.cover * 0.7, .one) }
                    if !groups.0 {
                        if groups.1 { expected = covered(expected) }
                        if groupFill == 1 {
                            expected = content(expected, over: Self.ground, .multiply, 0.6)
                        } else {
                            // The base starts the group's own pixels, 60% opaque, and multiplies only the part of the ground let in.
                            let share = (groupFill + 0.5 * 0.6) / (1 + 0.5 * 0.6)
                            expected *= mix(.one, Self.ground, share)
                        }
                    }
                    let opacity: Float = groups.0 || groupFill == 1 ? 1 : 0.6
                    let clipped = mix(Self.over, expected * Self.over, opacity) * 0.5
                    expected = (clipped + expected * opacity * 0.5) / (0.5 + opacity * 0.5)
                    let color = metal.pixel(4, 2)
                    check(color, expected, note)
                }
            }
        }
    }

    /// The picture itself tells what a clipped Invert received. The colors with one Invert and with two add up to white times their
    /// opacity, whatever they are.
    @Test(arguments: [LayerKnockout.none, .shallow, .deep], [BlendMode.normal, .multiply, .screen])
    func aClippedAdjustmentIsFedWhatThePictureShows(_ knockout: LayerKnockout, _ mode: BlendMode) throws {
        func gray(_ value: Float) -> SIMD3<Float> { SIMD3(repeating: value) }
        let compositor = Compositor()
        var background = fill(gray(0.9))
        background.locks = .position
        let grounds = [fill(gray(0)), fill(gray(0.8))], child = layer(gray(0.95))
        var mask = LayerMask(size: Self.size)
        for y in 0..<Self.size.height { for x in 0..<Self.size.width { mask.buffer[x, y] = x % 8 < 4 ? 128 : 255 } }
        for ground in grounds {
            for layout in ["root", "group", "group at 25%", "nested", "nested at 50%", "isolated"] {
                for (fill, opacity) in [(Float(1), Float(1)), (0.5, 1), (0.5, 0.5), (0, 1), (0, 0.6)] {
                    for (hasChild, hasClip) in [(false, false), (true, false), (true, true)] {
                        var bottom = base(mode, fill, (false, false))
                        (bottom.opacity, bottom.knockout, bottom.mask) = (opacity, knockout, mask)
                        guard bottom.separatesClippedLayers else { continue }
                        var inverts = [Layer(name: "Invert", content: .adjustment(.invert)), Layer(name: "Back", content: .adjustment(.invert))]
                        for index in inverts.indices { inverts[index].isClippingMask = true }
                        func document(_ run: [Layer]) -> Document {
                            var layers = (hasChild ? [child] : []) + run
                            if layout != "root" {
                                var group = Layer.group("Group", children: layers)
                                if layout == "group at 25%" { group.fillOpacity = 0.25 }
                                if layout == "isolated" { group.blendMode = .normal }
                                layers = [group]
                            }
                            if layout.hasPrefix("nested") {
                                var outer = Layer.group("Outer", children: layers)
                                if layout == "nested at 50%" { outer.fillOpacity = 0.5 }
                                layers = [outer]
                            }
                            return Document(size: Self.size, layers: [background, ground] + layers)
                        }
                        // What shows through the group's own pixels.
                        let behind = ground.raster?.pixel(atDocument: .zero) ?? .zero
                        let run = [bottom] + (hasClip ? [clip(.multiply, opacity: 0.5)] : [])
                        let once = document(run + [inverts[0]]), without = compositor.flatten(document([]))
                        let inverted = compositor.flatten(once), restored = compositor.flatten(document(run + inverts))
                        let input = try #require(once.inputOfAdjustment(inverts[0].id))
                        let metal = compositor.flatten(input), cpu = CPUComposite(input)
                        for (x, alpha) in [(2, Float(1)), (6, 1), (10, 0.4), (14, 0.4), (20, 0)] {
                            let note = "\(layout), ground \(behind.x), Fill \(fill), opacity \(opacity), child \(hasChild), clip \(hasClip), column \(x)"
                            let color = metal.pixel(x, 2), reference = cpu.pixel(at: IntPoint(x: x, y: 2))
                            #expect(simd_reduce_max(simd_abs(color - reference)) < 1.5 / 255, "\(note): \(color), on the CPU \(reference)")
                            let none = without.pixel(x, 2), one = inverted.pixel(x, 2), two = restored.pixel(x, 2)
                            let weight = alpha * opacity * (x % 8 < 4 ? 128 / 255 : 1)
                            guard weight > 0 else { #expect(color == .zero, "\(note): \(color)"); continue }
                            let rest = none * (1 - weight) + behind * weight
                            let opaque = (one.x + two.x - 2 * rest.x) / (weight * (1 - 2 * behind.x))
                            // At 0% Fill in a group with nothing else, the Invert receives nothing.
                            #expect(abs(color.w - (opaque < 0.05 ? 0 : alpha)) < 1.5 / 255, "\(note): \(color), \(opaque)")
                            guard opaque >= 0.05 else { continue }
                            let seen = (two - rest) / (weight * opaque) + behind
                            // Dividing by a small share magnifies the picture's rounding, about a third of an 8-bit step.
                            check(SIMD4(SIMD3(color.x, color.y, color.z) / color.w, 1), SIMD3(seen.x, seen.y, seen.z), note,
                                  tolerance: 1 + 0.35 / (weight * opaque))
                        }
                    }
                }
            }
        }
    }

    /// An Invert in a clipped Pass Through group with reduced Fill gets the group's own pixels, blended with as much of the stack
    /// as lets nothing through. The picture without the group, with one Invert and with two tells which colors that are.
    @Test func anAdjustmentInAClippedGroupIsFedWhatThePictureShows() throws {
        let compositor = Compositor()
        for hasGround in [false, true] {
            for isSeparate in [true, false] {
                for (mode, fill, opacity) in [(BlendMode.normal, Float(0), Float(1)), (.normal, 0.5, 1), (.normal, 0.5, 0.6), (.normal, 1, 1), (.multiply, 0.5, 0.6)] {
                    for groupFill in [Float(0.25), 0.6] {
                        for isNested in [false, true] {
                            for hasClip in [false, true] {
                                // A layer that blends as a group hides its clipped layers with its Fill.
                                if !isSeparate && fill == 0 { continue }
                                var bottom = base(mode, fill, (!isSeparate, false)), child = self.fill(SIMD3(repeating: 0.8))
                                (bottom.opacity, child.blendMode, child.opacity) = (opacity, .multiply, 0.7)
                                let inverts = (0..<2).map { _ in Layer(name: "Invert", content: .adjustment(.invert)) }
                                func document(_ children: [Layer]) -> Document {
                                    var group = Layer.group("Group", children: children)
                                    group.fillOpacity = groupFill
                                    if isNested { group = .group("Outer", children: [group]) }
                                    group.isClippingMask = true
                                    let ground = hasGround ? [self.fill(SIMD3(repeating: 0.1))] : []
                                    return Document(size: Self.size, layers: ground + [bottom] + (hasClip ? [clip(.multiply, opacity: 0.5)] : []) + [group])
                                }
                                let once = document([child, inverts[0]]), input = try #require(once.inputOfAdjustment(inverts[0].id))
                                let images = [document([]), once, document([child] + inverts)].map { compositor.flatten($0) }
                                var ground = SIMD4<Float>.zero
                                if hasGround { ground = SIMD4(0.1, 0.1, 0.1, 1) }
                                let metal = compositor.flatten(input), cpu = CPUComposite(input)
                                for (x, alpha) in [(4, Float(1)), (12, 0.4)] {
                                    let note = "ground \(hasGround), separate \(isSeparate), \(mode) at \(fill), \(opacity), group \(groupFill), nested \(isNested), clip \(hasClip), column \(x)"
                                    let color = metal.pixel(x, 2), reference = cpu.pixel(at: IntPoint(x: x, y: 2))
                                    #expect(simd_reduce_max(simd_abs(color - reference)) < 1.5 / 255, "\(note): \(color), on the CPU \(reference)")
                                    // A base that blends as a group fades with its Fill as a whole, and its mode applies to the result.
                                    guard isSeparate || mode == .normal else { continue }
                                    let weight = alpha * opacity * (isSeparate ? 1 : fill), rest = ground * (1 - weight), own = Float(0.7), share = own * groupFill
                                    let stack = images[0].pixel(x, 2) - rest
                                    let seen = (images[2].pixel(x, 2) - rest - stack * (1 - share)) / (weight * share)
                                    #expect(abs(color.w - own) < 1.5 / 255, "\(note): \(color)")
                                    check(SIMD4(SIMD3(color.x, color.y, color.z) / color.w, 1), SIMD3(seen.x, seen.y, seen.z), note,
                                          tolerance: 1 + 0.35 / (weight * share))
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Where the base has nothing, a clipped group around it doesn't count as black, which would shift what Auto works out.
    @Test func placesWithoutABaseInAClippedGroupDontCount() throws {
        for isSeparate in [false, true] {
            for (width, count) in [(0, 0), (8, 8)] {
                var outer = fill(.zero, .rgba8), inner = Layer.pixels("Inner", format: .rgba8)
                if width > 0 { inner = .pixels("Inner", buffer: PixelBuffer(width: width, height: 1, fill: .white), format: .rgba8) }
                (outer.blendsClippedLayersAsGroup, outer.fillOpacity) = (!isSeparate, isSeparate ? 0.5 : 1)
                (inner.blendsClippedLayersAsGroup, inner.fillOpacity) = (false, 0.5)
                var levels = Layer(name: "Levels", content: .adjustment(.levels(LevelsParams())))
                levels.isClippingMask = true
                var group = Layer.group("Group", children: [inner, levels])
                group.isClippingMask = true
                let input = try #require(Document(size: Self.size, layers: [outer, group]).inputOfAdjustment(levels.id))
                let histogram = try HistogramReader().read(input, maxDimension: 64), note = "separate \(isSeparate), width \(width)"
                #expect(histogram.pixelCount == count, "\(note)")
                #expect(Compositor().flatten(input).pixel(20, 0) == .zero && CPUComposite(input).pixel(at: IntPoint(x: 20, y: 0)) == .zero, "\(note)")
                // Half white on black that is opaque, or half opaque where the outer base shows without a backdrop.
                if count > 0 { #expect(abs(histogram.mean(histogram.red) - (isSeparate ? 170 : 128)) <= 1, "\(note): \(histogram.mean(histogram.red))") }
            }
        }
    }

    /// A knockout shows what is below a layer without Fill. One that does nothing leaves nothing to draw, or to adjust above it.
    @Test func anIgnoredKnockoutDoesNotDrawALayerWithoutFill() {
        for (mode, knockout) in [(BlendMode.vividLight, LayerKnockout.shallow), (.linearDodge, .deep)] {
            for groupFill: Float in [0.2, 1] {
                var bottom = fill(Self.over), group = Layer.group("Group", children: [])
                let invert = Layer(name: "Invert", content: .adjustment(.invert))
                (bottom.blendMode, bottom.fillOpacity, bottom.knockout) = (mode, 0, knockout)
                group.withChildren { $0 = [bottom, clip(), invert] }
                (group.fillOpacity, group.isClippingMask) = (groupFill, true)
                let document = Document(size: Self.size, layers: [fill(Self.ground), group])
                let cpu = CPUComposite(document).pixel(at: IntPoint(x: 4, y: 2)), note = "\(mode), \(knockout), Fill \(groupFill)"
                // With reduced Fill, the group keeps the adjustment to its own pixels, of which it has none.
                let expected = groupFill < 1 ? Self.ground : 1 - Self.ground
                check(Compositor().flatten(document).pixel(4, 2), expected, note)
                check(cpu, expected, "\(note), CPU")
            }
        }
    }

    /// A base without any pixels hides the backdrop from what is measured, on both renderers.
    @Test func anEmptyBaseFeedsNothing() throws {
        var pattern = PatternFill(pattern: ChromaCore.Pattern(name: "Flat", width: 1, height: 1, rgba8: Data([255, 0, 0, 255])))
        pattern.scale = .nan
        for content in [LayerContent.pixels(RasterContent(format: .rgba8)), .solidColor(.clear), .patternFill(pattern), .group(GroupContent())] {
            for mode in [BlendMode.multiply, .normal] {
                for isSeparate in [false, true] {
                    var bottom = Layer(name: "Empty", content: content), invert = Layer(name: "Invert", content: .adjustment(.invert))
                    (bottom.blendMode, bottom.fillOpacity, bottom.blendsClippedLayersAsGroup, invert.isClippingMask) = (mode, 0.5, !isSeparate, true)
                    let input = try #require(Document(size: Self.size, layers: [fill(.zero), bottom, invert]).inputOfAdjustment(invert.id))
                    let metal = Compositor().flatten(input).pixel(4, 2), cpu = CPUComposite(input).pixel(at: IntPoint(x: 4, y: 2))
                    #expect(metal == .zero && cpu == .zero, "\(bottom.kind), \(mode), separate \(isSeparate): \(metal), \(cpu)")
                }
            }
        }
    }

    /// The settings of an adjustment can be edited while its base is hidden or faded out.
    @Test func aBaseThatIsNotShownStillFeedsItsAdjustment() throws {
        for grouped in [false, true] {
            for (isVisible, opacity) in [(true, Float(0)), (false, 1), (false, 0)] {
                var bottom = base(.multiply, 0.5, (false, false)), invert = Layer(name: "Invert", content: .adjustment(.invert))
                (bottom.isVisible, bottom.opacity, invert.isClippingMask) = (isVisible, opacity, true)
                let run = [bottom, invert]
                let document = Document(size: Self.size, layers: [fill(Self.ground)] + (grouped ? [.group("Group", children: run)] : run))
                let input = try #require(document.inputOfAdjustment(invert.id)), metal = Compositor().flatten(input), cpu = CPUComposite(input)
                let expected = content(Self.paint, over: Self.ground, .multiply, 0.5)
                for (x, alpha) in [(4, Float(1)), (12, 0.4), (20, 0)] {
                    for color in [metal.pixel(x, 2), cpu.pixel(at: IntPoint(x: x, y: 2))] {
                        #expect(simd_reduce_max(simd_abs(color - SIMD4(expected * alpha, alpha))) < 1.5 / 255,
                                "grouped \(grouped), visible \(isVisible), opacity \(opacity), column \(x): \(color)")
                    }
                }
            }
        }
    }

    /// Groups, Pass Through groups and artboards are bases like any other layer, so neither setting is without effect on them.
    @Test func groupsAndArtboardsTakeBothSettings() {
        for kind in ["Normal", "Multiply", "Pass Through", "artboard", "Multiply artboard"] {
            var colors: [SIMD4<Float>] = []
            for groups in Self.groups {
                let child = layer(Self.paint)
                var base = kind.contains("artboard") ? Layer.artboard("Base", Artboard(rect: IntRect(size: Self.size), background: .color(.clear)), children: [child])
                    : .group("Base", children: [child])
                base.blendMode = kind == "Pass Through" ? .passThrough : kind.contains("Multiply") ? .multiply : .normal
                (base.style, base.blendsClippedLayersAsGroup, base.blendsInteriorEffectsAsGroup) = (overlay(.screen, 0.6), groups.0, groups.1)
                let document = Document(size: Self.size, layers: [fill(Self.ground), base, clip(opacity: 0.7)])
                let color = Compositor().flatten(document).pixel(4, 2), reference = CPUComposite(document).pixel(at: IntPoint(x: 4, y: 2))
                #expect(simd_reduce_max(simd_abs(color - reference)) < 1.5 / 255, "\(kind), \(groups): \(color), \(reference)")
                colors.append(color)
            }
            func differ(_ a: Int, _ b: Int) -> Bool { simd_distance(colors[a], colors[b]) > 0.02 }
            // In the order of `groups`: each setting with the other one off its usual value.
            #expect(differ(2, 3) && differ(1, 3), "\(kind): \(colors)")
            // A mode that doesn't need the backdrop shows a setting only together with the other one.
            #expect(differ(0, 1) == kind.contains("Multiply") && differ(0, 2) == kind.contains("Multiply"), "\(kind): \(colors)")
        }
    }

    @Test(arguments: frameBackends)
    func changingASettingRedrawsTheLayer(_ backend: String) throws {
        let context = try MetalContext(frameBackend: backend), compositor = Compositor(context: context)
        var bottom = Layer.pixels("Base", buffer: PixelBuffer(width: 280, height: 260, fill: color(Self.paint)), at: IntPoint(x: 7, y: 9))
        (bottom.blendMode, bottom.style) = (.multiply, overlay(.screen, 0.8))
        bottom.style?.innerShadow = InnerShadowEffect()
        var top = Layer(name: "Clip", content: .solidColor(color(Self.over)))
        (top.isClippingMask, top.opacity) = (true, 0.5)
        var document = Document(size: IntSize(width: 300, height: 280), layers: [Layer(name: "Ground", content: .solidColor(color(Self.ground))), bottom, top])
        let target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: 1))
        var seen: [SIMD4<Float>] = []
        for groups in Self.groups {
            document.updateLayer(bottom.id) { ($0.blendsClippedLayersAsGroup, $0.blendsInteriorEffectsAsGroup) = groups }
            let edited = try read(try compositor.renderForDisplay(document, dirty: nil, target: target), context)
            let whole = Compositor(context: context).flatten(document)
            for (x, y) in [(3, 3), (8, 10), (100, 100), (255, 255), (256, 256), (286, 100), (295, 270)] {
                #expect(simd_reduce_max(simd_abs(edited.pixel(x, y) - whole.pixel(x, y))) < 1.5 / 255, "\(groups) at \(x), \(y)")
            }
            #expect(!seen.contains { simd_distance($0, edited.pixel(100, 100)) < 0.02 }, "\(groups) changes nothing")
            seen.append(edited.pixel(100, 100))
        }
    }

    private func read(_ texture: any MTLTexture, _ context: MetalContext) throws -> PixelBuffer {
        let copy = try context.makeTexture(width: texture.width, height: texture.height, format: .rgba16Float)
        let command = try context.makeFrameCommand(label: "Read clipping")
        try ViewportComposite.copy(IntRect(x: 0, y: 0, width: copy.width, height: copy.height),
                                   from: CompositePlane(texture: texture, origin: .zero),
                                   to: CompositePlane(texture: copy, origin: .zero), command: command)
        try command.complete()
        return context.readback(copy)
    }
}
