import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

@Test func patternOverlayNativeSharesStorageAndRequiresFeature() throws {
    let pattern = Pattern(name: "Words", size: IntSize(width: 2, height: 1), words: [
        SIMD4(32769, 21012, 0, 65535), SIMD4(31312, 453, 50254, 0)
    ])
    let fill = PatternFill(pattern: pattern, scale: 0.625, angle: 14, offset: SIMD2(1, 2))
    var shaped = Layer(name: "Overlay", content: .solidColor(.white))
    var effect = PatternOverlayEffect(fill: fill)
    effect.isEnabled = false
    effect.blendMode = .multiply
    effect.opacity = 0.5
    shaped.style = LayerStyle()
    shaped.style?.patternOverlay = effect
    let live = Layer(name: "Fill", content: .patternFill(fill))
    let document = Document(size: IntSize(width: 12, height: 5), pixelFormat: .rgba16u,
                            layers: [live, .group("Group", children: [shaped])])
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("overlay.chroma")
        try DocumentIO.writeNative(document, to: url)
        let manifest = try NativeAnnotationsTests.manifest(url)
        #expect(Set(manifest["features"] as? [String] ?? []) == ["layer-effect-drawing", "pattern-fills", "pattern-overlays"])
        #expect((manifest["patterns"] as? [Any])?.count == 1)
        let opened = try DocumentIO.read(from: url)
        let restored = try #require(opened.layer(shaped.id)?.style?.patternOverlay)
        guard case .patternFill(let liveFill)? = opened.layer(live.id)?.content else {
            Issue.record("Expected a live pattern fill")
            return
        }
        #expect(restored == effect)
        #expect(restored.fill.storage === liveFill.storage)

        let bytes = try Data(contentsOf: url)
        var reader = ByteReader(bytes)
        try reader.skip(12)
        let offset = try reader.u64(), length = try reader.u64()
        let json = String(decoding: bytes[offset..<offset + length], as: UTF8.self)
        for (original, replacement) in [
            ("pattern-overlays", "cubic-shapes"),
            (#""scale":0.625"#, #""scale":100"#),
            (#""opacity":0.5"#, #""opacity":"NaN""#),
            (#""index":0"#, #""index":9999"#)
        ] {
            let changed = json.replacingOccurrences(of: original, with: replacement)
            #expect(changed != json)
            var corrupt = Data(bytes.prefix(20))
            corrupt.appendBE(UInt64(changed.utf8.count))
            corrupt.append(bytes[28..<offset])
            corrupt.append(contentsOf: changed.utf8)
            corrupt.append(bytes[(offset + length)...])
            #expect(throws: IOError.self) { try NativeDocument.read(corrupt) }
        }

        // Pixels written into the style itself would escape the table's size checks.
        let inline = String(decoding: try JSONEncoder().encode(PatternOverlayEffect(fill: fill)), as: UTF8.self)
        let smuggled = json.replacingOccurrences(of: #""style":{"#, with: #""style":{"patternOverlay":\#(inline),"#)
        try #require(smuggled != json)
        var hostile = Data(bytes.prefix(20))
        hostile.appendBE(UInt64(smuggled.utf8.count))
        hostile.append(bytes[28..<offset])
        hostile.append(contentsOf: smuggled.utf8)
        hostile.append(bytes[(offset + length)...])
        #expect(throws: IOError.self) { try NativeDocument.read(hostile) }

        var plain = document
        plain.layers = [shaped]
        try DocumentIO.writeNative(plain, to: url)
        #expect(try NativeAnnotationsTests.manifest(url)["features"] as? [String] == ["layer-effect-drawing", "pattern-overlays"])
        plain.layers[0].style?.patternOverlay = nil
        try DocumentIO.writeNative(plain, to: url)
        let legacy = try NativeAnnotationsTests.manifest(url)
        #expect(legacy["features"] == nil)
        #expect(legacy["patterns"] == nil)
    }
}

@Test(arguments: ["psd", "psb"], [PixelFormat.rgba8, .rgba16u, .rgba32f])
func patternOverlayPSDPatternReferenceAndUnreadableResource(fileExtension: String, format: PixelFormat) throws {
    let size = IntSize(width: 2, height: 1)
    let tile: Pattern = switch format {
    case .rgba16u: Pattern(name: "Words", size: size, words: [SIMD4(32769, 21012, 0, 65535), SIMD4(31312, 453, 50254, 0)])
    case .rgba32f: Pattern(name: "Floats", size: size, floatPixels: [SIMD4(2.5, -0.25, 0.125, 0.5), .zero])
    default: Pattern(name: "Bytes", width: 2, height: 1, rgba8: Data([12, 34, 56, 255, 78, 90, 123, 45]))
    }
    var overlay = PatternOverlayEffect(pattern: tile, scale: 1.5, angle: 90, offset: SIMD2(3, 4), linkWithLayer: false)
    overlay.fill = overlay.fill.applying(CGAffineTransform(scaleX: 2, y: 1))
    overlay.opacity = 0.625
    overlay.blendMode = .screen
    let bounds = IntSize(width: 11, height: 5)
    var layer = Layer.pixels("Overlay", format: format)
    layer.withPixels { $0.write(PixelBuffer(width: bounds.width, height: bounds.height, fill: .white), atDocument: .zero) }
    layer.style = LayerStyle()
    layer.style?.patternOverlay = overlay
    layer.style?.dropShadow = DropShadowEffect()
    let document = Document(size: bounds, pixelFormat: format, layers: [layer])
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("overlay.\(fileExtension)")
        try DocumentIO.writePSD(document, flattened: PixelBuffer(width: bounds.width, height: bounds.height, fill: .black), to: url)
        let bytes = try Data(contentsOf: url)
        let tag = fileExtension == "psb" ? "lmfx" : "lfx2"
        #expect(bytes.range(of: Data(("8BIM" + tag).utf8)) != nil)
        let opened = try DocumentIO.read(from: url)
        #expect(opened.layers.first?.style?.patternOverlay == overlay)
        #expect(opened.layers.first?.style?.dropShadow != nil)

        var damaged = bytes
        let resource = try #require(bytes.range(of: Data("8BIMPatt".utf8)))
        damaged.replaceSubrange((resource.lowerBound + 4)..<resource.upperBound, with: Data("XXXX".utf8))
        try damaged.write(to: url)
        let restored = try DocumentIO.read(from: url)
        #expect(restored.layers.first?.style?.patternOverlay == nil)
        #expect(restored.layers.first?.style?.dropShadow != nil)
    }
}

/// A 16-bit Grayscale file keeps the pattern's 16 bits.
@Test func patternOverlayKeepsItsDepthInGrayscalePSD() throws {
    let tile = Pattern(name: "Grays", size: IntSize(width: 2, height: 1), words: [SIMD4(32769, 32769, 32769, 65535), SIMD4(1031, 1031, 1031, 65535)])
    var layer = Layer.pixels("Overlay", buffer: PixelBuffer(width: 6, height: 4, fill: .white), format: .rgba16u)
    layer.style = LayerStyle()
    layer.style?.patternOverlay = PatternOverlayEffect(pattern: tile)
    var document = Document(size: IntSize(width: 6, height: 4), pixelFormat: .rgba16u, layers: [layer])
    document.convertColorMode(to: .grayscale, depth: .sixteen)
    let expected = try #require(document.layers.first?.style?.patternOverlay?.pattern.rgba16)
    try withIOTestDirectory { directory in
        let url = directory.appendingPathComponent("gray.psd")
        try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 6, height: 4, fill: .white), to: url)
        let opened = try DocumentIO.read(from: url)
        #expect(opened.colorMode == .grayscale)
        #expect(opened.layers.first?.style?.patternOverlay?.pattern.rgba16 == expected)
    }
}
