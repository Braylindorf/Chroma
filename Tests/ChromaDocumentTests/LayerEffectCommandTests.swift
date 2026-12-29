import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

@MainActor @Suite struct LayerEffectCommandTests {
    private let canvas = IntSize(width: 64, height: 48)
    private let formats: [PixelFormat] = [.rgba8, .rgba16u, .rgba32f]

    private func session(_ layers: [Layer], format: PixelFormat, size: IntSize? = nil) -> EditorSession {
        let defaults = TestDefaults.make("layer-effect-commands")
        var document = Document(size: size ?? canvas, pixelFormat: format, layers: layers)
        document.setActiveLayer(layers.last?.id)
        return EditorSession(document: document, name: "Effects", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    }

    @Test func trimKeepsTheRenderedEdgesIncludingGroupAndMaskEffects() throws {
        for format in formats {
            var shadow = LayerStyle(), glow = LayerStyle(), stroke = LayerStyle(), overlay = LayerStyle()
            shadow.dropShadow = DropShadowEffect()
            glow.outerGlow = OuterGlowEffect()
            stroke.stroke = StrokeEffect()
            overlay.colorOverlay = ColorOverlayEffect()
            for (name, style) in [("Shadow", shadow), ("Glow", glow), ("Stroke", stroke), ("Overlay", overlay)] {
                var ink = Layer.pixels("Ink", buffer: PixelBuffer(width: 14, height: 14, fill: .white),
                                       at: IntPoint(x: 20, y: 15), format: format)
                ink.mask = LayerMask(size: IntSize(width: 10, height: 10), origin: IntPoint(x: 22, y: 17))
                var layer = name == "Glow" ? Layer.group("Group", children: [ink]) : ink
                layer.style = style
                if name == "Overlay" { layer.fillOpacity = 0 }
                let s = session([layer], format: format), before = s.document, renderer = Compositor()
                let pixels = try renderer.samplePrecise(before, in: before.bounds).colors
                var expected: IntRect?
                for i in pixels.indices where pixels[i].w > 0 {
                    expected = expected.union(IntRect(x: i % canvas.width, y: i / canvas.width, width: 1, height: 1))
                }
                let bounds = try #require(expected), note = "\(format), \(name)"
                s.trimTransparent()
                #expect(s.document.size == bounds.size, "\(note)")
                #expect(s.document.activeLayer?.style == style)
                #expect(s.history.current.name == "Trim")
                #expect(try renderer.samplePrecise(s.document, in: s.document.bounds).colors.map(\.w)
                        == renderer.samplePrecise(before, in: bounds).colors.map(\.w), "\(note)")
                s.undo()
                #expect(s.document.size == canvas && !s.isDirty)
                s.redo()
                #expect(s.document.size == bounds.size)
            }
        }
    }

    @Test func trimByColorReadsTheRenderedCorner() throws {
        var base = Layer.pixels("Corner", buffer: PixelBuffer(width: 10, height: canvas.height, fill: .black), format: .rgba8)
        base.style = LayerStyle()
        base.style?.colorOverlay = ColorOverlayEffect()
        base.fillOpacity = 0
        let document = Document(size: canvas, pixelFormat: .rgba8, layers: [base])
        let trimmed = try ImageOps.trim(document, transparent: false, renderedBounds: Compositor().trimBounds)
        #expect(trimmed.size == IntSize(width: canvas.width - 10, height: canvas.height))
    }

    @Test func effectsDefinedByTheMaskCanReachBeyondTheStoredTiles() throws {
        var ground = Layer.pixels("Ground", format: .rgba16u)
        ground.transparencyShapesLayer = false
        ground.style = LayerStyle()
        ground.style?.colorOverlay = ColorOverlayEffect()
        ground.style?.colorOverlay?.color = .black
        let blank = Layer.pixels("Blank", format: .rgba16u)
        let merge = session([ground, blank, shadowLayer(.rgba16u, mode: .multiply)], format: .rgba16u)
        #expect(merge.availability.mergeDown != nil)
        ground.mask = LayerMask(size: canvas, origin: IntPoint(x: 510, y: 5))
        ground.mask?.defaultValue = 0
        let s = session([ground], format: .rgba16u, size: IntSize(width: 1024, height: 64))
        s.trimTransparent()
        #expect(s.document.size == canvas)
        #expect(EditorSession.rasterizeReason(ground, in: s.document) == nil)
        s.rasterizeLayer(ground.id)
        #expect(s.document.activeLayer?.style == nil)
        #expect(Compositor().flatten(s.document).pixel(4, 4) == RGBA.black.premultiplied)
    }

