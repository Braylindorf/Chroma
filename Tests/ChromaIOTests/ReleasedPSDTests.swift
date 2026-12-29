import ChromaCore
import Foundation
import simd
import Testing
@testable import ChromaIO

/// Layered PSDs without version info that carry the writer's resource prefix keep the look they were saved with.
@Suite struct ReleasedPSDTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let layer: Layer
        /// The color in 8-bit codes that the file was drawn with, over (0.8, 0.3, 0.1).
        let color: SIMD3<Float>
        /// The same above 8 bits, where 0.1 doesn't round down to 25 / 255.
        var deepColor: SIMD3<Float>? = nil
        func color(_ format: PixelFormat) -> SIMD3<Float> { format == .rgba8 ? color : deepColor ?? color }
        var testDescription: String { name }
    }

    private static let size = IntSize(width: 7, height: 3), point = IntPoint(x: 3, y: 1)
    private static let formats: [PixelFormat] = [.rgba8, .rgba16u, .rgba32f]

    private static func paint(_ name: String, _ color: RGBA, _ format: PixelFormat = .rgba8) -> Layer {
        .pixels(name, buffer: PixelBuffer(width: size.width, height: size.height, fill: color), format: format)
    }

    private static func light(_ mode: BlendMode) -> Layer {
        var layer = paint("Paint", RGBA(r: 0.2, g: 0.75, b: 0.95))
        (layer.blendMode, layer.opacity, layer.fillOpacity) = (mode, 1, 0.4)
        return layer
    }

    private static func adjustment(_ adjustment: Adjustment) -> Layer {
        Layer(name: adjustment.kind.displayName, content: .adjustment(adjustment))
    }

    private static var fills: [Case] {
        var group = Layer.group("Group", children: [adjustment(.invert)])
        group.fillOpacity = 0.4
        return [
            Case(name: "Color Burn", layer: light(.colorBurn), color: SIMD3(122, 53, 20)),
            Case(name: "Color Dodge", layer: light(.colorDodge), color: SIMD3(224, 148, 117)),
            Case(name: "Linear Dodge", layer: light(.linearDodge), color: SIMD3(224, 148, 117)),
            Case(name: "Vivid Light", layer: light(.vividLight), color: SIMD3(173, 108, 113), deepColor: SIMD3(173, 107, 117)),
            Case(name: "Pass Through", layer: group, color: SIMD3(143, 117, 107)),
        ]
    }

    private static var formulas: [Case] {
        var vibrance = VibranceParams()
        vibrance.saturation = -50
        var light = HueSaturationParams(), saturated = HueSaturationParams(), inks = SelectiveColorParams()
        light.lightness = 60
        saturated.saturation = 20
        var tint = HueSaturationParams()
        (tint.colorize, tint.hue, tint.saturation) = (true, 120, 100)
        inks.absolute = true
        inks.ranges[.reds] = SIMD4(50, -40, 10, -50)
        return [
            Case(name: "Vibrance", layer: adjustment(.vibrance(vibrance)), color: SIMD3(159, 96, 70)),
            Case(name: "Lightness", layer: adjustment(.hueSaturation(light)), color: SIMD3(243, 180, 155)),
            Case(name: "Saturation", layer: adjustment(.hueSaturation(saturated)), color: SIMD3(222, 69, 7)),
            Case(name: "Colorize", layer: adjustment(.hueSaturation(tint)), color: SIMD3(0, 218, 0)),
            Case(name: "Darker", layer: adjustment(.brightnessContrast(.init(brightness: -95, contrast: -50))), color: SIMD3(137, 80, 68)),
            Case(name: "Brighter", layer: adjustment(.brightnessContrast(.init(brightness: 75, contrast: 20))), color: SIMD3(238, 130, 43)),
            Case(name: "Selective Color", layer: adjustment(.selectiveColor(inks)), color: SIMD3(172, 166, 69)),
        ]
    }

    /// The layer above its backdrop, on its own or in a group.
    private static func document(_ layer: Layer, _ format: PixelFormat, grouped: Bool = false) -> Document {
        var layer = layer
        if let raster = layer.raster, raster.surface.format != format {
            layer.content = paint("", RGBA(r: 0.2, g: 0.75, b: 0.95), format).content
        }
        var layers = [paint("Base", RGBA(r: 0.8, g: 0.3, b: 0.1), format), layer]
        if grouped {
            var group = Layer.group("Isolated", children: layers)
            group.blendMode = .normal
            layers = [group]
        }
        return Document(size: size, pixelFormat: format, layers: layers)
    }

    private static func edited(_ document: Document) throws -> Layer {
        try #require((document.layers.last?.name == "Isolated" ? document.layers.last?.children : document.layers)?.last)
    }

    private static func written(_ document: Document, _ type: String, _ change: (Data) throws -> Data = { $0 }) throws
        -> (document: Document, canSaveInPlace: Bool) {
        var result: (Document, Bool)?
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("look." + type)
            try DocumentIO.writePSD(document, flattened: PixelBuffer(size: size), to: url)
            try change(Data(contentsOf: url)).write(to: url)
            let opened = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
            result = (opened.document, opened.canSaveInPlace)
        }
        return try #require(result)
    }

    /// `file` with its image resources, each a type and all its bytes, replaced.
    private static func resources(of file: Data, _ change: ([(id: UInt16, bytes: Data)]) -> [Data]) -> Data {
        let start = 30 + Int(file.beWord(26, as: UInt32.self)), end = start + 4 + Int(file.beWord(start, as: UInt32.self))
        var list: [(UInt16, Data)] = [], offset = start + 4
        while offset < end {
            let data = offset + 6 + (Int(file[offset + 6]) + 2) / 2 * 2, count = Int(file.beWord(data, as: UInt32.self))
            let next = data + 4 + (count + 1) / 2 * 2
            list.append((file.beWord(offset + 4, as: UInt16.self), file[offset..<next]))
            offset = next
        }
        let section = change(list).reduce(Data(), +)
        var result = Data(file[..<start])
        result.appendBE(UInt32(section.count))
        return result + section + file[end...]
    }

    /// The same file as a writer without version info stores it.
    private static func released(_ file: Data) -> Data {
        resources(of: file) { list in list.filter { $0.id != 1057 }.map(\.bytes) }
    }

    /// The same file as another writer orders its resources, without version info.
    private static func foreign(_ file: Data) -> Data {
        resources(of: file) { list in list.filter { $0.id != 1057 }.map(\.bytes).reversed() }
    }

    private static func drawn(_ document: Document) -> SIMD3<Float> {
        let color = CPUComposite(document).pixel(at: point)
        return SIMD3(color.x, color.y, color.z) * 255
    }

    private static func usesEarlierFormula(_ layer: Layer) -> Bool {
        if case .adjustment(let adjustment) = layer.content { adjustment.usesEarlierFormula } else { false }
    }

    private static func same(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ tolerance: Float = 1.1) -> Bool {
        simd_reduce_max(simd_abs(a - b)) < tolerance
    }

    @Test(arguments: ["chroma", "psd", "psb"], [false, true])
    func updatedDrawingSurvivesSave(_ type: String, reflected: Bool) throws {
        var angle = GradientFill(style: .angle, angle: 0)
        angle.reflectedAngle = reflected
        angle.usesCoverageDrawing = nil
        var pattern = PatternFill(pattern: Pattern.builtInPresets[0], scale: 1.5)
        pattern.placement.usesPixelGrid = nil
        var layer = Layer(name: "Tile", content: .patternFill(pattern))
        layer.style = LayerStyle()
        layer.style?.usesCoverageDrawing = nil
        layer.style?.gradientOverlay = GradientOverlayEffect()
        layer.style?.gradientOverlay?.style = .angle
        layer.style?.stroke = StrokeEffect()
        layer.style?.stroke?.gradientStyle = .angle
        layer.style?.stroke?.gradient = .blackWhite
        layer.style?.patternOverlay = PatternOverlayEffect(fill: pattern)
        let top = Layer(name: "Angle", content: .gradientFill(angle))
        var doc = Document(size: Self.size, layers: [layer, top])
        let changed = doc.updateEffectsAndFills()
        try #require(changed)

        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("updated." + type)
            if type == "chroma" {
                try DocumentIO.writeNative(doc, to: url)
                let features = try NativeAnnotationsTests.manifest(url)["features"] as? [String]
                #expect(features?.contains("layer-effect-drawing") == true)
            } else {
                try DocumentIO.writePSD(doc, flattened: PixelBuffer(size: Self.size), to: url)
            }
            #expect(try Data(contentsOf: url).range(of: Data("chromaEarlierDrawing".utf8)) == nil)
            let opened = try DocumentIO.read(from: url)
            let tile = try #require(opened.layers.first)
            guard case .patternFill(let fill) = tile.content, case .gradientFill(let saved)? = opened.layers.last?.content else {
                Issue.record("Expected editable pattern and gradient fills")
                return
            }
            #expect(fill.placement.usesPixelGrid == true)
            #expect(tile.style?.patternOverlay?.fill.placement.usesPixelGrid == true)
            #expect(tile.style?.usesCoverageDrawing == true)
            #expect(tile.style?.gradientOverlay?.reverse == true)
            #expect(tile.style?.stroke?.gradient?.color(at: 0) == .white)
            #expect(saved.usesCoverageDrawing == true && saved.reflectedAngle == reflected && !saved.reverse)
            let image = CPUComposite(opened)
            #expect((image.pixel(at: .init(x: 3, y: 0)).x > image.pixel(at: .init(x: 3, y: 2)).x) == reflected)
        }
    }

    @Test(arguments: ["psd", "psb"])
    func mixedEffectAndFillDrawing(_ type: String) throws {
        var layer = Layer(name: "New", content: .gradientFill(GradientFill(style: .reflected, angle: 0)))
        var style = LayerStyle()
        style.stroke = StrokeEffect()
        layer.style = style
        let source = Document(size: Self.size, layers: [layer])
        let key = Data("chromaEarlierDrawing".utf8)
        func check(_ document: Document, _ expected: [Bool?]) throws {
            #expect(document.layers.count == expected.count)
            for (layer, current) in zip(document.layers, expected) {
                let style = try #require(layer.style)
                #expect(style.usesCoverageDrawing == current)
                guard case .gradientFill(let fill) = layer.content else {
                    Issue.record("Expected editable gradient fill")
                    return
                }
                #expect(fill.usesCoverageDrawing == current)
            }
        }
        let fresh = try Self.written(source, type) { file in
            #expect(file.range(of: key) == nil)
            #expect(file.range(of: Data("chromaCoverageDrawing".utf8)) == nil)
            return file
        }
        try check(fresh.document, [true])
        let old = try Self.written(source, type, Self.released).document
        try check(old, [nil])
        let copy = try Self.written(old, type) { file in
            #expect(file.range(of: key) != nil)
            return file
        }
        try check(copy.document, [nil])

        // A different writer can retain private fields from a Chroma file.
        let originalName = try #require("Chroma".data(using: .utf16BigEndian))
        let foreignName = try #require("Editor".data(using: .utf16BigEndian))
        let foreign = try Self.written(old, type) { file in
            Self.resources(of: file) { list in
                #expect(list.contains { $0.id == 1057 && $0.bytes.range(of: originalName) != nil })
                return list.reversed().map { item in
                    var bytes = item.bytes
                    if item.id == 1057, let name = bytes.range(of: originalName) {
                        bytes.replaceSubrange(name, with: foreignName)
                    }
                    return bytes
                }
            }
        }
        try check(foreign.document, [true])

        var earlier = try Self.edited(old)
        earlier.name = "Earlier"
        let mixed = Document(size: Self.size, layers: [earlier, layer])
        try check(Self.written(mixed, type).document, [nil, true])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("mixed.chroma")
            var native = mixed
            native.layers.append(Self.light(.colorDodge))
            native.layers.append(Self.adjustment(.brightnessContrast(.init(brightness: 10))))
            try DocumentIO.writeNative(native, to: url)
            let features = try NativeAnnotationsTests.manifest(url)["features"] as? [String]
            #expect(features == ["content-fill", "adjustment-formulas", "gradient-fills", "layer-effect-drawing"])
            let opened = try DocumentIO.read(from: url)
            try check(Document(size: Self.size, layers: Array(opened.layers.prefix(2))), [nil, true])
        }
    }

    /// The pattern's own record carries its sampling, so an earlier overlay keeps it beside current effects.
    @Test(arguments: ["psd", "psb"])
    func mixedPatternSampling(_ type: String) throws {
        var bytes = Data()
        for i in 0..<20 { bytes.append(contentsOf: [UInt8(i * 13), UInt8(255 - i * 9), UInt8(i * 97 % 256), 255]) }
        let tile = Pattern(name: "Noise", width: 5, height: 4, rgba8: bytes)
        let turn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(Self.size.height), ty: 0)
        let fills = [PatternFill(pattern: tile, scale: 0.75, angle: 30, offset: SIMD2(2, 1)),
                     PatternFill(pattern: tile, scale: 1.5, angle: 0, offset: SIMD2(1, 3)).applying(turn)]
        let key = Data("chromaEarlierDrawing".utf8)
        for fill in fills {
            for overlay in [false, true] {
                var layer = Layer(name: "Pattern", content: overlay ? .solidColor(.white) : .patternFill(fill))
                if overlay {
                    layer.style = LayerStyle()
                    layer.style?.patternOverlay = PatternOverlayEffect(fill: fill)
                }
                func placement(_ document: Document) throws -> PatternFill {
                    let opened = try #require(document.layers.first)
                    if case .patternFill(let fill) = opened.content { return fill }
                    return try #require(opened.style?.patternOverlay?.fill)
                }
                let source = Document(size: Self.size, layers: [layer])
                let fresh = try Self.written(source, type) { file in
                    #expect(file.range(of: key) == nil)
                    return file
                }.document
                #expect(try placement(fresh).placement.usesPixelGrid == true)
                let old = try Self.written(source, type, Self.released).document
                #expect(try placement(old).placement.usesPixelGrid == nil)
                let copy = try Self.written(old, type) { file in
                    #expect(file.range(of: key) != nil)
                    return file
                }.document
                #expect(try placement(copy).placement.usesPixelGrid == nil)
                #expect(try placement(Self.written(old, type, Self.foreign).document).placement.usesPixelGrid == true)
                let a = CPUComposite(source), b = CPUComposite(fresh), c = CPUComposite(old), d = CPUComposite(copy)
                var moved = false
                for y in 0..<Self.size.height {
                    for x in 0..<Self.size.width {
                        let point = IntPoint(x: x, y: y)
                        expectPixel(b.pixel(at: point), a.pixel(at: point), tolerance: 0.0001)
                        expectPixel(d.pixel(at: point), c.pixel(at: point), tolerance: 0.0001)
                        if simd_reduce_max(simd_abs(a.pixel(at: point) - c.pixel(at: point))) > 0.02 { moved = true }
                    }
                }
                #expect(moved)
            }
        }
    }

    @Test(arguments: ["psd", "psb"], formats)
    func fillBecomesOpacity(_ type: String, _ format: PixelFormat) throws {
        for item in Self.fills {
            for grouped in [false, true] {
                let document = Self.document(item.layer, format, grouped: grouped)
                let opened = try Self.written(document, type, Self.released), layer = try Self.edited(opened.document)
                #expect(abs(layer.opacity - 0.4) < 1e-6 && layer.fillOpacity == 1 && layer.blendMode == item.layer.blendMode, "\(item.name)")
                #expect(Self.same(Self.drawn(opened.document), item.color(format)), "\(item.name): \(Self.drawn(opened.document))")
                #expect(opened.canSaveInPlace && DocumentIO.psdSaveLosses(in: opened.document).isEmpty)
                let copy = try Self.written(opened.document, type).document
                #expect(Self.same(Self.drawn(copy), item.color(format)), "\(item.name) saved: \(Self.drawn(copy))")
            }
        }
    }

    @Test(arguments: ["psd", "psb"], formats)
    func adjustmentsKeepTheirFormula(_ type: String, _ format: PixelFormat) throws {
        for item in Self.formulas {
            for grouped in [false, true] {
                let document = Self.document(item.layer, format, grouped: grouped)
                let opened = try Self.written(document, type, Self.released)
                #expect(Self.usesEarlierFormula(try Self.edited(opened.document)), "\(item.name)")
                #expect(Self.same(Self.drawn(opened.document), item.color(format)), "\(item.name): \(Self.drawn(opened.document))")
                // Save writes over the file only after asking, because a PSD can't say which formula it means.
                #expect(opened.canSaveInPlace)
                #expect(DocumentIO.psdSaveLosses(in: opened.document) == [.earlierFormulas])
                try withIOTestDirectory { directory in
                    let url = directory.appendingPathComponent("copy.chroma")
                    try NativeDocument.write(opened.document, to: url)
                    #expect(Self.drawn(try DocumentIO.read(from: url)) == Self.drawn(opened.document))
                }
            }
        }
    }

    @Test(arguments: ["psd", "psb"], formats)
    func otherFilesAreReadAsTheyAre(_ type: String, _ format: PixelFormat) throws {
        for item in Self.fills + Self.formulas {
            let document = Self.document(item.layer, format)
            for (writer, change) in [("current", { $0 }), ("another", Self.foreign)] as [(String, (Data) -> Data)] {
                let opened = try Self.written(document, type, change).document, layer = try Self.edited(opened)
                #expect(layer.opacity == item.layer.opacity && abs(layer.fillOpacity - item.layer.fillOpacity) < 1e-6, "\(writer) \(item.name)")
                #expect(!Self.usesEarlierFormula(layer), "\(writer) \(item.name)")
                #expect(Self.same(Self.drawn(opened), Self.drawn(document)), "\(writer) \(item.name)")
                #expect(!Self.same(Self.drawn(opened), item.color(format), 2), "\(writer) \(item.name)")
            }
        }
    }

    @Test(arguments: ["psd", "psb"])
    func releasedMaskLinkBit(type: String) throws {
        let origin = IntPoint(x: 4, y: 1)
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 2, height: 1, fill: .white), at: IntPoint(x: 3, y: 1))
        layer.mask = LayerMask(size: .init(width: 1, height: 1), origin: origin)
        for linked in [false, true] {
            // Released Chroma writers used the opposite bit. The rectangle was already absolute.
            layer.mask?.isLinked = !linked
            let doc = Document(size: Self.size, layers: [layer])
            for hasVersion in [false, true] {
                let old = try Self.written(doc, type) { file in
                    guard hasVersion else { return Self.released(file) }
                    return Self.resources(of: file) { list in
                        list.map { item in
                            var data = item.bytes
                            // Last byte of the file version, followed by one byte of alignment.
                            if item.id == 1057 { data[data.endIndex - 2] = 1 }
                            return data
                        }
                    }
                }.document
                #expect(old.activeLayer?.mask?.isLinked == linked)
                #expect(old.activeLayer?.mask?.origin == origin)
                let current = try Self.written(old, type).document
                #expect(current.activeLayer?.mask?.isLinked == linked)
                #expect(current.activeLayer?.mask?.origin == origin)
            }
        }
    }

    /// Files without version info whose look doesn't depend on it keep every setting.
    @Test func versionInfoFollowsTheResourcesThatIdentifyTheWriter() throws {
        var plain = Self.paint("Plain", .white), styled = Self.light(.colorBurn)
        (plain.blendMode, plain.fillOpacity) = (.multiply, 0.4)
        var style = LayerStyle()
        style.colorOverlay = ColorOverlayEffect()
        styled.style = style
        for type in ["psd", "psb"] {
            for layer in [plain, styled, Self.adjustment(.invert)] {
                let opened = try Self.written(Self.document(layer, .rgba8), type) { file in
                    _ = Self.resources(of: file) { list in
                        #expect(list.prefix(4).map(\.id) == [1005, 1037, 1049, 1057])
                        // Version 1, a merged image, the writer and the reader, and the version of the file.
                        #expect(list[3].bytes.dropFirst(12) == Data([0, 0, 0, 1, 1]) + Self.name("Chroma") + Self.name("Chroma") + Data([0, 0, 0, 2, 0]))
                        return []
                    }
                    return Self.released(file)
                }
                #expect(abs(try Self.edited(opened.document).fillOpacity - layer.fillOpacity) < 1e-6)
                #expect(opened.canSaveInPlace)
            }
        }
    }

    /// Every byte of the file counts toward the limit of a PSD, and a PSB has none.
    @Test func versionInfoCountsTowardTheSizeLimit() throws {
        let document = Self.document(Self.paint("Plain", .white), .rgba8), flat = PixelBuffer(size: Self.size)
        try withIOTestDirectory { directory in
            let psd = directory.appendingPathComponent("limit.psd"), psb = directory.appendingPathComponent("limit.psb")
            try DocumentIO.writePSD(document, flattened: flat, to: psd)
            let file = try Data(contentsOf: psd), info = try #require(file.range(of: Data("8BIM".utf8) + [4, 33]))
            try DocumentIO.$psdByteLimit.withValue(UInt64(file.count)) { try DocumentIO.writePSD(document, flattened: flat, to: psd) }
            for limit in [file.count - 1, info.upperBound, info.lowerBound] {
                try DocumentIO.$psdByteLimit.withValue(UInt64(limit)) {
                    #expect(throws: PSDSizeLimit.bytes) { try DocumentIO.writePSD(document, flattened: flat, to: psd) }
                    try DocumentIO.writePSD(document, flattened: flat, to: psb)
                }
                #expect(try Data(contentsOf: psd) == file)
            }
            #expect(try Data(contentsOf: psb).range(of: file[info.lowerBound..<(info.lowerBound + 54)]) != nil)
        }
    }

    private static func name(_ text: String) -> Data {
        var data = Data()
        data.appendUnicode(text)
        return data
    }

    /// CMYK documents use Fill as opacity on every layer.
    @Test func aCMYKFileKeepsItsFill() throws {
        var group = Layer.group("Group")
        group.fillOpacity = 0.4
        var document = Document(size: Self.size, inkFormat: .cmyk8, profile: try .generic())
        document.layers.append(group)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("inks.psd")
            try PSDWriter.writeCMYK(document, options: ExportOptions(), to: url)
            let layer = try #require(try PSDReader.read(Self.released(Data(contentsOf: url))).layers.last)
            #expect(layer.opacity == 1 && abs(layer.fillOpacity - 0.4) < 1e-6)
        }
    }
}
