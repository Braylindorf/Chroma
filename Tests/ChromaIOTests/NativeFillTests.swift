import ChromaCore
import Foundation
import simd
import Testing
@testable import ChromaIO

/// Fill in `.chroma` for the layers where it isn't plain opacity.
@Suite struct NativeFillTests {
    /// The same file as a writer without the `content-fill` declaration stores it.
    private static func undeclared(_ file: Data) throws -> Data { try undeclared(file, "content-fill") }

    private static func undeclared(_ file: Data, _ feature: String) throws -> Data {
        let offset = Int(file.beWord(12, as: UInt64.self)), end = offset + Int(file.beWord(20, as: UInt64.self))
        var manifest = try #require(JSONSerialization.jsonObject(with: file[offset..<end]) as? [String: Any])
        #expect(manifest.removeValue(forKey: "features") as? [String] == [feature])
        let base = try #require(manifest.removeValue(forKey: "baseVersion") as? Int)
        let json = try JSONSerialization.data(withJSONObject: manifest)
        var result = Data(file.prefix(offset))
        result.replaceBE(10, with: UInt16(base))
        result.replaceBE(20, with: UInt64(json.count))
        result.append(json)
        result.append(file.suffix(from: end))
        return result
    }

    private static func features(_ file: Data) throws -> [String]? {
        let offset = Int(file.beWord(12, as: UInt64.self)), end = offset + Int(file.beWord(20, as: UInt64.self))
        return try #require(JSONSerialization.jsonObject(with: file[offset..<end]) as? [String: Any])["features"] as? [String]
    }

    private static func document(_ layer: Layer) -> Document {
        let backdrop = Layer(name: "Backdrop", content: .solidColor(RGBA(r: 0.9, g: 0.5, b: 0.2)))
        return Document(size: IntSize(width: 2, height: 1), layers: [backdrop, layer])
    }