    @Test func trimKeepsTheOffCanvasSourceOfAnOffsetShadow() throws {
        var ink = Layer.pixels("Ink", buffer: PixelBuffer(width: 4, height: 4, fill: .white),
                               at: IntPoint(x: 1010, y: 10), format: .rgba8)
        var shadow = DropShadowEffect()
        (shadow.distance, shadow.size, shadow.useGlobalLight, shadow.angle) = (20, 0, false, 180)
        ink.style = LayerStyle()
        ink.style?.dropShadow = shadow
        ink.fillOpacity = 0
        let s = session([ink], format: .rgba8, size: IntSize(width: 300_000, height: 300_000))
        s.trimTransparent()
        #expect(s.document.size == IntSize(width: 4, height: 4))
        #expect(s.document.activeLayer?.raster?.contentBounds()?.x == -20)
        #expect(try Compositor().samplePrecise(s.document, in: IntRect(x: 0, y: 0, width: 1, height: 1)).colors.first?.w == 0.75)
    }

    private func shadowLayer(_ format: PixelFormat, mode: BlendMode) -> Layer {
        var base = Layer.pixels("Base", buffer: PixelBuffer(width: canvas.width, height: canvas.height, fill: .white), format: format)
        var shadow = DropShadowEffect()
        (shadow.distance, shadow.size, shadow.layerKnocksOut, shadow.opacity, shadow.blendMode) = (0, 0, false, 1, mode)
        shadow.color = RGBA(r: 0.8, g: 0.8, b: 0.8)
        base.fillOpacity = 0
        base.style = LayerStyle()
        base.style?.dropShadow = shadow
        return base
    }

    @Test func mergingAClipKeepsTheBaseBlendAndShadow() throws {
        for format in formats {
            let ground = Layer.pixels("Ground", buffer: PixelBuffer(width: canvas.width, height: canvas.height, fill: .black), format: format)
            var clip = Layer.pixels("Clip", buffer: PixelBuffer(width: canvas.width, height: canvas.height, fill: .white), format: format)
            (clip.isClippingMask, clip.opacity) = (true, 0.25)
            var multiply = Layer.pixels("Multiply", buffer: PixelBuffer(width: canvas.width, height: canvas.height, fill: .white), format: format)
            multiply.blendMode = .multiply
            for base in [shadowLayer(format, mode: .multiply), multiply] {
                let s = session([ground, base, clip], format: format), renderer = Compositor()
                let before = try renderer.samplePrecise(s.document, in: s.document.bounds).colors
                #expect(before.first == RGBA.black.premultiplied)
                s.mergeDown()
                #expect(s.document.layers.map(\.id) == [ground.id, base.id])
                #expect(try renderer.samplePrecise(s.document, in: s.document.bounds).colors == before, "\(format), \(base.name)")
                s.undo()
                #expect(s.document.layer(clip.id) != nil && !s.isDirty)
                s.redo()
                #expect(try renderer.samplePrecise(s.document, in: s.document.bounds).colors == before)
            }
        }
    }

    @Test func mergingAfterTrimKeepsAnOffCanvasShadowSource() throws {
        for format in formats {
            var base = Layer.pixels("Base", buffer: PixelBuffer(width: 4, height: 4, fill: .white),
                                    at: IntPoint(x: 10, y: 10), format: format)
            var shadow = DropShadowEffect()
            (shadow.distance, shadow.size, shadow.useGlobalLight, shadow.angle) = (20, 0, false, 180)
            base.style = LayerStyle()
            base.style?.dropShadow = shadow
            base.fillOpacity = 0
            var clip = Layer.pixels("Clip", buffer: PixelBuffer(width: 4, height: 4, fill: .black),
                                    at: IntPoint(x: 10, y: 10), format: format)
            clip.isClippingMask = true
            let s = session([base, clip], format: format), renderer = Compositor()
            s.trimTransparent()
            let before = try renderer.samplePrecise(s.document, in: s.document.bounds).colors
            #expect(before.first?.w == 0.75)
            s.mergeDown()
            #expect(try renderer.samplePrecise(s.document, in: s.document.bounds).colors == before)
        }
    }

