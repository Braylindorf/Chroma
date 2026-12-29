import ChromaCore
import CoreGraphics
import Foundation
import simd
import Testing
@testable import ChromaIO

func configuredStyle() -> LayerStyle {
    let color = RGBA(r: 0.125, g: 0.625, b: 0.875)
    let gradient = Gradient(name: "Brouillard 🎨", stops: [
        .init(location: 0, color: .black.withAlpha(0.25), midpoint: 0.3),
        .init(location: 0.375, color: color.withAlpha(0.5), midpoint: 0.66),
        .init(location: 1, color: .white)
    ])
    var drop = DropShadowEffect()
    drop.isEnabled = false
    drop.blendMode = .linearBurn
    drop.color = color
    drop.opacity = 0.625
    drop.angle = -32.25
    drop.useGlobalLight = false
    drop.distance = 12.75
    drop.spread = 0.3
    drop.size = 8.25
    drop.contour = .coneInverted
    drop.antiAliased = true
    drop.noise = 0.375
    drop.layerKnocksOut = false

    var inner = InnerShadowEffect()
    inner.isEnabled = false
    inner.blendMode = .difference
    inner.color = color
    inner.opacity = 0.25
    inner.angle = 134.5
    inner.useGlobalLight = false
    inner.distance = 4.25
    inner.choke = 0.25
    inner.size = 9.75
    inner.contour = .halfRound
    inner.antiAliased = true
    inner.noise = 0.5

    var outerGlow = OuterGlowEffect()
    outerGlow.isEnabled = false
    outerGlow.blendMode = .linearDodge
    outerGlow.color = color
    outerGlow.opacity = 0.875
    outerGlow.noise = 0.375
    outerGlow.technique = .precise
    outerGlow.spread = 0.25
    outerGlow.size = 26.5
    outerGlow.contour = .cove
    outerGlow.antiAliased = true
    outerGlow.range = 0.625
    outerGlow.jitter = 0.125

    var innerGlow = InnerGlowEffect()
    innerGlow.isEnabled = false
    innerGlow.blendMode = .colorDodge
    innerGlow.gradient = gradient
    innerGlow.opacity = 0.25
    innerGlow.noise = 0.125
    innerGlow.technique = .precise
    innerGlow.source = .center
    innerGlow.choke = 0.75
    innerGlow.size = 11.25
    innerGlow.contour = .ring
    innerGlow.antiAliased = true
    innerGlow.range = 0.875
    innerGlow.jitter = 0.25

    var bevel = BevelEmbossEffect()
    bevel.isEnabled = false
    bevel.style = .pillowEmboss
    bevel.technique = .chiselSoft
    bevel.depth = 2.75
    bevel.direction = .down
    bevel.size = 19.5
    bevel.soften = 4.5
    bevel.angle = -31.25
    bevel.altitude = 47.5
    bevel.useGlobalLight = false
    bevel.glossContour = .rollingSlope
    bevel.antiAliased = true
    bevel.highlightMode = .vividLight
    bevel.highlightColor = color
    bevel.highlightOpacity = 0.125
    bevel.shadowMode = .hardMix
    bevel.shadowColor = color
    bevel.shadowOpacity = 0.625

    var satin = SatinEffect()
    satin.isEnabled = false
    satin.blendMode = .exclusion
    satin.color = color
    satin.opacity = 0.875
    satin.angle = -25.25
    satin.distance = 6.25
    satin.size = 19.5
    satin.contour = .sawtooth
    satin.antiAliased = false
    satin.invert = false

    var overlay = ColorOverlayEffect()
    overlay.isEnabled = false
    overlay.blendMode = .subtract
    overlay.color = color
    overlay.opacity = 0.375

    var gradientOverlay = GradientOverlayEffect()
    gradientOverlay.isEnabled = false
    gradientOverlay.blendMode = .divide
    gradientOverlay.opacity = 0.625
    gradientOverlay.gradient = gradient
    gradientOverlay.reverse = true
    gradientOverlay.style = .diamond
    gradientOverlay.alignWithLayer = false
    gradientOverlay.angle = 79.5
    gradientOverlay.scale = 0.625
    gradientOverlay.dither = true

    var stroke = StrokeEffect()
    stroke.isEnabled = false
    stroke.size = 7.75
    stroke.position = .center
    stroke.blendMode = .hardLight
    stroke.opacity = 0.125
    stroke.color = color
    stroke.gradient = gradient
    stroke.gradientStyle = .reflected
    stroke.gradientAngle = -59.25

    var style = LayerStyle()
    style.isEnabled = false
    (style.dropShadow, style.innerShadow, style.outerGlow, style.innerGlow) = (drop, inner, outerGlow, innerGlow)
    (style.bevelEmboss, style.satin, style.colorOverlay) = (bevel, satin, overlay)
    (style.gradientOverlay, style.stroke) = (gradientOverlay, stroke)
    return style
}

