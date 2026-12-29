import ChromaCore
import Foundation
import simd
import Testing
@testable import ChromaIO

/// Files that don't declare the current adjustment formulas keep the look they were saved with.
@Suite struct AdjustmentFormulaTests {
    private static let color = SIMD3<Float>(0.4, 0.05, 0.1)

    private static func hue(master: Float = 0, reds: Float = 0) -> Adjustment {
        var params = HueSaturationParams()
        params.lightness = master
        params[.reds].lightness = reds
        return .hueSaturation(params)
    }

    private static func saturated(master: Float = 0, reds: Float = 0) -> Adjustment {
        var params = HueSaturationParams()
        params.saturation = master
        params[.reds].saturation = reds
        return .hueSaturation(params)
    }

    private static let inked: Adjustment = {
        var params = SelectiveColorParams()
        params.ranges[.reds] = SIMD4(-40, 20, 30, 50)
        return .selectiveColor(params)
    }()

    private static func document(_ adjustments: [Adjustment]) -> Document {
        let paint = Layer(name: "Paint", content: .solidColor(RGBA(r: color.x, g: color.y, b: color.z)))
        return Document(size: IntSize(width: 1, height: 1),
                        layers: [paint] + adjustments.map { Layer(name: $0.kind.displayName, content: .adjustment($0)) })
    }

    /// The same file as a writer without the declaration stores it.
    private static func undeclared(_ file: Data) throws -> Data {
        let offset = Int(file.beWord(12, as: UInt64.self)), end = offset + Int(file.beWord(20, as: UInt64.self))
        var manifest = try #require(JSONSerialization.jsonObject(with: file[offset..<end]) as? [String: Any])
        #expect(manifest.removeValue(forKey: "features") as? [String] == ["adjustment-formulas"])
        let base = try #require(manifest.removeValue(forKey: "baseVersion") as? Int)
        let json = try JSONSerialization.data(withJSONObject: manifest)
        var result = Data(file.prefix(offset))
        result.replaceBE(10, with: UInt16(base))
        result.replaceBE(20, with: UInt64(json.count))
        return result + json + file.suffix(from: end)
    }

