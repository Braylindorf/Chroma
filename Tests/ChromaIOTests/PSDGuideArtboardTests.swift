import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDGuideArtboardTests {
    private let size = IntSize(width: 12, height: 8)
    private let boardRect = IntRect(x: -2, y: 1, width: 11, height: 5)
    private let custom = RGBA(r: 1, g: 0.5, b: 0)

    @Test func readsHandWrittenGuideAndArtboardBytes() throws {
        let guideData = resource(1032, guidePayload)
        for key in ["artb", "artd", "abdd"] {
            let document = try PSDReader.read(fixture(resources: guideData, records: [
                layerRecord("End", divider: 3), layerRecord("Child"),
                layerRecord("Board", divider: 1, blocks: tagged(key, boardPayload()))
            ]))
            expectGuides(document)
            let layer = try #require(document.layers.first)
            #expect(document.layers.count == 1)
            #expect(layer.artboard == Artboard(rect: boardRect, background: .color(custom)))
            #expect(layer.blendMode == .normal)
            #expect(layer.children?.map(\.name) == ["Child"])
        }
    }

    @Test(arguments: ["psd", "psb"])
    func writesHandWrittenGuideAndArtboardBytes(ext: String) throws {
        let backgrounds: [Artboard.Background] = [.white, .black, .transparent, .color(custom)]
        let boards = backgrounds.enumerated().map { index, background in
            Layer.artboard("Board \(index + 1)", Artboard(rect: boardRect, background: background))
        }
        var document = Document(size: size, layers: boards)
        document.guides = [
            Guide(orientation: .vertical, position: -2.13),
            Guide(orientation: .horizontal, position: 20.626),
            Guide(orientation: .vertical, position: .nan),
            Guide(orientation: .horizontal, position: -.infinity),
            Guide(orientation: .horizontal, position: 67_108_864)
        ]
        let data = try written(document, ext: ext)
        #expect(data.range(of: resource(1032, guidePayload)) != nil)
        let black = (0.0, 0.0, 0.0)
        let colors = [(255.0, 255.0, 255.0), black, black, (255.0, 127.5, 0.0)]
        for (index, color) in colors.enumerated() {
            let payload = boardPayload(backgroundType: UInt32(index + 1), color: color)
            #expect(data.range(of: tagged("artb", payload)) != nil)
        }
        let reopened = try PSDReader.read(data)
        expectGuides(reopened)
        #expect(reopened.layers.compactMap(\.artboard?.background) == backgrounds)
    }

    @Test(arguments: ["psd", "psb"], ["rgb8", "rgb16", "rgb32", "gray8", "gray16", "gray32", "lab8", "lab16"])
    func roundTripAndRenderBoardEdges(ext: String, variant: String) throws {
        let mode: ColorMode = variant.hasPrefix("gray") ? .grayscale : variant.hasPrefix("lab") ? .lab : .rgb
        let depth: BitDepth = variant.hasSuffix("32") ? .thirtyTwo : variant.hasSuffix("16") ? .sixteen : .eight
        let gray = mode == .grayscale && depth != .thirtyTwo
        let profile = gray ? try WorkingColorProfile(bytes: exactFixtureICC(gray: true), origin: .embedded) : .sRGB
        let format = mode.pixelFormat(for: depth)
        let fill = mode == .grayscale ? RGBA(white: 0.375) : custom
        var paint = Layer.pixels("Paint", format: format)
        paint.withPixels { raster in
            raster.surface.fill(premultiplied: RGBA.white.premultiplied, in: IntRect(x: 0, y: 0, width: 2, height: 7))
        }
        paint.locks = [.position]
        var mask = LayerMask(size: IntSize(width: 2, height: 4))
        mask.buffer[1, 2] = 128
        paint.mask = mask
        var hidden = Layer.pixels("Hidden", format: format)
        hidden.isVisible = false
        var customBoard = Layer.artboard("Custom", Artboard(rect: IntRect(x: -2, y: 1, width: 6, height: 5),
                                                           background: .color(fill)), children: [paint, hidden])
        if case .group(var group) = customBoard.content {
            group.isExpanded = false
            customBoard.content = .group(group)
        }
        let boards = [
            customBoard,
            Layer.artboard("Empty White", Artboard(rect: IntRect(x: 4, y: 1, width: 3, height: 5))),
            Layer.artboard("Empty Black", Artboard(rect: IntRect(x: 7, y: 1, width: 3, height: 5), background: .black)),
            Layer.artboard("Empty Transparent", Artboard(rect: IntRect(x: 10, y: 1, width: 3, height: 5), background: .transparent))
        ]
        var document = Document(size: size, workingProfile: profile, pixelFormat: format, layers: boards)
        document.colorMode = mode
        document.bitDepth = depth
        document.guides = [Guide(orientation: .vertical, position: -2.125), Guide(orientation: .horizontal, position: 20.625)]
        let reopened = try PSDReader.read(written(document, ext: ext, embedProfile: true))
        #expect(reopened.colorMode == mode)
        #expect(reopened.bitDepth == depth)
        expectGuides(reopened)
        #expect(reopened.layers.map(\.name) == boards.map(\.name))
        #expect(reopened.layers.map(\.blendMode) == Array(repeating: .normal, count: boards.count))
        #expect(reopened.layers.map(\.artboard?.rect) == boards.map(\.artboard?.rect))
        #expect(reopened.layers.dropFirst().map(\.artboard?.background) == boards.dropFirst().map(\.artboard?.background))
        let savedBoard = try #require(reopened.layers.first)
        #expect(savedBoard.children?.map(\.name) == ["Paint", "Hidden"])
        #expect(savedBoard.children?.first?.locks == [.position])
        #expect(savedBoard.children?.first?.mask?.value(atDocument: IntPoint(x: 1, y: 2)) == 128)
        #expect(savedBoard.children?.last?.isVisible == false)
        guard case .group(let collapsed) = savedBoard.content,
              case .group(let expanded) = try #require(reopened.layers.last).content,
              case .color(let savedColor)? = savedBoard.artboard?.background else {
            Issue.record("The reopened layers must hold their board and group data")
            return
        }
        #expect(!collapsed.isExpanded && expanded.isExpanded && expanded.children.isEmpty)
        #expect(abs(savedColor.r - fill.r) < 0.002)
        #expect(abs(savedColor.g - fill.g) < 0.002)
        #expect(abs(savedColor.b - fill.b) < 0.002)
        let before = CPUComposite(document)
        let after = CPUComposite(reopened)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let point = IntPoint(x: x, y: y)
                let delta = after.pixel(at: point) - before.pixel(at: point)
                let tolerance: Float = mode == .lab && depth == .eight ? 0.012 : 0.003
                #expect((0..<4).allSatisfy { abs(delta[$0]) < tolerance }, "at (\(x), \(y))")
            }
        }
    }

    @Test(arguments: ["psd", "psb"])
    func keepsTheBlendModeOfABoardAndWritesPassThroughAsNormal(ext: String) throws {
        var multiply = Layer.artboard("Multiply", Artboard(rect: boardRect, background: .color(custom)))
        multiply.blendMode = .multiply
        var passThrough = Layer.artboard("Pass Through", Artboard(rect: boardRect, background: .white))
        passThrough.blendMode = .passThrough
        let document = Document(size: size, layers: [multiply, passThrough])
        let data = try written(document, ext: ext)
        #expect(data.range(of: ascii("8BIMpass")) == nil)
        let reopened = try PSDReader.read(data)
        #expect(reopened.layers.map(\.blendMode) == [.multiply, .normal])
        #expect(reopened.layers.allSatisfy { $0.artboard?.rect == boardRect })
    }

    @Test func skipsDamagedAndDuplicateGuideResources() throws {
        let valid = resource(1032, guidePayload)
        let badCount = Data(guidePayload.prefix(12)) + bytes(UInt32.max)
        let sentinel = resource(1037, bytes(UInt32(63)))
        for broken in (0..<guidePayload.count).map({ Data(guidePayload.prefix($0)) }) + [badCount] {
            let resourceBytes = resource(1032, broken)
            let skipped = try PSDReader.read(fixture(resources: resourceBytes + sentinel))
            #expect(skipped.guides.isEmpty)
            #expect(skipped.globalLight.angle == 63)
            let reopened = try PSDReader.read(fixture(resources: resourceBytes + valid + resourceBytes + valid + sentinel))
            expectGuides(reopened)
            #expect(reopened.globalLight.angle == 63)
        }
        var unknownDirection = guidePayload
        unknownDirection[20] = 9
        let reopened = try PSDReader.read(fixture(resources: resource(1032, unknownDirection)))
        #expect(reopened.guides.map(\.position) == [20.625])
        let different = resource(1032, bytes(UInt32(1), 576, 576, 1) + bytes(Int32.min) + Data([0]))
        let duplicates = try PSDReader.read(fixture(resources: valid + different + resource(1032, badCount)))
        #expect(duplicates.guides.map(\.position) == [-67_108_864])
    }

    @Test func keepsGroupsAndChildrenWhenArtboardDataIsUnusable() throws {
        let intact = boardPayload()
        let hugeCount = Data(intact.prefix(22)) + bytes(UInt32.max)
        let damaged = (0..<intact.count).map { Data(intact.prefix($0)) }
            + [boardPayload(right: 2_000_000_000), boardPayload(right: -3), boardPayload(right: .infinity), hugeCount]
        for payload in damaged {
            let layers = [
                layerRecord("End", divider: 3), layerRecord("Child"),
                layerRecord("Ordinary", divider: 2, blocks: tagged("artb", payload)),
                layerRecord("Valid End", divider: 3),
                layerRecord("Valid", divider: 1, blocks: tagged("artb", intact))
            ]
            let document = try PSDReader.read(fixture(records: layers))
            #expect(document.layers.map(\.name) == ["Ordinary", "Valid"])
            #expect(document.layers.first?.children?.map(\.name) == ["Child"])
            #expect(document.layers.first?.artboard == nil)
            #expect(document.layers.first?.blendMode == .passThrough)
            #expect(document.layers.last?.artboard != nil)
        }

        let nested = try PSDReader.read(fixture(records: [
            layerRecord("End Outer", divider: 3), layerRecord("End Inner", divider: 3),
            layerRecord("Pixel", blocks: tagged("artb", intact)),
            layerRecord("Inner", divider: 1, blocks: tagged("abdd", intact)),
            layerRecord("Outer", divider: 1, blocks: tagged("artb", intact))
        ]))
        #expect(nested.allLayers.map(\.name) == ["Outer", "Inner", "Pixel"])
        #expect(nested.allLayers.map { $0.artboard != nil } == [true, false, false])
    }

    @Test func writesOnlyValidRootArtboards() throws {
        let board = Layer.artboard("Nested", Artboard(rect: boardRect), children: [.pixels("Child")])
        let invalid = Layer.artboard("Invalid", Artboard(rect: IntRect(x: Int.max, y: 0, width: 3, height: 2)))
        let document = Document(size: size, layers: [.group("Outer", children: [board]), invalid])
        // Supply a composite without sampling the invalid in-memory geometry.
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("groups.psd")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(size: size), to: url)
            let data = try Data(contentsOf: url)
            #expect(data.range(of: ascii("8BIMartb")) == nil)
            let reopened = try DocumentIO.read(from: url)
            #expect(reopened.allLayers.map(\.name) == ["Outer", "Nested", "Child", "Invalid"])
            #expect(reopened.allLayers.allSatisfy { $0.artboard == nil })
        }
    }

    @Test func keepsCMYKRejectionForArtboardBlocks() throws {
        let data = fixture(records: [
            layerRecord("End", divider: 3), layerRecord("Board", divider: 1, blocks: tagged("artb", boardPayload()))
        ], cmyk: true)
        do {
            _ = try PSDReader.read(data)
            Issue.record("CMYK artboard blocks must retain the existing unsupported-feature error")
        } catch IOError.unsupportedFormat(let reason) {
            #expect(reason == "editable CMYK layer feature “artb”")
        }
    }

    private func expectGuides(_ document: Document) {
        #expect(document.guides.map(\.position) == [-2.125, 20.625])
        #expect(document.guides.map(\.orientation) == [.vertical, .horizontal])
    }

    private var guidePayload: Data {
        bytes(UInt32(1), 576, 576, 2) + bytes(Int32(-68)) + Data([0]) + bytes(Int32(660)) + Data([1])
    }

    private func boardPayload(right: Double = 9, backgroundType: UInt32 = 4,
                              color: (Double, Double, Double) = (255, 127.5, 0)) -> Data {
        let bounds = descriptor("classFloatRect", [
            ("Top ", double(1)), ("Left", double(-2)), ("Btom", double(6)), ("Rght", double(right))
        ])
        let rgb = descriptor("RGBC", [
            ("Rd  ", double(color.0)), ("Grn ", double(color.1)), ("Bl  ", double(color.2))
        ])
        return bytes(UInt32(16)) + descriptor("artboard", [
            ("artboardRect", ascii("Objc") + bounds),
            ("guideIndeces", ascii("VlLs") + bytes(UInt32(0))),
            ("artboardPresetName", ascii("TEXT") + bytes(UInt32(1)) + bytes(UInt16(0))),
            ("Clr ", ascii("Objc") + rgb),
            ("artboardBackgroundType", ascii("long") + bytes(backgroundType))
        ])
    }

    private func written(_ doc: Document, ext: String, embedProfile: Bool = false) throws -> Data {
        var data = Data()
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("document." + ext)
            var options = ExportOptions()
            options.embedColorProfile = embedProfile
            let composite = CPUComposite(doc)
            var flat = PixelBuffer(size: doc.size)
            for y in 0..<doc.size.height {
                for x in 0..<doc.size.width {
                    flat.setPixel(x, y, composite.pixel(at: IntPoint(x: x, y: y)))
                }
            }
            try DocumentIO.writePSD(doc, flattened: flat, options: options, to: url)
            data = try Data(contentsOf: url)
        }
        return data
    }

    private func fixture(resources: Data = Data(), records: [Data] = [], cmyk: Bool = false) -> Data {
        var file = ascii("8BPS") + bytes(UInt16(1)) + Data(count: 6)
        file += bytes(UInt16(cmyk ? 4 : 3)) + bytes(UInt32(size.height), UInt32(size.width))
        file += bytes(UInt16(8), cmyk ? 4 : 3) + bytes(UInt32(0)) + sized(resources)
        if records.isEmpty {
            file += bytes(UInt32(0))
        } else {
            var info = bytes(UInt16(records.count))
            for record in records { info += record }
            file += sized(sized(info) + bytes(UInt32(0)))
        }
        return file + bytes(UInt16(0)) + Data(count: size.width * size.height * (cmyk ? 4 : 3))
    }

    private func layerRecord(_ name: String, divider: UInt32 = 0, blocks: Data = Data()) -> Data {
        var extra = Data(count: 8) + Data([UInt8(name.utf8.count)]) + ascii(name)
        extra += Data(count: (4 - extra.count % 4) % 4)
        if divider != 0 {
            let section = bytes(divider) + (divider == 3 ? Data() : ascii("8BIMpass") + bytes(UInt32(0)))
            extra += tagged("lsct", section)
        }
        return Data(count: 18) + ascii("8BIMnorm") + Data([255, 0, 0, 0]) + sized(extra + blocks)
    }

    private func descriptor(_ type: String, _ entries: [(String, Data)]) -> Data {
        var result = bytes(UInt32(1)) + bytes(UInt16(0)) + id(type) + bytes(UInt32(entries.count))
        for (key, value) in entries { result += id(key) + value }
        return result
    }

    private func resource(_ resourceID: UInt16, _ body: Data) -> Data {
        ascii("8BIM") + bytes(resourceID, 0) + sized(body) + Data(count: body.count % 2)
    }

    private func tagged(_ key: String, _ body: Data) -> Data {
        ascii("8BIM" + key) + sized(body) + Data(count: body.count % 2)
    }

    private func id(_ value: String) -> Data {
        bytes(UInt32(value.utf8.count == 4 ? 0 : value.utf8.count)) + ascii(value)
    }

    private func double(_ value: Double) -> Data { ascii("doub") + bytes(value.bitPattern) }
    private func sized(_ value: Data) -> Data { bytes(UInt32(value.count)) + value }
    private func ascii(_ value: String) -> Data { Data(value.utf8) }

    private func bytes<T: FixedWidthInteger>(_ fields: T...) -> Data {
        var data = Data()
        for value in fields {
            for shift in stride(from: T.bitWidth - 8, through: 0, by: -8) {
                data.append(UInt8(truncatingIfNeeded: value >> shift))
            }
        }
        return data
    }
}