@Suite struct LayerStyleIOTests {
    @Test func nativeVersionOneWithoutStyleFields() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("old.chroma")
            try legacyNativeFixture(minor: 0).write(to: url)
            let opened = try DocumentIO.read(from: url)
            #expect(opened.globalLight == GlobalLight())
            #expect(opened.activeLayer?.style == nil)
            #expect(opened.activeLayer?.layerMaskHidesEffects == false)
            #expect(opened.activeLayer?.vectorMaskHidesEffects == false)
            #expect(opened.activeLayer?.raster?.pixel(atDocument: .zero) == RGBA.white.premultiplied)
        }
    }

    @Test(arguments: [false, true])
    func psdStyleAndGlobalLight(sixteenBit: Bool) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("styles.psd")
            let original = PixelBuffer(width: 3, height: 2, fill: .black)
            let merged = PixelBuffer(width: 3, height: 2, fill: .white)
            var layer = Layer.pixels("Styled pixels", buffer: original)
            layer.style = configuredStyle()
            var group = Layer(name: "Styled group", content: .group(GroupContent(children: [layer])))
            var groupStyle = LayerStyle()
            groupStyle.dropShadow = DropShadowEffect()
            group.style = groupStyle
            var document = Document(size: original.size, layers: [group])
            document.globalLight.angle = 217
            document.globalLight.altitude = 46
            var options = ExportOptions()
            options.sixteenBit = sixteenBit
            try DocumentIO.writePSD(document, flattened: merged, options: options, to: url)
            let opened = try DocumentIO.read(from: url)
            let restored = try #require(opened.layers.first?.children?.first)
            #expect(restored.style == layer.style)
            #expect(opened.layers.first?.style == groupStyle)
            #expect(opened.globalLight == document.globalLight)
            #expect(restored.raster?.pixel(atDocument: .zero) == RGBA.black.premultiplied)

            var source = ByteReader(try Data(contentsOf: url))
            try source.skip(26)
            for _ in 0..<3 { try source.skip(source.u32()) }
            let depth = sixteenBit ? 16 : 8
            let planes = try PSDChannels.decode(&source, width: 3, height: 2, count: 3, depth: depth, large: false)
            #expect(planes.allSatisfy { $0.allSatisfy { $0 == 255 } })
        }
    }

    @Test(arguments: ["chroma", "psd", "psb"])
    func roundTripsIndependentMaskEffectFlags(fileExtension: String) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("Mask effects.\(fileExtension)")
            let pixels = PixelBuffer(width: 16, height: 16, fill: .white)
            let points = [CGPoint(x: 2, y: 2), CGPoint(x: 8, y: 2), CGPoint(x: 8, y: 8), CGPoint(x: 2, y: 8)]
            let vectorMask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [
                Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)
            ])))
            let layers = [true, false].map { pixelHides in
                var layer = Layer.pixels("Styled pixels", buffer: pixels)
                layer.style = LayerStyle()
                layer.style?.dropShadow = DropShadowEffect()
                layer.mask = LayerMask(size: pixels.size, fill: 128)
                layer.vectorMask = vectorMask
                layer.layerMaskHidesEffects = pixelHides
                layer.vectorMaskHidesEffects = !pixelHides
                return layer
            }
            let document = Document(size: pixels.size, layers: layers)
            if fileExtension == "chroma" {
                try DocumentIO.writeNative(document, to: url)
                let manifest = try NativeAnnotationsTests.manifest(url)
                #expect((manifest["features"] as? [String])?.contains("mask-effect-clipping") == true)
                let records = try #require(manifest["layers"] as? [[String: Any]])
                #expect(records.first?["layerMaskHidesEffects"] as? Bool == true)
                #expect(records.first?["vectorMaskHidesEffects"] == nil)
            } else {
                try DocumentIO.writePSD(document, flattened: pixels, to: url)
                let data = try Data(contentsOf: url)
                for key in ["lmgm", "vmgm"] {
                    for code: UInt8 in [0, 1] {
                        let block = Data(Array("8BIM\(key)".utf8) + [0, 0, 0, 4, code, 0, 0, 0])
                        #expect(data.range(of: block) != nil)
                    }
                }
            }
            let opened = try DocumentIO.read(from: url)
            try #require(opened.layers.count == layers.count)
            for (restored, original) in zip(opened.layers, layers) {
                #expect(restored.layerMaskHidesEffects == original.layerMaskHidesEffects)
                #expect(restored.vectorMaskHidesEffects == original.vectorMaskHidesEffects)
                #expect(restored.mask?.coverage(atDocument: .zero) == original.mask?.coverage(atDocument: .zero))
                #expect(restored.vectorMask?.bounds == vectorMask.bounds)
            }
        }
    }

    @Test func multipleEffectsAndUnlabeledContour() throws {
        let cone = PSDDescriptor(type: "ShpC", entries: [("Crv ", .list([(0, 0), (127, 255), (255, 0)].map { x, y in
            .object(PSDDescriptor(type: "CrPt", entries: [("Hrzn", .number(Double(x))), ("Vrtc", .number(Double(y)))]))
        }))])
        let first = PSDDescriptor(type: "DrSh", entries: [
            ("enab", .boolean(false)), ("Dstn", .unit("#Pxl", 21)), ("TrnS", .object(cone))
        ])
        let second = PSDDescriptor(type: "DrSh", entries: [("enab", .boolean(true)), ("Dstn", .unit("#Pxl", 99))])
        let root = PSDDescriptor(type: "null", entries: [
            ("DrSh", .object(second)), ("dropShadowMulti", .list([.object(first), .object(second)]))
        ])
        var bytes = ByteReader(Data(count: 4) + root.versionedBytes())
        let style = try PSDEffects.read(&bytes)
        #expect(style.dropShadow?.isEnabled == false)
        #expect(style.dropShadow?.distance == 21)
        #expect(style.dropShadow?.contour == .cone)
    }

    @Test func legacyShadowBlock() throws {
        let bytes = Data([
            0, 0, 0, 2, // Version and count.
            56, 66, 73, 77, 99, 109, 110, 83, 0, 0, 0, 7, 0, 0, 0, 0, 1, 0, 0,
            56, 66, 73, 77, 100, 115, 100, 119, 0, 0, 0, 41,
            0, 0, 0, 0, 0, 4, 128, 0, 0, 0, 0, 0, 255, 234, 0, 0, 0, 9, 0, 0,
            0, 0, 255, 255, 0, 0, 0, 0, 0, 0,
            56, 66, 73, 77, 109, 117, 108, 32, 1, 0, 128
        ])
        var reader = ByteReader(bytes)
        let drop = try #require(PSDLegacyEffects.read(&reader).dropShadow)
        #expect(drop.isEnabled && !drop.useGlobalLight)
        #expect(drop.size == 4.5)
        #expect(drop.angle == -22)
        #expect(drop.distance == 9)
        #expect(drop.color == RGBA(r: 1, g: 0, b: 0))
        #expect(drop.blendMode == .multiply)
        #expect(drop.opacity == 128.0 / 255)
    }
}

