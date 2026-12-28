import ChromaCore
import Foundation
import simd
import Testing
@testable import ChromaIO

/// Blend Clipped Layers as Group and Blend Interior Effects as Group in `.chroma`, PSD and PSB files.
@Suite struct BlendingGroupFileTests {
    enum File: String, CaseIterable, Sendable { case chroma, psd, psb }

    private static let groups = [(true, false), (false, false), (true, true), (false, true)]
    private static let point = IntPoint(x: 1, y: 1)

    private static func paint(_ name: String, _ color: RGBA, _ format: PixelFormat) -> Layer {
        .pixels(name, buffer: PixelBuffer(width: 4, height: 2, fill: color), format: format)
    }

    private static func document(_ groups: (Bool, Bool), _ format: PixelFormat = .rgba8, _ colors: ColorMode = .rgb, nested: Bool = true) throws -> Document {
        let gray = colors == .grayscale
        func color(_ r: Float, _ g: Float, _ b: Float) -> RGBA { gray ? RGBA(white: g) : RGBA(r: r, g: g, b: b) }
        var base = paint("Base", color(0.3, 0.55, 0.9), format), clip = paint("Clip", color(0.2, 0.9, 0.6), format)
        (base.blendMode, base.fillOpacity) = (.multiply, 0.5)
        (base.blendsClippedLayersAsGroup, base.blendsInteriorEffectsAsGroup) = groups
        var overlay = ColorOverlayEffect()
        (overlay.color, overlay.opacity, overlay.blendMode) = (color(1, 0.2, 0.4), 0.6, .screen)
        base.style = LayerStyle()
        base.style?.colorOverlay = overlay
        (clip.isClippingMask, clip.opacity) = (true, 0.7)
        var background = paint("Background", color(0.8, 0.6, 0.4), format)
        background.locks = .position
        let profile = gray && format != .rgba32f ? try WorkingColorProfile(bytes: exactFixtureICC(gray: true), origin: .embedded) : .system(.sRGB)
        var document = Document(size: IntSize(width: 4, height: 2), workingProfile: profile, pixelFormat: format,
                                layers: [background] + (nested ? [.group("Group", children: [base, clip])] : [base, clip]))
        document.colorMode = colors
        return document
    }