    private static func file(_ document: Document) throws -> (data: Data, features: [String]?) {
        var data = Data(), features: [String]?
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("adjusted.chroma")
            try NativeDocument.write(document, to: url)
            data = try Data(contentsOf: url)
            features = try NativeAnnotationsTests.manifest(url)["features"] as? [String]
        }
        return (data, features)
    }

    private static func adjustments(_ document: Document) -> [Adjustment] {
        document.layers.compactMap { if case .adjustment(let adjustment) = $0.content { adjustment } else { nil } }
    }

    /// HSL with the lightness moved toward 1, as files without the declaration were drawn.
    private static func earlier(_ amount: Float) -> SIMD3<Float> {
        let light = (color.max() + color.min()) / 2, lifted = light + (1 - light) * amount
        let saturation = (color.max() - color.min()) / (1 - abs(2 * light - 1)), chroma = (1 - abs(2 * lifted - 1)) * saturation
        return lifted + (color - light) / (color.max() - color.min()) * chroma
    }

    @Test(arguments: [hue(master: 60), hue(reds: 60)])
    func lightnessKeepsItsLookInAnUndeclaredFile(_ adjustment: Adjustment) throws {
        let document = Self.document([adjustment])
        let (data, features) = try Self.file(document)
        #expect(features == ["adjustment-formulas"])
        #expect(Self.adjustments(try NativeDocument.read(data)) == [adjustment])

        let old = try NativeDocument.read(Self.undeclared(data))
        let drawn = CPUComposite(old).pixel(at: .zero), expected = SIMD4(Self.earlier(0.6), 1)
        #expect(simd_reduce_max(simd_abs(drawn - expected)) < 1e-5, "\(drawn) instead of \(expected)")
        #expect(simd_reduce_max(simd_abs(CPUComposite(document).pixel(at: .zero) - expected)) > 0.1)

        // It stays that way through a save, next to a layer with the current formula.
        var mixed = old
        mixed.layers.append(Layer(name: "New", content: .adjustment(adjustment)))
        let saved = try NativeDocument.read(Self.file(mixed).data)
        #expect(Self.adjustments(saved).map(\.usesEarlierFormula) == [true, false])
        #expect(try Self.file(old).features == nil)
    }

    @Test(arguments: [0, 60] as [Float], [PixelFormat.rgba16f, .rgba32f])
    func negativeContrastKeepsItsLookInAnUndeclaredFile(_ brightness: Float, _ format: PixelFormat) throws {
        let adjustment = Adjustment.brightnessContrast(.init(brightness: brightness, contrast: -40))
        let dark = Layer(name: "Paint", content: .solidColor(RGBA(r: 0, g: 0.3, b: 1)))
        let document = Document(size: IntSize(width: 1, height: 1), pixelFormat: format,
                                layers: [dark, Layer(name: "Soft", content: .adjustment(adjustment))])
        let (data, features) = try Self.file(document)
        #expect(features == ["adjustment-formulas"])
        #expect(Self.adjustments(try NativeDocument.read(data)) == [adjustment])
        #expect(CPUComposite(document).pixel(at: .zero).x == 0)

        let gain = exp2(-2.5 * brightness / 150), mid = SIMD3<Float>(0, 0.3 / (0.3 + 0.7 * gain), 1)
        let expected = SIMD4(mid + (0.5 - mid) * 0.4, 1)
        let drawn = CPUComposite(try NativeDocument.read(Self.undeclared(data))).pixel(at: .zero)
        #expect(simd_reduce_max(simd_abs(drawn - expected)) < 1e-5, "\(drawn) instead of \(expected)")
    }

    /// Every setting whose formulas differ, with the color an undeclared file showed for it over (0.4, 0.05, 0.1).
    @Test(arguments: [
        (.brightnessContrast(.init(brightness: 75, contrast: 20)), SIMD3(0.634731, 0.080503, 0.170542)),
        (saturated(master: 20), SIMD3(0.435, 0.015, 0.075)),
        (saturated(reds: 20), SIMD3(0.435, 0.015, 0.075)),
        (inked, SIMD3(0.346, 0.035, 0.07)),
    ] as [(Adjustment, SIMD3<Float>)])
    func otherSettingsKeepTheirLookInAnUndeclaredFile(_ adjustment: Adjustment, _ expected: SIMD3<Float>) throws {
        let document = Self.document([adjustment]), (data, features) = try Self.file(document)
        #expect(features == ["adjustment-formulas"])
        #expect(Self.adjustments(try NativeDocument.read(data)) == [adjustment])
        let old = try NativeDocument.read(Self.undeclared(data)), drawn = CPUComposite(old).pixel(at: .zero)
        #expect(simd_reduce_max(simd_abs(drawn - SIMD4(expected, 1))) < 1e-5, "\(drawn) instead of \(expected)")
        #expect(simd_reduce_max(simd_abs(CPUComposite(document).pixel(at: .zero) - drawn)) > 0.005)
        #expect(Self.adjustments(try NativeDocument.read(Self.file(old).data)).map(\.usesEarlierFormula) == [true])
    }

    @Test func vibranceKeepsItsOwnFormulaAlongsideOtherAdjustments() throws {
        var earlier = try JSONDecoder().decode(VibranceParams.self, from: Data(#"{"vibrance":25,"saturation":0}"#.utf8))
        #expect(earlier.usesEarlierFormula)
        var current = earlier
        current.usesEarlierFormula = false
        let doc = Self.document([.vibrance(earlier), Self.inked, .vibrance(current)])
        let reopened = try NativeDocument.read(Self.file(doc).data)
        #expect(Self.adjustments(reopened) == Self.adjustments(doc))
        #expect(DocumentIO.psdSaveLosses(in: reopened) == [.earlierFormulas])
        earlier.vibrance = -25
        #expect(DocumentIO.psdSaveLosses(in: Self.document([.vibrance(earlier)])).isEmpty)
    }

    @Test func colorizeKeepsItsOwnFormulaAlongsideOtherAdjustments() throws {
        let data = Data(#"{"colorize":true,"hue":0,"saturation":100,"lightness":0}"#.utf8)
        let old = try JSONDecoder().decode(HueSaturationParams.self, from: data)
        #expect(old.usesEarlierFormula)
        var current = old
        current.usesEarlierFormula = false
        let earlier = Adjustment.hueSaturation(old), tint = Adjustment.hueSaturation(current)
        let original = Self.document([earlier, Self.inked, tint])
        let reopened = try NativeDocument.read(Self.file(original).data)
        #expect(Self.adjustments(reopened) == [earlier, Self.inked, tint])
        #expect(DocumentIO.psdSaveLosses(in: reopened) == [.earlierFormulas])
        #expect(try Self.file(Self.document([tint])).features == ["adjustment-formulas"])
        #expect(try Self.file(Self.document([earlier])).features == nil)
        for (adjustment, red) in [(earlier, Float(0.3207)), (tint, 0.45)] {
            let drawn = CPUComposite(Self.document([adjustment])).pixel(at: .zero)
            #expect(abs(drawn.x - red) < 1e-5 && drawn.y == 0 && drawn.z == 0)
        }
    }

    @Test func settingsThatLookTheSameNeedNoDeclaration() throws {
        var shifted = HueSaturationParams(), colorize = HueSaturationParams()
        (shifted.hue, shifted.saturation, shifted[.blues].hue) = (40, -20, 12)
        (colorize.colorize, colorize.lightness) = (true, 100)
        var legacy = BrightnessContrastParams(contrast: -40)
        legacy.useLegacy = true
        var inks = SelectiveColorParams(), black = SelectiveColorParams()
        inks.ranges[.reds] = SIMD4(20, -30, 0, 0)
        black.ranges = [.neutrals: SIMD4(0, 0, 0, 40), .whites: SIMD4(10, 0, 0, 0)]
        let plain = [Adjustment.hueSaturation(shifted), .hueSaturation(colorize), .invert, .brightnessContrast(legacy),
                     .brightnessContrast(.init()), .selectiveColor(inks), .selectiveColor(black)]
        let (data, features) = try Self.file(Self.document(plain))
        #expect(features == nil)
        #expect(Self.adjustments(try NativeDocument.read(data)) == plain)
    }

    @Test(arguments: [hue(master: 60), .brightnessContrast(.init(contrast: -40)), inked])
    func aPSDWarnsThatItCannotKeepAnEarlierFormula(_ adjustment: Adjustment) {
        var earlier = adjustment
        #expect(DocumentIO.psdSaveLosses(in: Self.document([earlier])).isEmpty)
        earlier.usesEarlierFormula = true
        #expect(DocumentIO.psdSaveLosses(in: Self.document([earlier])) == [.earlierFormulas])
    }

    /// A 32-bit document with word masks needs base version 8 and a declaration of its own, next to those of its layers.
    @Test func everyDeclarationFitsInOneDocument() throws {
        let size = IntSize(width: 4, height: 1)
        func paint(_ name: String, _ color: RGBA) -> Layer {
            .pixels(name, buffer: PixelBuffer(width: 4, height: 1, fill: color), format: .rgba32f)
        }
        var background = paint("Background", .white), burn = paint("Burn", RGBA(r: 0.6, g: 0.3, b: 0.5))
        background.locks = .position
        (burn.blendMode, burn.fillOpacity, burn.knockout) = (.colorBurn, 0.5, .shallow)
        var mask = LayerMask(size: size)
        mask.setWordBuffer(GrayMask16(size: size, data: [0, 66, 32768, 8091]))
        burn.mask = mask
        var earlier = Self.hue(master: 60)
        earlier.usesEarlierFormula = true
        let layers = [background, paint("Red", RGBA(r: 0.8, g: 0.2, b: 0.1)),
                      .group("Group", children: [paint("Green", RGBA(r: 0.2, g: 0.7, b: 0.3)), burn]),
                      Layer(name: "Current", content: .adjustment(Self.hue(master: 30))), Layer(name: "Earlier", content: .adjustment(earlier))]
        let document = Document(size: size, pixelFormat: .rgba32f, layers: layers)
        let declared: Set = ["content-fill", "knockout", "adjustment-formulas", "deep-document-word-masks"]
        let reopened = try NativeDamageTests().reading(from: document) { manifest in
            #expect(Set(manifest["features"] as? [String] ?? []) == declared)
            #expect(manifest["baseVersion"] as? Int == 8)
        }
        let kept = try #require(reopened.layer(burn.id))
        #expect(kept.fillOpacity == 0.5 && kept.knockout == .shallow && kept.mask?.wordBuffer == mask.wordBuffer)
        #expect(Self.adjustments(reopened) == Self.adjustments(document))
        for x in 0..<4 {
            let point = IntPoint(x: x, y: 0)
            #expect(CPUComposite(reopened).pixel(at: point) == CPUComposite(document).pixel(at: point))
        }
        // The masks can't be read without their declaration, whatever else the file declares.
        #expect(throws: IOError.self) {
            try NativeDamageTests().reading(from: document) { $0["features"] = declared.subtracting(["deep-document-word-masks"]).sorted() }
        }
    }
}