/// An overlay needs the declaration only where it blends with the layer on its backdrop.
@Test func overlaysDeclareHowTheyBlend() throws {
    var layer = Layer(name: "Overlay", content: .solidColor(.white))
    layer.style = LayerStyle()
    layer.style?.colorOverlay = ColorOverlayEffect()
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("overlay.chroma")
        func check(_ expected: [String], _ note: String) throws {
            try DocumentIO.writeNative(Document(size: IntSize(width: 8, height: 8), layers: [layer]), to: url)
            let style = try DocumentIO.read(from: url).layers.first?.style
            #expect(style == layer.style, "\(note)")
            let declared = try NativeAnnotationsTests.manifest(url)["features"] as? [String] ?? []
            #expect(declared == expected, "\(note)")
        }
        try check([], "Normal")
        for (mode, fill, effect) in [(BlendMode.multiply, Float(1), BlendMode.normal), (.normal, 0.5, .screen),
                                     (.normal, 1, .colorBurn), (.normal, 1, .hardMix), (.dissolve, 1, .colorBurn)] {
            (layer.blendMode, layer.fillOpacity) = (mode, fill)
            layer.style?.colorOverlay?.blendMode = effect
            layer.style?.usesCoverageDrawing = true
            try check(["layer-effect-drawing"], "\(mode), \(effect)")
            layer.style?.usesCoverageDrawing = nil
            try check([], "\(mode), \(effect), earlier drawing")
        }
    }
}