    private static func rewritten(_ document: Document, _ change: (Data) throws -> Data = { $0 }) throws -> Document {
        var result = document
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("fill.chroma")
            try NativeDocument.write(document, to: url)
            result = try NativeDocument.read(change(Data(contentsOf: url)))
        }
        return result
    }

    @Test(arguments: [BlendMode.colorBurn, .linearBurn, .colorDodge, .linearDodge, .vividLight])
    func fillSurvivesAndAnUndeclaredFileKeepsItsLook(_ mode: BlendMode) throws {
        let color = RGBA(r: 0.3, g: 0.6, b: 0.8)
        var layer = Layer(name: "Light", content: .solidColor(color))
        (layer.blendMode, layer.opacity, layer.fillOpacity) = (mode, 0.8, 0.5)
        let document = Self.document(layer)

        let reopened = try #require(try Self.rewritten(document).layers.last)
        #expect(reopened.opacity == 0.8 && reopened.fillOpacity == 0.5)

        let old = try Self.rewritten(document, Self.undeclared)
        let folded = try #require(old.layers.last)
        #expect(folded.opacity == 0.8 * 0.5 && folded.fillOpacity == 1 && folded.blendMode == mode)
        let expected = BlendMath.composite(src: color.premultiplied, dst: SIMD4(0.9, 0.5, 0.2, 1), mode: mode, opacity: 0.4)
        let drawn = CPUComposite(old).pixel(at: .zero)
        #expect(simd_reduce_max(simd_abs(drawn - expected)) < 1e-6)
    }

    /// Stroke Emboss shapes a stroke, so without one the layer is drawn as if it had no effects.
    @Test(arguments: [false, true]) func effectsThatDrawNothingLeaveFillAlone(_ hasHiddenStroke: Bool) throws {
        var style = LayerStyle(), bevel = BevelEmbossEffect()
        bevel.style = .strokeEmboss
        style.bevelEmboss = bevel
        if hasHiddenStroke {
            style.stroke = StrokeEffect()
            style.stroke?.isEnabled = false
        }
        var burn = Layer(name: "Burn", content: .solidColor(RGBA(r: 0.5, g: 0.5, b: 0.5)))
        (burn.blendMode, burn.fillOpacity, burn.style) = (.colorBurn, 0.5, style)
        var group = Layer.group("Grade", children: [Layer(name: "Invert", content: .adjustment(.invert))])
        (group.fillOpacity, group.style) = (0.5, style)
        for (layer, expected) in [(burn, SIMD4<Float>(0.85, 0.25, 0.1, 1)), (group, SIMD4(0.5, 0.5, 0.5, 1))] {
            // An earlier writer had neither the Fill nor the effect drawing declaration.
            var earlier = layer
            earlier.style?.usesCoverageDrawing = nil
            let old = try Self.rewritten(Self.document(earlier), Self.undeclared)
            #expect(old.layers.last?.opacity == 0.5 && old.layers.last?.fillOpacity == 1)
            #expect(simd_reduce_max(simd_abs(CPUComposite(old).pixel(at: .zero) - expected)) < 1e-6)
            let reopened = try Self.rewritten(Self.document(layer)) { file in
                let expected = hasHiddenStroke ? ["content-fill", "layer-effect-drawing"] : ["content-fill"]
                let features = try Self.features(file)
                #expect(features == expected)
                return file
            }
            #expect(reopened.layers.last?.fillOpacity == 0.5)
        }
        // With the stroke the effects draw, and they apply Fill to the content before it blends.
        burn.style?.stroke = StrokeEffect()
        let drawn = try Self.rewritten(Self.document(burn)) { file in
            let features = try Self.features(file)
            #expect(features == ["layer-effect-drawing"])
            return file
        }
        #expect(drawn.layers.last?.fillOpacity == 0.5)
    }

    /// A file that doesn't declare how an overlay blends was drawn with the overlay in the layer's appearance.
    @Test func anUndeclaredOverlayKeepsItsLook() throws {
        var layer = Layer(name: "Overlay", content: .solidColor(RGBA(r: 0.5, g: 0.5, b: 0.5)))
        (layer.blendMode, layer.fillOpacity, layer.style) = (.multiply, 0.5, LayerStyle())
        layer.style?.colorOverlay = ColorOverlayEffect()
        let old = try Self.rewritten(Self.document(layer)) { try Self.undeclared($0, "layer-effect-drawing") }
        #expect(old.layers.last?.style?.usesCoverageDrawing == nil && old.layers.last?.fillOpacity == 0.5)
        #expect(try Self.rewritten(old).layers.last?.style == old.layers.last?.style)
        #expect(try Self.rewritten(Self.document(layer)).layers.last?.style == layer.style)
    }

    /// CMYK documents use Fill as opacity on every layer.
    @Test func aCMYKDocumentNeedsNoDeclaration() throws {
        var group = Layer.group("Group")
        (group.opacity, group.fillOpacity) = (0.8, 0.5)
        var document = Document(size: IntSize(width: 2, height: 1), inkFormat: .cmyk8, profile: try .generic())
        document.layers.append(group)
        let reopened = try Self.rewritten(document) { file in
            let features = try Self.features(file)
            #expect(features == nil)
            return file
        }
        #expect(reopened.layers.last?.opacity == 0.8 && reopened.layers.last?.fillOpacity == 0.5)
    }

    /// PSD keeps a fill color without its transparency, so the writer moves that into the layer.
    @Test(arguments: [BlendMode.normal, .multiply, .colorBurn, .linearBurn, .colorDodge, .linearDodge, .vividLight])
    func aTranslucentSolidColorKeepsItsLookInAPSD(_ mode: BlendMode) throws {
        var layer = Layer(name: "Light", content: .solidColor(RGBA(r: 0.2, g: 0.6, b: 0.8, a: 0.5)))
        (layer.blendMode, layer.opacity, layer.fillOpacity) = (mode, 0.8, 0.6)
        let document = Self.document(layer)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("fill.psd")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
            let difference = simd_abs(CPUComposite(try DocumentIO.read(from: url)).pixel(at: .zero) - CPUComposite(document).pixel(at: .zero))
            #expect(simd_reduce_max(difference) <= 1.5 / 255, "\(mode): \(difference)")
        }
    }

    @Test func anUndeclaredPassThroughGroupKeepsAdjustingTheImage() throws {
        var group = Layer.group("Grade", children: [Layer(name: "Invert", content: .adjustment(.invert))])
        (group.opacity, group.fillOpacity) = (0.5, 0.5)
        let document = Self.document(group), backdrop = SIMD4<Float>(0.9, 0.5, 0.2, 1)
        let reopened = try Self.rewritten(document)
        #expect(reopened.layers.last?.opacity == 0.5 && reopened.layers.last?.fillOpacity == 0.5)
        #expect(simd_reduce_max(simd_abs(CPUComposite(reopened).pixel(at: .zero) - backdrop)) < 1e-6)

        let old = try Self.rewritten(document, Self.undeclared)
        #expect(old.layers.last?.opacity == 0.25 && old.layers.last?.fillOpacity == 1)
        let expected = backdrop + (SIMD4(0.1, 0.5, 0.8, 1) - backdrop) * 0.25
        #expect(simd_reduce_max(simd_abs(CPUComposite(old).pixel(at: .zero) - expected)) < 1e-6)
    }

    @Test func fillThatIsOpacityNeedsNoDeclaration() throws {
        var layer = Layer(name: "Shade", content: .solidColor(.black))
        (layer.blendMode, layer.fillOpacity) = (.multiply, 0.5)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("plain.chroma")
            try NativeDocument.write(Self.document(layer), to: url)
            #expect(try NativeAnnotationsTests.manifest(url)["features"] == nil)
            #expect(try NativeDocument.read(Data(contentsOf: url)).layers.last?.fillOpacity == 0.5)
        }
    }
}