    private static func write(_ document: Document, _ file: File, to url: URL) throws {
        if file == .chroma { try NativeDocument.write(document, to: url) }
        else { try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url) }
    }

    private static func open(_ url: URL) throws -> (document: Document, canSaveInPlace: Bool) {
        let input = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
        return (input.document, input.canSaveInPlace)
    }

    private static func settings(_ document: Document) -> [[Bool]] {
        document.allLayers.map { [$0.blendsClippedLayersAsGroup, $0.blendsInteriorEffectsAsGroup] }
    }

    @Test(arguments: File.allCases, [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func bothSettingsReopenOnTheirOwn(_ file: File, _ format: PixelFormat) throws {
        for colors in [ColorMode.rgb, .grayscale] {
            for groups in Self.groups {
                for nested in [false, true] {
                    let document = try Self.document(groups, format, colors, nested: nested), note = "\(colors), \(groups), nested \(nested)"
                    try withIOTestDirectory { directory in
                        let url = directory.appendingPathComponent("groups.\(file.rawValue)")
                        try Self.write(document, file, to: url)
                        let (reopened, canSaveInPlace) = try Self.open(url)
                        #expect(Self.settings(reopened) == Self.settings(document) && canSaveInPlace, "\(note)")
                        let color = CPUComposite(reopened).pixel(at: Self.point), expected = CPUComposite(document).pixel(at: Self.point)
                        #expect(simd_reduce_max(simd_abs(color - expected)) < 1.5 / 255, "\(note): \(color), expected \(expected)")
                    }
                }
            }
        }
    }

    /// With Transparency Shapes Layer off an independent clip can cover the canvas beyond its base's pixels.
    @Test(arguments: ["psd", "psb"])
    func transparencyDoesNotShapeIndependentClips(_ type: String) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("clips.\(type)")
            var document = try Self.document((false, false), nested: false)
            var base = Layer.pixels("Base", buffer: PixelBuffer(width: 1, height: 1, fill: .black), format: .rgba8)
            base.blendsClippedLayersAsGroup = false
            base.fillOpacity = 0.5
            document.layers[1] = base
            document.layers[2].opacity = 1
            try Self.write(document, type == "psd" ? .psd : .psb, to: url)
            var file = try Data(contentsOf: url)
            let fill = try #require(file.range(of: Data("8BIMiOpa".utf8) + [0, 0, 0, 4]))
            file.replaceSubrange(fill.lowerBound..<(fill.upperBound + 4), with: Data("8BIMtsly".utf8) + [0, 0, 0, 4, 0, 0, 0, 0])
            try file.write(to: url)
            let input = try Self.open(url)
            #expect(input.canSaveInPlace && !input.document.layers[1].transparencyShapesLayer)
            let expected = try #require(input.document.layers[2].raster?.pixel(atDocument: Self.point))
            #expect(CPUComposite(input.document).pixel(at: Self.point) == expected)
            for format in File.allCases {
                let saved = directory.appendingPathComponent("saved.\(format.rawValue)")
                try Self.write(input.document, format, to: saved)
                let reopened = try Self.open(saved)
                #expect(!reopened.document.layers[1].transparencyShapesLayer)
                if format == .chroma {
                    let features = try NativeAnnotationsTests.manifest(saved)["features"] as? [String]
                    #expect(features?.contains("transparency-shape") == true)
                }
                #expect(CPUComposite(reopened.document).pixel(at: Self.point) == expected)
            }
        }
    }

    /// Only a layer that differs from the usual settings writes them, each in its own record.
    @Test(arguments: File.allCases)
    func theUsualSettingsAreNotWritten(_ file: File) throws {
        for groups in Self.groups {
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent("groups.\(file.rawValue)")
                try Self.write(Self.document(groups), file, to: url)
                if file == .chroma {
                    let manifest = try NativeAnnotationsTests.manifest(url), features = manifest["features"] as? [String] ?? []
                    #expect(features.contains("blending-groups") == (groups != (true, false)), "\(groups): \(features)")
                    let text = String(decoding: try JSONSerialization.data(withJSONObject: manifest), as: UTF8.self)
                    #expect(text.contains("blendsClippedLayersAsGroup") == !groups.0 && text.contains("blendsInteriorEffectsAsGroup") == groups.1)
                } else {
                    let data = try Data(contentsOf: url)
                    #expect((data.range(of: Data("8BIMclbl".utf8) + [0, 0, 0, 4, 0, 0, 0, 0]) != nil) == !groups.0, "\(groups)")
                    #expect((data.range(of: Data("8BIMinfx".utf8) + [0, 0, 0, 4, 1, 0, 0, 0]) != nil) == groups.1, "\(groups)")
                    #expect((data.range(of: Data("8BIMclbl".utf8)) == nil) == groups.0 && (data.range(of: Data("8BIMinfx".utf8)) == nil) == !groups.1)
                }
            }
        }
    }

    @Test func theSettingsNeedTheirFeature() throws {
        for groups in Self.groups.dropFirst() {
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent("groups.chroma")
                try NativeDocument.write(Self.document(groups), to: url)
                let file = try Data(contentsOf: url)
                let offset = Int(file.beWord(12, as: UInt64.self)), end = offset + Int(file.beWord(20, as: UInt64.self))
                var manifest = try #require(JSONSerialization.jsonObject(with: file[offset..<end]) as? [String: Any])
                manifest["features"] = (manifest["features"] as? [String])?.filter { $0 != "blending-groups" }
                let json = try JSONSerialization.data(withJSONObject: manifest)
                var changed = Data(file.prefix(offset))
                changed.replaceBE(20, with: UInt64(json.count))
                try (changed + json + file.suffix(from: end)).write(to: url)
                #expect { try DocumentIO.read(from: url) } throws: { "\($0)".contains("blending-groups") }
            }
        }
    }

    /// The first byte is the setting. The rest is padding, and a value the document can't hold is a loss.
    @Test(arguments: ["psd", "psb"])
    func unknownValuesRequireSaveAs(_ type: String) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("groups.\(type)")
            try Self.write(Self.document((false, true)), type == "psd" ? .psd : .psb, to: url)
            let file = try Data(contentsOf: url)
            for (key, value, expected, allowed) in [
                ("clbl", [0, 0, 0, 0], [false, true], true), ("clbl", [1, 0, 0, 0], [true, true], true),
                ("clbl", [2, 0, 0, 0], [true, true], false), ("clbl", [0, 0, 0, 1], [false, true], false),
                ("infx", [0, 0, 0, 0], [false, false], true), ("infx", [2, 0, 0, 0], [false, true], false),
                ("infx", [0, 1, 0, 0], [false, false], false)
            ] as [(String, [UInt8], [Bool], Bool)] {
                var changed = file
                let record = try #require(changed.range(of: Data("8BIM\(key)".utf8) + [0, 0, 0, 4]))
                changed.replaceSubrange(record.upperBound..<(record.upperBound + 4), with: value)
                try changed.write(to: url)
                let (document, canSaveInPlace) = try Self.open(url)
                #expect(Self.settings(document).contains(expected) && canSaveInPlace == allowed, "\(key) \(value)")
            }
        }
    }

    /// Two records that disagree say more than the document keeps, whichever value counts.
    @Test(arguments: ["psd", "psb"], ["clbl", "infx", "knko"])
    func conflictingRecordsRequireSaveAs(_ type: String, _ key: String) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("groups.\(type)")
            var document = try Self.document((false, true), nested: false)
            // The Fill and reference point records have a fixed size, so a second setting can take the place of Fill.
            document.layers[1].fillOpacity = 0.5
            if key == "knko" {
                // Only a shallow knockout in a group, without effects or clipping, saves in place.
                (document.layers[1].knockout, document.layers[1].style) = (.shallow, nil)
                document.layers = [document.layers[0], .group("Group", children: [document.layers[1]])]
            }
            try Self.write(document, type == "psd" ? .psd : .psb, to: url)
            let file = try Data(contentsOf: url)
            let setting = try #require(file.range(of: Data("8BIM\(key)".utf8) + [0, 0, 0, 4]))
            let fills = file.indices.dropLast(12).filter { file[$0..<($0 + 12)] == Data("8BIMiOpa".utf8) + [0, 0, 0, 4] }
            let fill = try #require(fills.min { abs($0 - setting.lowerBound) < abs($1 - setting.lowerBound) })
            for (first, second) in [(0, 0), (1, 1), (0, 1), (1, 0)] as [(UInt8, UInt8)] {
                var changed = file
                let offsets = [setting.lowerBound, fill].sorted()
                for (offset, value) in zip(offsets, [first, second]) {
                    changed.replaceSubrange(offset..<(offset + 16), with: Data("8BIM\(key)".utf8) + [0, 0, 0, 4, value, 0, 0, 0])
                }
                try changed.write(to: url)
                let result = try Self.open(url), layer = try #require(result.document.allLayers.first { $0.name == "Base" })
                #expect((key == "clbl" ? layer.blendsClippedLayersAsGroup : key == "infx" ? layer.blendsInteriorEffectsAsGroup : layer.knockout != .none) == (second != 0))
                #expect(result.canSaveInPlace == (first == second), "\(first), \(second)")
            }
        }
    }

    /// A CMYK document can't hold either setting. Interior effects that would blend differently aren't opened at all.
    @Test(arguments: ["psd", "psb"], [CMYKFormat.cmyk8, .cmyk16])
    func aCMYKFileKeepsNeitherSetting(_ type: String, _ format: CMYKFormat) throws {
        var document = Document(size: IntSize(width: 4, height: 2), inkFormat: format, profile: try .generic())
        document.layers[0].fillOpacity = 0.5
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("inks.\(type)")
            try PSDWriter.writeCMYK(document, options: ExportOptions(), to: url)
            let file = try Data(contentsOf: url)
            // The Fill record has the same size, so a setting can take its place.
            let fill = try #require(file.range(of: Data("8BIMiOpa".utf8) + [0, 0, 0, 4]))
            func opened(_ key: String, _ value: [UInt8]) throws -> (document: Document, canSaveInPlace: Bool) {
                var changed = file
                changed.replaceSubrange((fill.lowerBound + 4)..<(fill.lowerBound + 8), with: Data(key.utf8))
                changed.replaceSubrange(fill.upperBound..<(fill.upperBound + 4), with: value)
                try changed.write(to: url)
                return try Self.open(url)
            }
            for (key, first, allowed) in [("clbl", 1, true), ("clbl", 0, false), ("infx", 0, true)] as [(String, UInt8, Bool)] {
                let result = try opened(key, [first, 0, 0, 0])
                #expect(Self.settings(result.document) == [[true, false]] && result.canSaveInPlace == allowed, "\(key) \(first)")
            }
            #expect(throws: IOError.self) { try opened("tsly", [0, 0, 0, 0]) }
            #expect(throws: IOError.self) { try opened("infx", [1, 0, 0, 0]) }
        }
    }
}