/// A PSD fill has no transparency of its own. Fill can't stand in for it where it changes the color.
@Test func aTranslucentFillWithAnOverlayKeepsItsPictureInPSD() throws {
    var layer = Layer(name: "Glow", content: .solidColor(RGBA(r: 0.4, g: 0.5, b: 0.6, a: 0.5)))
    (layer.blendMode, layer.style) = (.linearDodge, LayerStyle())
    layer.style?.patternOverlay = PatternOverlayEffect(pattern: Pattern(name: "Gray", width: 1, height: 1, rgba8: Data([128, 128, 128, 255])))
    layer.style?.patternOverlay?.blendMode = .multiply
    let ground = Layer(name: "Ground", content: .solidColor(RGBA(r: 0.2, g: 0.3, b: 0.1)))
    let document = Document(size: IntSize(width: 8, height: 8), layers: [ground, layer])
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("glow.psd")
        try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
        let reopened = try DocumentIO.read(from: url)
        let before = CPUComposite(document).pixel(at: .zero), after = CPUComposite(reopened).pixel(at: .zero)
        #expect(simd_reduce_max(simd_abs(before - after)) < 1.5 / 255, "\(before), \(after)")
    }
}

@Test(arguments: ["psd", "psb"], [PixelFormat.rgba8, .rgba16u, .rgba32f])
func aTranslucentSolidColorKeepsItsPictureInPSD(_ type: String, _ format: PixelFormat) throws {
    var pattern = PatternOverlayEffect(pattern: Pattern(name: "Teal", width: 1, height: 1, rgba8: Data([51, 153, 128, 255])))
    pattern.opacity = 0.7
    var clip = Layer(name: "Clip", content: .solidColor(RGBA(r: 0.9, g: 0.1, b: 0.4)))
    (clip.isClippingMask, clip.opacity) = (true, 0.6)
    let ground = Layer(name: "Ground", content: .solidColor(RGBA(r: 0.2, g: 0.3, b: 0.1)))
    var background = Layer.pixels("Background", buffer: PixelBuffer(width: 2, height: 2, fill: RGBA(r: 0.7, g: 0.5, b: 0.9)), format: format)
    background.locks = .position
    // One document holds a combination per group, so that a file covers many of them.
    for mode in [BlendMode.normal, .multiply, .linearDodge] {
        for effect in [nil, BlendMode.normal, .screen] {
            for knockout in [LayerKnockout.none, .shallow, .deep] {
                for clipped in [false, true] {
                    for settings in [(true, false), (false, false), (true, true), (false, true)] {
                        for fill in [Float(1), 0.4, 0] {
                            var layer = Layer(name: "Color", content: .solidColor(RGBA(r: 0.4, g: 0.5, b: 0.6, a: 0.5)))
                            (layer.blendMode, layer.fillOpacity, layer.opacity, layer.knockout) = (mode, fill, 0.8, knockout)
                            (layer.blendsClippedLayersAsGroup, layer.blendsInteriorEffectsAsGroup) = settings
                            if let effect {
                                pattern.blendMode = effect
                                layer.style = LayerStyle()
                                layer.style?.patternOverlay = pattern
                            }
                            let document = Document(size: IntSize(width: 2, height: 2), pixelFormat: format,
                                                    layers: [background, ground, layer] + (clipped ? [clip] : []))
                            #expect(DocumentIO.psdSaveLosses(in: document).isEmpty)
                            try withIOTestDirectory { directory in
                                let url = directory.appendingPathComponent("color.\(type)")
                                try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
                                let before = CPUComposite(document).pixel(at: .zero)
                                let after = CPUComposite(try DocumentIO.read(from: url)).pixel(at: .zero)
                                #expect(simd_reduce_max(simd_abs(before - after)) < 2 / 255,
                                        "\(mode), \(String(describing: effect)), \(knockout), clipped \(clipped), \(settings), Fill \(fill): \(before), \(after)")
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Without its declaration, a stroke would have another shape, however the layer blends.
@Test(arguments: [BlendMode.normal, .multiply, .screen])
func aStrokeNeedsItsDrawingFeature(_ mode: BlendMode) throws {
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("stroke.chroma")
        for (hasStroke, opens) in [(true, false), (false, true)] {
            var layer = Layer(name: "Stroke", content: .solidColor(.white))
            (layer.blendMode, layer.style) = (mode, LayerStyle())
            layer.style?.colorOverlay = ColorOverlayEffect()
            if hasStroke { layer.style?.stroke = StrokeEffect() }
            try DocumentIO.writeNative(Document(size: IntSize(width: 8, height: 8), layers: [layer]), to: url)
            let file = try Data(contentsOf: url)
            let offset = Int(file.beWord(12, as: UInt64.self)), end = offset + Int(file.beWord(20, as: UInt64.self))
            var manifest = try #require(JSONSerialization.jsonObject(with: file[offset..<end]) as? [String: Any])
            var changed = Data(file.prefix(offset))
            if let features = manifest.removeValue(forKey: "features") as? [String] {
                #expect(features == ["layer-effect-drawing"])
                changed.replaceBE(10, with: UInt16(try #require(manifest.removeValue(forKey: "baseVersion") as? Int)))
            }
            let json = try JSONSerialization.data(withJSONObject: manifest)
            changed.replaceBE(20, with: UInt64(json.count))
            try (changed + json + file.suffix(from: end)).write(to: url)
            if opens { #expect(try DocumentIO.read(from: url).layers.first?.style?.colorOverlay != nil) }
            else { #expect { try DocumentIO.read(from: url) } throws: { "\($0)".contains("missing layer-effect-drawing feature") } }
        }
    }
}

@Test func layerEffectDrawingCompatibility() throws {
    var style = LayerStyle()
    style.stroke = StrokeEffect()
    var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(style)) as? [String: Any])
    old.removeValue(forKey: "usesCoverageDrawing")
    let legacy = try JSONDecoder().decode(LayerStyle.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(legacy.usesCoverageDrawing == nil)
    let block = PSDEffects.write(style)
    var released = ByteReader(block), foreign = ByteReader(block)
    #expect(try PSDEffects.read(&released, nativeWriter: true, keepsEarlierLook: true) == legacy)
    #expect(try PSDEffects.read(&foreign) == style)
    for source in [legacy, style] {
        var encoded = ByteReader(PSDEffects.write(source))
        #expect(try PSDEffects.read(&encoded, nativeWriter: true) == source)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("drawing.chroma")
            var layer = Layer(name: "Style", content: .solidColor(.white))
            layer.style = source
            try DocumentIO.writeNative(Document(size: IntSize(width: 8, height: 8), layers: [layer]), to: url)
            let features = try NativeAnnotationsTests.manifest(url)["features"] as? [String] ?? []
            #expect(features == (source == legacy ? [] : ["layer-effect-drawing"]))
            #expect(try DocumentIO.read(from: url).layers.first?.style == source)
        }
    }
}

/// Cached PSD shapes with a transparent gradient retain their vector outline in `effectShapeMask`,
/// round-trip through `.chroma` with the `effect-shape-masks` feature, and leave opaque shapes alone.
@Test func cachedTransparentGradientShapeKeepsEffectOutlineInPSDAndNative() throws {
    let size = IntSize(width: 24, height: 24)
    let rect = Subpath(anchors: [CGPoint(x: 4, y: 4), CGPoint(x: 20, y: 4), CGPoint(x: 20, y: 20), CGPoint(x: 4, y: 20)]
        .map { PathAnchor($0) }, isClosed: true)
    let vectorMask = try #require(VectorMask(path: VectorPath(name: "Shape", subpaths: [rect])))
    let vmskBytes = try #require(try PSDPathResources.writeVectorMask(vectorMask, size: size))
    var style = LayerStyle()
    style.stroke = StrokeEffect()
    let lfx2Bytes = PSDEffects.write(style)

    func makeShapePSD(transparent: Bool) throws -> Data {
        let ramp = Gradient(stops: [
            .init(location: 0, color: RGBA(r: 1, g: 0, b: 0, a: 1)),
            .init(location: 1, color: RGBA(r: 1, g: 0, b: 0, a: transparent ? 0 : 1)),
        ])
        // Diagonal + dithered + vscg forces the cached-shape fallback just like PSD shape layers.
        var fill = GradientFill(gradient: ramp, style: .linear, angle: 45, dither: true)
        fill.gradient.smoothness = 1
        var vscg = Data("GdFl".utf8)
        vscg.append(PSDEffects.writeGradientFill(fill))

        var layerRecord = Data()
        layerRecord.appendBE(Int32(4)); layerRecord.appendBE(Int32(4))
        layerRecord.appendBE(Int32(20)); layerRecord.appendBE(Int32(20))
        layerRecord.appendBE(UInt16(4)) // A, R, G, B
        let channelData = Data([0, 0]) + Data(repeating: 128, count: 16 * 16)
        for id in [Int16(-1), 0, 1, 2] {
            layerRecord.appendBE(id)
            layerRecord.appendBE(UInt32(channelData.count))
        }
        layerRecord.append(contentsOf: "8BIMnorm".utf8)
        layerRecord.append(contentsOf: [255, 0, 0, 0])
        var extra = Data()
        extra.appendBE(UInt32(0)) // mask
        extra.appendBE(UInt32(0)) // blending ranges
        extra.append(contentsOf: [5] + Array("Shape".utf8) + [0, 0])
        func addBlock(_ tag: String, _ payload: Data) {
            extra.append(contentsOf: "8BIM".utf8)
            extra.append(contentsOf: tag.utf8)
            let padded = payload.count + (payload.count % 2)
            extra.appendBE(UInt32(padded))
            extra.append(payload)
            if payload.count % 2 != 0 { extra.append(0) }
        }
        addBlock("vscg", vscg)
        addBlock("vmsk", vmskBytes)
        addBlock("lfx2", lfx2Bytes)
        layerRecord.appendBE(UInt32(extra.count))
        layerRecord.append(extra)

        var layerInfo = Data()
        layerInfo.appendBE(Int16(1))
        layerInfo.append(layerRecord)
        for _ in 0..<4 { layerInfo.append(channelData) }
        if layerInfo.count % 2 != 0 { layerInfo.append(0) }

        var layerMaskSection = Data()
        layerMaskSection.appendBE(UInt32(layerInfo.count))
        layerMaskSection.append(layerInfo)
        layerMaskSection.appendBE(UInt32(0))

        var file = Data()
        file.append(contentsOf: "8BPS".utf8)
        file.appendBE(UInt16(1))
        file.append(Data(count: 6))
        file.appendBE(UInt16(3))
        file.appendBE(UInt32(size.height))
        file.appendBE(UInt32(size.width))
        file.appendBE(UInt16(8))
        file.appendBE(UInt16(3))
        file.appendBE(UInt32(0))
        file.appendBE(UInt32(0))
        file.appendBE(UInt32(layerMaskSection.count))
        file.append(layerMaskSection)
        file.appendBE(UInt16(0))
        file.append(Data(repeating: 255, count: size.width * size.height * 3))
        return file
    }

    let transparentResult = try PSDReader.readForEditing(makeShapePSD(transparent: true),
                                                         labProfile: { _ in .sRGB }, labConversion: .init())
    #expect(!transparentResult.canSaveInPlace)
    let shaped = try #require(transparentResult.document.layers.first)
    #expect(shaped.kind == .pixels)
    #expect(shaped.vectorMask == nil)
    #expect(shaped.effectShapeMask?.bounds == IntRect(x: 4, y: 4, width: 16, height: 16))

    // Opaque cached shapes must not attach an effectShapeMask.
    let opaqueResult = try PSDReader.readForEditing(makeShapePSD(transparent: false),
                                                    labProfile: { _ in .sRGB }, labConversion: .init())
    let opaqueLayer = try #require(opaqueResult.document.layers.first)
    #expect(opaqueLayer.kind == .pixels)
    #expect(opaqueLayer.vectorMask == nil)
    #expect(opaqueLayer.effectShapeMask == nil)

    // Native .chroma round-trips effectShapeMask with the effect-shape-masks feature and rejects undeclared usage.
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("shape-effect.chroma")
        try DocumentIO.writeNative(transparentResult.document, to: url)
        let features = try NativeAnnotationsTests.manifest(url)["features"] as? [String] ?? []
        #expect(features.contains("effect-shape-masks"))
        let reopened = try DocumentIO.read(from: url)
        #expect(reopened.layers.first?.effectShapeMask?.bounds == shaped.effectShapeMask?.bounds)
        #expect(reopened.layers.first?.vectorMask == nil)
        #expect(DocumentIO.psdSaveLosses(in: reopened) == [.omittedEffectOutlines])
        #expect(DocumentIO.psdSaveLosses(in: opaqueResult.document).isEmpty)

        let stripped = directory.appendingPathComponent("stripped.chroma")
        var data = try Data(contentsOf: url)
        let token = Data("\"effect-shape-masks\"".utf8)
        let replacement = Data("\"vector-masks\"      ".utf8)
        if let range = data.range(of: token) {
            data.replaceSubrange(range, with: replacement)
            try data.write(to: stripped)
            #expect(throws: IOError.self) { _ = try DocumentIO.read(from: stripped) }
        } else {
            Issue.record("Expected effect-shape-masks in manifest")
        }
    }
}