    @Test func mergingAClipKeepsTheBaseMaskAndFill() throws {
        for format in formats {
            let ground = Layer.pixels("Ground", buffer: PixelBuffer(width: 10, height: 10, fill: RGBA(white: 0.5)), format: format)
            var base = shadowLayer(format, mode: .multiply)
            base.fillOpacity = 0.5
            base.opacity = 0.8
            base.mask = LayerMask(size: IntSize(width: 8, height: 7), fill: 128)
            var clip = Layer.pixels("Clip", buffer: PixelBuffer(width: 6, height: 6, fill: .black), format: format)
            (clip.isClippingMask, clip.opacity) = (true, 0.5)
            let s = session([ground, base, clip], format: format), renderer = Compositor()
            let before = try renderer.samplePrecise(s.document, in: s.document.bounds).colors
            s.mergeDown()
            let after = try renderer.samplePrecise(s.document, in: s.document.bounds).colors
            #expect(s.document.layers.count == 2)
            #expect(zip(before, after).allSatisfy { abs($0.x - $1.x) < 1.0 / 255 && abs($0.w - $1.w) < 1.0 / 255 })
        }
    }

    @Test func onlyEffectsThatCanReachTheBackdropPreventMerging() {
        let ground = Layer.pixels("Ground", buffer: PixelBuffer(width: 4, height: 4, fill: .black), format: .rgba8)
        let blank = Layer.pixels("Blank", format: .rgba8)
        var base = shadowLayer(.rgba8, mode: .normal)
        var glow = LayerStyle(), stroke = LayerStyle(), overlay = LayerStyle(), bevel = LayerStyle()
        glow.outerGlow = OuterGlowEffect()
        stroke.stroke = StrokeEffect()
        stroke.stroke?.blendMode = .overlay
        overlay.colorOverlay = ColorOverlayEffect()
        overlay.colorOverlay?.blendMode = .multiply
        bevel.bevelEmboss = BevelEmbossEffect()
        for style in [glow, stroke, overlay, bevel] {
            base.style = style
            let s = session([ground, blank, base], format: .rgba8)
            #expect(s.availability.mergeDown != nil)
            s.document.updateLayer(base.id) { $0.style?.isEnabled = false }
            #expect(s.availability.mergeDown == nil)
            s.document.updateLayer(base.id) { $0.style?.isEnabled = true }
            s.document.updateLayer(ground.id) { $0.isVisible = false }
            #expect(s.availability.mergeDown == nil)
        }
        base.style = overlay
        base.fillOpacity = 1
        #expect(session([ground, blank, base], format: .rgba8).availability.mergeDown == nil)
    }

    @Test func mergeAcrossRunsRefusesAHiddenBackdropDependency() {
        let ground = Layer.pixels("Ground", buffer: PixelBuffer(width: canvas.width, height: canvas.height, fill: .black), format: .rgba8)
        let blank = Layer.pixels("Blank", format: .rgba8)
        for mode in [BlendMode.multiply, .normal] {
            let layer = shadowLayer(.rgba8, mode: mode)
            for layers in [[ground, blank, layer], [ground, layer, blank], [ground, blank, Layer.group("Group", children: [layer])],
                           [blank, layer], [ground, layer]] {
                let s = session(layers, format: .rgba8)
                let refuses = layers.count == 3 && mode == .multiply
                #expect((s.availability.mergeDown != nil) == refuses)
                s.mergeDown()
                #expect(s.isDirty != refuses)
                if refuses { #expect(s.statusMessage?.contains("Base") == true && s.history.currentIndex == 0) }
            }
        }
    }
}
