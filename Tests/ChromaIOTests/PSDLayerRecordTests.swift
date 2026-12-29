import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDLayerRecordTests {
    let size = IntSize(width: 16, height: 16)

    @Test(arguments: [false, true])
    func unknownLegacyEffectsProtectTheOriginal(large: Bool) throws {
        for (key, version, blend) in [("sofi", 0, "norm"), ("sofi", 0, "????"), ("sofi", 1, "norm"), ("????", 0, "norm")] {
            var effect = Data()
            effect.appendBE(UInt32(version))
            effect.appendTag("8BIM" + blend)
            effect.append(Data(count: 10))
            effect.append(contentsOf: [255, 1])
            var block = Data([0, 0, 0, 1])
            block.appendTag("8BIM" + key)
            try block.appendSized(effect)
            let input = try open(large: large, bottom: 16, channels: [(0, Data(count: 258))],
                                 blocks: [("lrFX", block)], largeDocument: large)
            #expect(input.document.layers.first?.kind == .pixels)
            #expect(input.canSaveInPlace == (key == "sofi" && version == 0 && blend == "norm"))
        }
    }

    /// Independent layer and channel lengths, including the eight-byte PSB fields.
    func open(large: Bool = false, depth: UInt16 = 8, mode: UInt16 = 3, bottom: Int32 = 0,
              mask: Data = Data(), channels: [(Int16, Data)] = [], blocks: [(String, Data)] = [],
              resources: Data = Data(), copies: Int = 1, annotations: Bool = false,
              patterns: Data = Data(), flags: UInt8 = 8, largeDocument: Bool = false) throws -> (document: Document, canSaveInPlace: Bool) {
        func length(_ count: Int, to data: inout Data) {
            if large { data.appendBE(UInt64(count)) } else { data.appendBE(UInt32(count)) }
        }
        var extra = Data()
        try extra.appendSized(mask)
        extra.append(Data(count: 8))
        for (key, payload) in blocks {
            extra.appendTag("8BIM" + key)
            try extra.appendSized(payload)
            if payload.count % 2 == 1 { extra.append(0) }
        }
        var record = Data(count: 8)
        record.appendBE(bottom)
        record.appendBE(Int32(bottom > 0 ? size.width : 0))
        record.appendBE(UInt16(channels.count))
        for (id, bytes) in channels {
            record.appendBE(id)
            length(bytes.count, to: &record)
        }
        record.appendTag("8BIMnorm")
        record.append(contentsOf: [255, 0, flags, 0])
        try record.appendSized(extra)
        var info = Data()
        info.appendBE(UInt16(copies))
        for _ in 0..<copies { info.append(record) }
        for _ in 0..<copies {
            for (_, bytes) in channels { info.append(bytes) }
        }
        var section = Data()
        length(info.count, to: &section)
        section.append(info)
        section.appendBE(UInt32(0))
        let planes: UInt16 = mode == 1 ? 1 : mode == 4 ? 4 : 3
        section.append(patterns)
        if annotations {
            section.appendTag("8BIMAnno")
            section.appendBE(UInt32(4))
            section.appendBE(UInt32(1))
        }
        var file = Data("8BPS".utf8)
        for word: UInt16 in [large ? 2 : 1, 0, 0, 0, planes, 0, 16, 0, 16, depth, mode, 0, 0] { file.appendBE(word) }
        try file.appendSized(resources)
        length(section.count, to: &file)
        file.append(section)
        file.append(Data(count: 2 + 256 * Int(planes * depth / 8)))
        return try PSDReader.readForEditing(file, largeDocument: largeDocument, labProfile: { _ in .sRGB }, labConversion: .init())
    }

    @Test(arguments: [false, true], [false, true])
    func protectionBitsAndRecordFlags(large: Bool, transparency: Bool) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent(large ? "copy.psb" : "copy.psd")
            let native = directory.appendingPathComponent("copy.chroma")
            for bits: UInt32 in [0, 1, 7, 8, 0x8000_0000, 0x8000_0002] {
                var body = Data()
                body.appendBE(bits)
                let input = try open(large: large, bottom: 16, channels: [(0, plane(255))],
                                     blocks: [("lspf", body)], flags: transparency ? 1 : 0)
                let all = bits & 0x8000_0000 != 0
                let expected = all ? LayerLocks.all : LayerLocks(rawValue: Int(bits & 7) | (transparency ? 1 : 0))
                let layer = try #require(input.document.activeLayer)
                #expect(layer.locks == expected)
                #expect(layer.canPaint == !expected.contains(.pixels))
                #expect(layer.locks.contains(.position) == expected.contains(.position))
                #expect(input.canSaveInPlace == (!large && bits != 8))
                try DocumentIO.writeNative(input.document, to: native)
                var doc = try DocumentIO.read(from: native)
                func inspect(_ doc: Document, word: UInt32, protectsAlpha: Bool) throws {
                    try DocumentIO.writePSD(doc, flattened: PixelBuffer(size: size), to: url)
                    let data = try Data(contentsOf: url)
                    let blend = try #require(data.range(of: Data("8BIMnorm".utf8)))
                    #expect(data[blend.upperBound + 2] & 1 == (protectsAlpha ? 1 : 0))
                    if let tag = data.range(of: Data("8BIMlspf".utf8)) {
                        var record = ByteReader(data[tag.upperBound...])
                        #expect(try record.u32() == 4)
                        #expect(try record.number(UInt32.self) == word)
                    } else { #expect(word == 0) }
                }
                try inspect(doc, word: all ? bits : UInt32(expected.rawValue), protectsAlpha: expected.contains(.transparency))
                if all {
                    doc.layers[0].locks.remove(.position)
                    try inspect(doc, word: 3, protectsAlpha: true)
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func preservesTransformReferencePoint(large: Bool) throws {
        try withIOTestDirectory { directory in
            let native = directory.appendingPathComponent("copy.chroma")
            let url = directory.appendingPathComponent(large ? "copy.psb" : "copy.psd")
            for point: SIMD2<Double>? in [nil, SIMD2(8, 8), SIMD2(2.125, 1.625)] {
                var fields: [(String, Data)] = []
                if let point {
                    var bytes = Data()
                    bytes.appendBE(point.x.bitPattern)
                    bytes.appendBE(point.y.bitPattern)
                    fields.append(("fxrp", bytes))
                }
                let input = try open(large: large, bottom: 16, channels: [(0, plane(255))], blocks: fields)
                #expect(input.canSaveInPlace == !large)
                try DocumentIO.writeNative(input.document, to: native)
                var doc = try DocumentIO.read(from: native)
                doc.layers[0].name = "Renamed"
                try DocumentIO.writePSD(doc, flattened: PixelBuffer(size: size), to: url)
                let data = try Data(contentsOf: url)
                let tag = data.range(of: Data("8BIMfxrp".utf8))
                if let point {
                    var record = ByteReader(data[try #require(tag).upperBound...])
                    #expect(try record.u32() == 16)
                    #expect(try record.number(UInt64.self) == point.x.bitPattern)
                    #expect(try record.number(UInt64.self) == point.y.bitPattern)
                } else { #expect(tag == nil) }
            }
        }
    }

    func rectangle() throws -> Data {
        let anchors = [CGPoint(x: 4, y: 4), CGPoint(x: 12, y: 4), CGPoint(x: 12, y: 12), CGPoint(x: 4, y: 12)]
        let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: anchors.map { PathAnchor($0) }, isClosed: true)])
        let candidate = VectorMask(path: path)
        let vector = try #require(candidate)
        return try #require(try PSDPathResources.writeVectorMask(vector, size: size))
    }

    @Test(arguments: [false, true], [false, true])
    func maskHeadersFollowChannelIDs(large: Bool, real: Bool) throws {
        let path = try rectangle()
        for bits: UInt8 in 0...15 {
            var mask = Data(count: 8)
            mask.appendBE(Int32(1))
            mask.appendBE(Int32(2))
            mask.append(contentsOf: [0, (real ? 8 : 0) | (bits == 0 ? 0 : 16)])
            var channels: [(Int16, Data)] = [(-2, Data([0, 0, 41, 42]))]
            if real {
                mask.append(contentsOf: [2, 255])
                for edge: Int32 in [5, 6, 6, 7] { mask.appendBE(edge) }
                channels.append((-3, Data([0, 0, 211])))
            }
            if bits != 0 { mask.append(bits) }
            if bits & 1 != 0 { mask.append(64) }
            if bits & 2 != 0 { mask.appendBE(21.0.bitPattern) }
            if bits & 4 != 0 { mask.append(128) }
            if bits & 8 != 0 { mask.appendBE(10.0.bitPattern) }
            while !mask.count.isMultiple(of: 4) { mask.append(0) }
            let input = try open(large: large, mask: mask, channels: channels, blocks: [("vmsk", path), ("vmgm", Data(count: 4))])
            let layer = try #require(input.document.layers.first)
            let pixel = try #require(layer.mask)
            let vector = try #require(layer.vectorMask)
            #expect(pixel.origin == (real ? IntPoint(x: 6, y: 5) : .zero))
            #expect(pixel.isEnabled == !real)
            #expect(pixel.buffer[0, 0] == (real ? 211 : 41))
            #expect(pixel.defaultValue == (real ? 255 : 0))
            #expect(pixel.adjustments.density == (bits & 1 != 0 ? 64.0 / 255 : 1))
            #expect(vector.adjustments.density == (bits & 4 != 0 ? 128.0 / 255 : 1))
            #expect(pixel.adjustments.feather == (bits & 2 != 0 ? 42 : 0))
            #expect(vector.adjustments.feather == (bits & 8 != 0 ? 20 : 0))
            #expect(input.canSaveInPlace == (!large && !real))
        }
    }

    /// Pixel alignment rounds the origin and size independently, preserving the shape between them.
    @Test(arguments: [false, true])
    func alignedShapeKeepsFractionalVertices(large: Bool) throws {
        let anchors = [CGPoint(x: -1.25, y: 0.625), CGPoint(x: 3.125, y: 8.875), CGPoint(x: 7.5, y: 0.625)]
        let path = VectorPath(name: "Triangle", subpaths: [Subpath(anchors: anchors.map { PathAnchor($0) }, isClosed: true)])
        let vector = try #require(VectorMask(path: path))
        let mask = try #require(try PSDPathResources.writeVectorMask(vector, size: size))
        let blocks = [("SoCo", PSDAdjustments.solid(.black)), ("vmsk", mask)]
        for flag: UInt8 in [0, 1, 2] {
            let input = try open(large: large, blocks: blocks + [("sn2P", Data([0, 0, 0, flag]))])
            let clip = try #require(input.document.layers.first?.vectorMask?.affinePath)
            let expected = [CGPoint(x: -1, y: 1), CGPoint(x: 3.5, y: 9), CGPoint(x: 8, y: 1)]
            let placed = try #require(clip.subpaths.first).anchors.map(\.point)
            #expect(placed == (flag == 1 ? expected : anchors))
            #expect(!input.canSaveInPlace)
        }
        let ordinary = try open(large: large, bottom: 16, channels: [(0, plane(255))],
                                blocks: [("sn2P", Data([0, 0, 0, 1])), ("vmsk", mask)])
        let clip = try #require(ordinary.document.layers.first?.vectorMask?.affinePath)
        #expect(clip.subpaths.first?.anchors.map(\.point) == anchors)
    }

    @Test func extraMaskBytesKeepTheReadableSettings() throws {
        let mask = Data(count: 16) + Data([255, 16, 1, 64, 17, 18, 19])
        let input = try open(mask: mask, channels: [(-2, Data(count: 2))])
        #expect(input.document.layers.first?.mask?.adjustments.density == 64.0 / 255)
        #expect(!input.canSaveInPlace)
    }
}

extension PSDLayerRecordTests {
    @Test func featherUnitsAndLegacyHeader() throws {
        var mask = Data(count: 16) + Data([255, 16, 2])
        mask.appendBE(21.0.bitPattern)
        let legacy = mask + Data([0, 255]) + Data(count: 16)
        let original = try open(mask: legacy, channels: [(-2, Data(count: 2))])
        #expect(original.document.layers.first?.mask?.adjustments.feather == 21)
        #expect(original.canSaveInPlace)
        let external = try open(mask: mask, channels: [(-2, Data(count: 2))])
        #expect(external.document.layers.first?.mask?.adjustments.feather == 42)
        #expect(external.canSaveInPlace)
        var wide = Data(count: 16) + Data([255, 16, 2])
        wide.appendBE(501.0.bitPattern)
        let clipped = try open(mask: wide, channels: [(-2, Data(count: 2))])
        #expect(clipped.document.layers.first?.mask?.adjustments.feather == 1000)
        #expect(!clipped.canSaveInPlace)
        let settings = PSDMaskParameters(pixel: .init(feather: 42), vector: .init(feather: 20))
        var expected = Data([10])
        expected.appendBE(21.0.bitPattern)
        expected.appendBE(10.0.bitPattern)
        #expect(settings.encoded == expected)
    }
}

extension PSDLayerRecordTests {
    private func emptyVectorMask(fill: UInt8) -> Data {
        var mask = Data([0, 0, 0, 3, 0, 0, 0, 0, 0, 6]) + Data(count: 24)
        mask.append(contentsOf: [0, 8, 0, fill])
        mask.append(Data(count: 22))
        return mask
    }

    @Test(arguments: [false, true])
    func emptyGradientCache(large: Bool) throws {
        let fill = PSDEffects.writeGradientFill(GradientFill(gradient: .twoColor(.black, .white)))
        let channels = [Int16(-1), 0, 1, 2].map { ($0, Data(count: 2)) }
        let blocks = [("GdFl", fill), ("vmsk", emptyVectorMask(fill: 1))]
        for bottom: Int32 in [-1, 0] {
            let input = try open(large: large, bottom: bottom, channels: channels, blocks: blocks, copies: 10)
            #expect(!input.canSaveInPlace)
            #expect(input.document.layers.count == 10)
            #expect(input.document.layers.first?.kind == .gradientFill)
            #expect(CPUComposite(input.document).pixel(at: .zero).w == 1)
        }
        #expect(throws: IOError.self) { try open(large: large, bottom: -1, channels: channels) }
        #expect(throws: IOError.self) { try open(large: large, bottom: -2, channels: channels, blocks: blocks) }
        #expect(throws: IOError.self) { try open(large: large, bottom: -1, channels: [(0, Data(count: 3))], blocks: blocks) }
        #expect(throws: IOError.self) { try open(large: large, bottom: -1, channels: [(0, Data([0, 9]))], blocks: blocks) }
    }
}

extension PSDLayerRecordTests {
    @Test(arguments: [72.0, 150, 300])
    func effectLengthsAtPrintResolution(ppi: Double) throws {
        var resources = Data("8BIM".utf8)
        for word: UInt16 in [1005, 0, 0, 16, UInt16(ppi), 0, 1, 1, UInt16(ppi), 0, 1, 1] { resources.appendBE(word) }
        let shadow = PSDDescriptor(type: "DrSh", entries: [
            ("Dstn", .unit("#Pnt", 12)), ("blur", .unit("#Pxl", 9)), ("Ckmt", .unit("#Pxl", 25))
        ])
        let stroke = PSDDescriptor(type: "FrFX", entries: [("Sz  ", .unit("#Pxl", 6))])
        for multiplier in [1.0, 1.5] {
            let effects = PSDDescriptor(type: "null", entries: [
                ("Scl ", .unit("#Prc", ppi / 72 * 100 * multiplier)),
                ("FrFX", .object(stroke)), ("DrSh", .object(shadow))
            ])
            let input = try open(blocks: [("lfx2", Data(count: 4) + effects.versionedBytes())], resources: resources)
            var document = input.document
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent("style.psd")
                for pass in 0...2 {
                    let style = try #require(document.layers.first?.style)
                    #expect(abs((style.stroke?.size ?? 0) - 6 * multiplier) < 1e-6)
                    #expect(abs((style.dropShadow?.distance ?? 0) - ppi / 6 * multiplier) < 1e-6)
                    #expect(abs((style.dropShadow?.size ?? 0) - 9 * multiplier) < 1e-6)
                    #expect(style.dropShadow?.spread == 0.25)
                    if pass == 2 { break }
                    try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 16, height: 16), to: url)
                    let data = try Data(contentsOf: url)
                    let tag = try #require(data.range(of: Data("8BIMlfx2".utf8)))
                    var block = ByteReader(data[(tag.upperBound + 8)...])
                    let root = try PSDDescriptor.readVersioned(&block)
                    #expect(root.scalar("Scl ") == ppi / 72 * 100)
                    #expect(root.object("FrFX")?.scalar("Sz  ") == 6 * multiplier)
                    document = try PSDReader.read(data)
                }
            }
        }
    }
}

extension PSDLayerRecordTests {
    private func plane(_ value: UInt8) -> Data { Data(count: 2) + Data(repeating: value, count: 256) }

    @Test(arguments: [false, true])
    func vectorAndGeneratedCoverage(large: Bool) throws {
        let path = try rectangle()
        #expect(path.count == 190)
        var mask = Data(count: 8)
        mask.appendBE(Int32(16))
        mask.appendBE(Int32(16))
        mask.append(contentsOf: [0, 24, 4, 128])
        let channels: [(Int16, Data)] = [(-1, plane(255)), (0, plane(255)), (-2, plane(73))]
        for tail in [Data(), Data([0, 0]), Data([0, 1]), Data([1, 2, 3]), Data(repeating: 42, count: 26)] {
            let input = try open(large: large, bottom: 16, mask: mask, channels: channels, blocks: [("vmsk", path + tail)])
            let layer = try #require(input.document.layers.first)
            #expect(layer.mask == nil)
            #expect(layer.vectorMask?.adjustments.density == 128.0 / 255)
            let cpu = CPUComposite(input.document)
            #expect(abs(cpu.pixel(at: .zero).w - 127.0 / 255) < 0.005)
            #expect(cpu.pixel(at: IntPoint(x: 6, y: 6)).w == 1)
            #expect(input.canSaveInPlace == (!large && !tail.contains(where: { $0 != 0 })))
        }
        var disabled = path
        disabled[7] = 4
        let off = try open(large: large, bottom: 16, mask: mask, channels: channels, blocks: [("vmsk", disabled + Data(count: 2))])
        #expect(off.document.layers.first?.vectorMask?.isEnabled == false)
        #expect(CPUComposite(off.document).pixel(at: .zero).w == 1)
        var unsupported = path
        unsupported[7] = 1
        let fallback = try open(large: large, bottom: 16, mask: mask, channels: channels, blocks: [("vmsk", unsupported)])
        #expect(!fallback.canSaveInPlace)
        #expect(fallback.document.layers.first?.mask?.buffer[0, 0] == 73)
        #expect(abs(CPUComposite(fallback.document).pixel(at: .zero).w - 73.0 / 255) < 0.005)
    }

    @Test(arguments: [false, true], [UInt16(8), 16, 32])
    func uncachedSolidFill(large: Bool, depth: UInt16) throws {
        let solid = PSDAdjustments.solid(.black)
        for padding in [0, 2] {
            let path = try rectangle() + Data(count: padding)
            let channels = [Int16(-1), 0, 1, 2].map { ($0, Data(count: 2)) }
            let input = try open(large: large, depth: depth, channels: channels, blocks: [("SoCo", solid), ("vmsk", path)])
            let document = input.document
            let cpu = CPUComposite(document)
            #expect(document.layers.first?.kind == .solidColor)
            #expect(cpu.pixel(at: .zero).w == 0)
            #expect(cpu.pixel(at: IntPoint(x: 8, y: 8)) == RGBA.black.premultiplied)
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent(large ? "solid.psb" : "solid.psd")
                var preview = PixelBuffer(width: 16, height: 16)
                for y in 0..<16 {
                    for x in 0..<16 { preview.setPixel(x, y, cpu.pixel(at: IntPoint(x: x, y: y))) }
                }
                try DocumentIO.writePSD(document, flattened: preview, to: url)
                let copy = try DocumentIO.read(from: url)
                #expect(copy.layers.first?.vectorMask != nil)
                #expect(CPUComposite(copy).pixel(at: .zero).w == 0)
                #expect(CPUComposite(copy).pixel(at: IntPoint(x: 8, y: 8)) == RGBA.black.premultiplied)
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func cachedStrokeIsNotClippedByItsOwnOutline(padded: Bool, hollow: Bool) throws {
        let path = try rectangle() + Data(count: padded ? 2 : 0)
        var style = LayerStyle()
        style.dropShadow = DropShadowEffect()
        let blocks = [("vsms", path), ("vscg", Data()), ("vstk", Data()), ("lfx2", PSDEffects.write(style))]
        var alpha = plane(0)
        for y in 2..<14 {
            for x in 2..<14 where !hollow || x < 4 || y < 4 || x >= 12 || y >= 12 { alpha[2 + y * 16 + x] = 255 }
        }
        let channels: [(Int16, Data)] = [(-1, alpha), (0, plane(0)), (1, plane(0)), (2, plane(255))]
        let input = try open(bottom: 16, channels: channels, blocks: blocks)
        #expect(!input.canSaveInPlace)
        #expect(input.document.layers.first?.style?.dropShadow != nil)
        let cpu = CPUComposite(input.document)
        #expect(cpu.pixel(at: IntPoint(x: 8, y: 3)) == SIMD4<Float>(0, 0, 1, 1))
        #expect(cpu.pixel(at: IntPoint(x: 8, y: 8)).w == (hollow ? 0 : 1))
        let control = try open(bottom: 16, channels: channels, blocks: [("vmsk", path)])
        #expect(CPUComposite(control.document).pixel(at: IntPoint(x: 8, y: 3)).w == 0)
    }
}

extension PSDLayerRecordTests {
    @Test func shapeCachesAndIndependentMasks() throws {
        let path = try rectangle() + Data(count: 2)
        let solid = ("SoCo", PSDAdjustments.solid(.black))
        let gradient = ("GdFl", try linearGradient())
        let channels: [(Int16, Data)] = [(-1, plane(255)), (0, plane(0)), (1, plane(0)), (2, plane(255))]
        for fill in [solid, gradient] {
            let blocks = [fill, ("vmsk", path)]
            let cached = try open(bottom: 14, channels: channels, blocks: blocks + [stroke(enabled: true)])
            #expect(!cached.canSaveInPlace)
            #expect(CPUComposite(cached.document).pixel(at: IntPoint(x: 8, y: 8)).z == 1)
            let live = try open(bottom: 16, channels: channels, blocks: blocks + [("vmgm", Data(count: 4))])
            #expect(live.document.layers.first?.vectorMask != nil)
            #expect(CPUComposite(live.document).pixel(at: .zero).w == 0)
            let annotated = try open(blocks: blocks, annotations: true)
            #expect(!annotated.canSaveInPlace)
        }
    }

    @Test func boundedShapeWithInitialFillAndLiveVectorDensity() throws {
        var path = try rectangle()
        path[8 + 26 + 3] = 1
        let mask = Data(count: 16) + Data([255, 16, 4, 191])
        let input = try open(bottom: 14, mask: mask, channels: [(-1, plane(255)), (0, plane(0))],
                             blocks: [("SoCo", PSDAdjustments.solid(.black)), ("vmsk", path)])
        #expect(!input.canSaveInPlace)
        let cpu = CPUComposite(input.document)
        #expect(abs(cpu.pixel(at: .zero).w - 64.0 / 255) < 0.005)
        #expect(cpu.pixel(at: IntPoint(x: 8, y: 8)).w == 1)
    }
}

extension PSDLayerRecordTests {
    @Test func maskCoverageInEachLayeredMode() throws {
        for mode: UInt16 in [1, 3, 4, 9] {
            for depth: UInt16 in [8, 16, 32] where depth != 32 || mode == 1 || mode == 3 {
                let sample = depth == 32 ? Data([0, 0, 0x3f, 0x80, 0, 0]) : Data([0, 0]) + Data(repeating: 255, count: Int(depth / 8))
                var mask = Data(count: 8)
                mask.appendBE(Int32(1))
                mask.appendBE(Int32(1))
                mask.append(contentsOf: [0, 24, 0, 255])
                for edge: Int32 in [4, 4, 5, 5] { mask.appendBE(edge) }
                mask.append(10)
                mask.appendBE(4.0.bitPattern)
                mask.appendBE(2.0.bitPattern)
                mask.append(Data(count: 3))
                let colors: [Int16] = mode == 1 ? [0] : mode == 4 ? [0, 1, 2, 3] : [0, 1, 2]
                let channels: [(Int16, Data)] = colors.map { ($0, Data(count: 2)) } + [(-2, sample), (-3, sample)]
                let input = try open(depth: depth, mode: mode, mask: mask, channels: channels,
                                     blocks: [("vmsk", try rectangle() + Data(count: 2))])
                let layer = try #require(input.document.layers.first)
                #expect(layer.mask?.value(atDocument: IntPoint(x: 4, y: 4)) == 255)
                #expect(layer.mask?.adjustments.feather == 8)
                #expect(layer.vectorMask?.adjustments.feather == 4)
                #expect(layer.vectorMask?.isEnabled == true)
            }
        }
    }

    @Test func damagedGeneratedFallbackKeepsLayer() throws {
        var mask = Data(count: 8)
        mask.appendBE(Int32(16))
        mask.appendBE(Int32(16))
        mask.append(contentsOf: [255, 24, 4, 128])
        var path = try rectangle()
        path[7] = 1
        let channels: [(Int16, Data)] = [(-1, plane(255)), (0, plane(255)), (-2, Data(count: 2))]
        let input = try open(bottom: 16, mask: mask, channels: channels, blocks: [("vmsk", path)])
        #expect(!input.canSaveInPlace)
        #expect(input.document.layers.first?.raster?.pixel(atDocument: .zero).x == 1)
    }
}

extension PSDLayerRecordTests {
    @Test func damagedCacheKeepsReadableFillAndOutline() throws {
        let fill = ("GdFl", PSDEffects.writeGradientFill(GradientFill()))
        let path = try rectangle()
        let channels: [(Int16, Data)] = [(-1, Data([0, 0, 255])), (0, plane(0))]
        let input = try open(bottom: 14, channels: channels, blocks: [fill, ("vmsk", path), stroke(enabled: true)])
        #expect(!input.canSaveInPlace)
        #expect(input.document.layers.first?.kind == .gradientFill)
        #expect(input.document.layers.first?.vectorMask != nil)
        #expect(CPUComposite(input.document).pixel(at: .zero).w == 0)
    }

    @Test func parametersBeforeRealHeader() throws {
        var mask = Data(count: 16) + Data([255, 24, 1, 64, 0, 0])
        for edge: Int32 in [0, 0, 1, 1] { mask.appendBE(edge) }
        let input = try open(mask: mask, channels: [(-3, Data([0, 0, 111]))], blocks: [("vmsk", try rectangle())])
        let pixel = try #require(input.document.layers.first?.mask)
        #expect(pixel.value(atDocument: .zero) == 111)
        #expect(pixel.adjustments.density == 64.0 / 255)
    }
}

extension PSDLayerRecordTests {
    @Test(arguments: [false, true], [false, true])
    func emptyVectorMaskUsesInitialFill(large: Bool, full: Bool) throws {
        let mask = emptyVectorMask(fill: full ? 1 : 0)
        let cases: [(LayerKind, [(String, Data)])] = [
            (.pixels, []), (.solidColor, [("SoCo", PSDAdjustments.solid(.white))]), (.adjustment, [("nvrt", Data())])
        ]
        for (kind, blocks) in cases {
            let channels = [Int16(-1), 0, 1, 2].map { ($0, plane(255)) }
            let input = try open(large: large, bottom: 16, channels: channels, blocks: blocks + [("vmsk", mask)])
            #expect(!input.canSaveInPlace)
            var document = input.document
            document.layers.insert(Layer(name: "Base", content: .solidColor(.black)), at: 0)
            func check() {
                let layer = document.layers.last
                #expect(layer?.kind == kind)
                #expect(layer?.vectorMask?.path.subpaths.isEmpty == true)
                #expect(layer?.vectorMask?.path.initialFill == full)
                #expect(CPUComposite(document).pixel(at: .zero).x == (full ? 1 : 0), "\(kind)")
            }
            check()
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent(large ? "clip.psb" : "clip.psd")
                for _ in 0..<2 {
                    try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 16, height: 16, fill: full ? .white : .black), to: url)
                    let saved = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
                    #expect(saved.canSaveInPlace)
                    document = saved.document
                    check()
                }
                let native = directory.appendingPathComponent("clip.chroma")
                try DocumentIO.writeNative(document, to: native)
                document = try DocumentIO.read(from: native)
                check()
            }
        }
    }

    @Test func emptyVectorMaskNeedsAValidInitialFill() throws {
        let missing = emptyVectorMask(fill: 0).dropLast(26)
        for bytes in [missing, emptyVectorMask(fill: 2)] {
            let input = try open(bottom: 16, channels: [(-1, plane(255)), (0, plane(255))], blocks: [("vmsk", bytes)])
            #expect(!input.canSaveInPlace)
            #expect(input.document.layers.first?.vectorMask == nil)
            #expect(CPUComposite(input.document).pixel(at: .zero).w == 1)
        }
    }

    @Test func firstVectorComponentDeterminesCoverage() throws {
        let canvas = IntRect(size: size)
        var style = LayerStyle()
        style.dropShadow = DropShadowEffect()
        let group = ("lsct", Data([0, 0, 0, 1]))
        let layout = try PSDColorLayout(document: Document(size: size, layers: []), options: .init())
        let board = ("artb", PSDArtboardDescriptor.write(Artboard(rect: canvas), layout: layout))
        let cases: [[(String, Data)]] = [
            [], [("lfx2", PSDEffects.write(style))], [("nvrt", Data())], [group], [group, board],
            [("SoCo", PSDAdjustments.solid(.black))], [("vmgm", Data(count: 4))]
        ]
        for operation: UInt8 in 0...3 {
            for initial: UInt8 in 0...1 {
                var path = try rectangle()
                path[8 + 26 + 3] = initial
                path[8 + 52 + 5] = operation
                let inverted = operation == 2
                for extra in cases {
                    let input = try open(bottom: 16, channels: [(-1, plane(255)), (0, plane(255))],
                                         blocks: extra + [("vmsk", path + Data(count: 2))])
                    let layer = try #require(input.document.layers.first)
                    let mask = try #require(layer.vectorMask)
                    let area = mask.path.filledPath(in: canvas.cgRect)
                    #expect(area.contains(CGPoint(x: 1, y: 1)) == inverted)
                    #expect(area.contains(CGPoint(x: 8, y: 8)) != inverted)
                    if extra.first?.0 == "SoCo" {
                        try withIOTestDirectory { directory in
                            let url = directory.appendingPathComponent("clip.psd")
                            try DocumentIO.writePSD(input.document, flattened: PixelBuffer(width: 16, height: 16), to: url)
                            let cpu = CPUComposite(try DocumentIO.read(from: url))
                            #expect(cpu.pixel(at: .zero).w == (inverted ? 1 : 0))
                            #expect(cpu.pixel(at: IntPoint(x: 8, y: 8)).w == (inverted ? 0 : 1))
                        }
                    }
                }
            }
        }

        // A native explicit initial plane can intentionally override the first operation.
        var reader = ByteReader(try rectangle())
        let original = try #require(try PSDPathResources.vectorMask(&reader, size: size))
        for operation in [PathOperation.combine, .subtract, .exclude, .intersect] {
            var path = original.path
            path.subpaths[0].operation = operation
            path.initialFill = operation == .combine || operation == .exclude
            var layer = Layer(name: "Native", content: .solidColor(.black))
            layer.vectorMask = VectorMask(path: path)
            let document = Document(size: size, layers: [layer])
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent("native.psd")
                try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 16, height: 16), to: url)
                let copy = try DocumentIO.read(from: url)
                #expect(copy.layers.first?.vectorMask?.path.startsFilled == path.startsFilled)
                for point in [IntPoint.zero, IntPoint(x: 8, y: 8)] {
                    #expect(CPUComposite(copy).pixel(at: point) == CPUComposite(document).pixel(at: point))
                }
            }
        }
    }
}

extension PSDLayerRecordTests {
    private func stroke(enabled: Bool, fill: Bool = true) -> (String, Data) {
        ("vstk", PSDDescriptor(type: "strokeStyle", entries: [
            ("strokeEnabled", .boolean(enabled)), ("fillEnabled", .boolean(fill))
        ]).versionedBytes())
    }

    private func linearGradient(extra: [PSDEffects.Entry] = []) throws -> Data {
        var bytes = ByteReader(PSDEffects.writeGradientFill(GradientFill()))
        let fill = try PSDDescriptor.readVersioned(&bytes)
        let gradient = try #require(fill.object("Grad"))
        let linear = PSDDescriptor(type: gradient.type, entries: gradient.entries.filter { $0.0 != "Intr" } + [("Intr", .number(0))])
        return PSDDescriptor(type: fill.type, entries: fill.entries.filter { $0.0 != "Grad" && $0.0 != "gradientsInterpolationMethod" }
                             + [("Grad", .object(linear))] + extra).versionedBytes()
    }

    private func incompleteGradients() throws -> [Data] {
        var bytes = ByteReader(try linearGradient())
        let fill = try PSDDescriptor.readVersioned(&bytes)
        let gradient = try #require(fill.object("Grad"))
        func replacingFirst(_ track: String, with stop: PSDDescriptor.Value) -> Data {
            let rest = gradient.objects(track).dropFirst().map(PSDDescriptor.Value.object)
            let fields = gradient.entries.filter { $0.0 != track } + [(track, .list([stop] + rest))]
            let edited = PSDDescriptor(type: gradient.type, entries: fields)
            return PSDDescriptor(type: fill.type, entries: [("Grad", .object(edited))]).versionedBytes()
        }
        let colors = [
            PSDDescriptor(type: "HSBC", entries: [("H   ", .number(0)), ("Strt", .number(100)), ("Brgh", .number(100))]),
            PSDDescriptor(type: "CMYC", entries: [("Cyn ", .number(0)), ("Mgnt", .number(100)),
                                                  ("Ylw ", .number(100)), ("Blck", .number(0))]),
            PSDDescriptor(type: "Grsc", entries: [("Gry ", .number(50))])
        ]
        var damaged = colors.map { color in
            replacingFirst("Clrs", with: .object(PSDDescriptor(type: "Clrt", entries: [
                ("Lctn", .number(0)), ("Type", .enumeration("Clry", "UsrS")), ("Clr ", .object(color))
            ])))
        }
        let opacity = PSDDescriptor(type: "TrnS", entries: [("Lctn", .number(0)), ("Opct", .boolean(false))])
        damaged.append(replacingFirst("Trns", with: .object(opacity)))
        damaged.append(replacingFirst("Trns", with: .boolean(false)))
        return damaged
    }

    @Test func partialGradientTracksProtectLiveFillsAndEffects() throws {
        let control = try linearGradient()
        for data in try [control] + incompleteGradients() {
            let complete = data == control
            for large in [false, true] {
                for path in [[], [("vmsk", try rectangle())]] {
                    let input = try open(large: large, blocks: [("GdFl", data)] + path)
                    #expect(input.document.layers.first?.kind == .gradientFill)
                    #expect(input.canSaveInPlace == (complete && !large))
                }
                var bytes = ByteReader(data)
                let effect = try PSDDescriptor.readVersioned(&bytes)
                for key in ["GrFl", "FrFX", "IrGl", "OrGl"] {
                    let root = PSDDescriptor(type: "null", entries: [(key, .object(effect))])
                    let block = Data(count: 4) + root.versionedBytes()
                    let input = try open(large: large, bottom: 16, channels: [(0, plane(255))], blocks: [("lfx2", block)])
                    let style = try #require(input.document.layers.first?.style)
                    #expect(style.gradientOverlay?.gradient != nil || style.stroke?.gradient != nil
                            || style.innerGlow?.gradient != nil || style.outerGlow?.gradient != nil)
                    #expect(input.canSaveInPlace == (complete && !large))
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func linkedPatternsUseTheLayerReferencePoint(large: Bool) throws {
        var patterns = PSDPatterns.Writer()
        let layout = try PSDColorLayout(document: Document(size: size, layers: []), options: .init())
        let tile = Pattern(name: "Stripe", width: 3, height: 1, rgba8: Data([
            255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255
        ]))
        let outline = try rectangle()
        let path = ("vmsk", outline + Data(count: 2))
        var point = Data()
        point.appendBE(7.0.bitPattern)
        point.appendBE(11.0.bitPattern)
        let reference = ("fxrp", point)
        let phase = SIMD2<Double>(-2, 1)
        for linked in [false, true] {
            let authored = PatternFill(pattern: tile, offset: phase, linkWithLayer: linked)
            let fields = try #require(try patterns.overlay(PatternOverlayEffect(fill: authored), layout: layout))
            // A missing Algn means linked. Overlays can also set it explicitly.
            let descriptor = PSDDescriptor(type: "null", entries: fields.filter { !linked || $0.0 != "Algn" })
            let fill = ("PtFl", descriptor.versionedBytes())
            let expected = linked ? SIMD2(5.0, 12.0) : phase
            let overlay = PSDDescriptor(type: "patternFill", entries: fields)
            let styles = PSDDescriptor(type: "null", entries: [("patternFill", .object(overlay))])
            let effect = ("lfx2", Data(count: 4) + styles.versionedBytes())
            for blocks in [[fill, path, effect, reference], [reference, effect, fill, ("vmsk", outline)]] {
                let input = try open(large: large, bottom: 16, channels: [(0, plane(0))], blocks: blocks, patterns: patterns.block())
                func check(_ document: Document) throws {
                    let layer = try #require(document.layers.first)
                    #expect(layer.style?.patternOverlay?.offset == expected)
                    #expect(layer.style?.patternOverlay?.linkWithLayer == linked)
                    guard case .patternFill(let value) = layer.content else {
                        Issue.record("Expected an editable fill")
                        return
                    }
                    #expect(value.offset == expected)
                    #expect(value.linkWithLayer == linked)
                    #expect(layer.vectorMask != nil)
                    let pixel = CPUComposite(document).pixel(at: IntPoint(x: 5, y: 6))
                    #expect(pixel == (linked ? SIMD4<Float>(1, 0, 0, 1) : SIMD4<Float>(0, 1, 0, 1)))
                }
                try check(input.document)
                try withIOTestDirectory { directory in
                    let url = directory.appendingPathComponent(large ? "copy.psb" : "copy.psd")
                    try DocumentIO.writePSD(input.document, flattened: PixelBuffer(width: 16, height: 16), to: url)
                    let copy = try Data(contentsOf: url)
                    #expect(copy.range(of: Data("8BIMfxrp".utf8)) != nil)
                    try check(PSDReader.read(copy))
                }
            }
            if linked {
                for x in [0.5, Double.nan, Double.greatestFiniteMagnitude] {
                    var damaged = Data()
                    damaged.appendBE(x.bitPattern)
                    damaged.appendBE(0.0.bitPattern)
                    let input = try open(large: large, bottom: 16, channels: [(0, plane(255))],
                                         blocks: [fill, path, ("fxrp", damaged)], patterns: patterns.block())
                    #expect(input.document.layers.first?.kind == .pixels)
                    #expect(!input.canSaveInPlace)
                }
            }
        }
    }

    @Test func unsupportedShapePlacementAndInterpolationKeepPixels() throws {
        var patterns = PSDPatterns.Writer()
        let layout = try PSDColorLayout(document: Document(size: size, layers: []), options: .init())
        let tile = Pattern(name: "Tile", buffer: PixelBuffer(width: 2, height: 2, fill: .white))
        let linked = try #require(try patterns.descriptor(PatternFill(pattern: tile), layout: layout))
        var bytes = ByteReader(linked)
        let fill = try PSDDescriptor.readVersioned(&bytes)
        let id = try #require(fill.object("Ptrn")?.text("Idnt"))
        let tileID = PSDDescriptor(type: "Ptrn", entries: [("Idnt", .text(id))])
        let implicit = PSDDescriptor(type: fill.type, entries: [("Ptrn", .object(tileID))]).versionedBytes()
        let offset = PatternFill(pattern: tile, offset: SIMD2(0.5, 0), linkWithLayer: false)
        let fractional = try #require(try patterns.descriptor(offset, layout: layout))
        let fills: [(String, Data)] = [
            ("GdFl", try linearGradient(extra: [("gradientsInterpolationMethod", .enumeration("GIMt", "unknown"))])),
            ("GdFl", try linearGradient(extra: [("unknown", .boolean(true))])),
            ("PtFl", linked), ("PtFl", implicit), ("PtFl", fractional)
        ]
        let channels: [(Int16, Data)] = [(-1, plane(255)), (0, plane(0)), (1, plane(0)), (2, plane(255))]
        let damaged = try incompleteGradients().map { ("GdFl", $0) }
        for (key, data) in fills + damaged {
            let path = try rectangle()
            let live = try open(bottom: 14, channels: channels, blocks: [(key, data), ("vmsk", path)], patterns: patterns.block())
            #expect(live.document.layers.first?.vectorMask != nil)
            for blocks in [[(key, data), ("vmsk", path + Data(count: 2))],
                           [("vscg", Data(key.utf8) + data), ("vsms", path)]] {
                let input = try open(bottom: 14, channels: channels, blocks: blocks, patterns: patterns.block())
                #expect(input.document.layers.first?.kind == .pixels)
                #expect(input.document.layers.first?.vectorMask == nil)
                #expect(!input.canSaveInPlace)
                #expect(CPUComposite(input.document).pixel(at: .zero) == SIMD4<Float>(0, 0, 1, 1))
                let empty = try open(blocks: blocks, patterns: patterns.block())
                #expect(empty.document.layers.first?.vectorMask != nil)
                #expect(!empty.canSaveInPlace)
            }
        }
    }

    @Test func supportedBoundedFillsStayEditable() throws {
        var patterns = PSDPatterns.Writer()
        let layout = try PSDColorLayout(document: Document(size: size, layers: []), options: .init())
        let tile = Pattern(name: "Tile", buffer: PixelBuffer(width: 2, height: 2, fill: .white))
        let descriptor = try patterns.descriptor(PatternFill(pattern: tile, linkWithLayer: false), layout: layout)
        let fills: [(String, Data, LayerKind)] = [
            ("SoCo", PSDAdjustments.solid(.black), .solidColor),
            ("GdFl", try linearGradient(), .gradientFill),
            ("PtFl", try #require(descriptor), .patternFill)
        ]
        let channels: [(Int16, Data)] = [(-1, plane(255)), (0, plane(0)), (1, plane(0)), (2, plane(255))]
        for (key, data, kind) in fills {
            for padding in [0, 2] {
                let path = ("vmsk", try rectangle() + Data(count: padding))
                for blocks in [[(key, data), path], [(key, data), path, stroke(enabled: false)],
                               [stroke(enabled: false), ("vscg", Data(key.utf8) + data), path]] {
                    let input = try open(bottom: 14, channels: channels, blocks: blocks, patterns: patterns.block())
                    #expect(input.document.layers.first?.kind == kind)
                    #expect(input.document.layers.first?.vectorMask != nil)
                    #expect(input.canSaveInPlace == (blocks.count == 2))
                    #expect(CPUComposite(input.document).pixel(at: .zero).w == 0)
                    try withIOTestDirectory { directory in
                        let url = directory.appendingPathComponent("shape.psd")
                        try DocumentIO.writePSD(input.document, flattened: PixelBuffer(width: 16, height: 16), to: url)
                        let copy = try DocumentIO.read(from: url)
                        #expect(copy.layers.first?.kind == kind)
                        #expect(copy.layers.first?.vectorMask != nil)
                        #expect(CPUComposite(copy).pixel(at: .zero).w == 0)
                    }
                }
            }
        }
    }

    @Test func disabledShapeFillNeverReappears() throws {
        let path = ("vmsk", try rectangle())
        let solid = PSDAdjustments.solid(.black)
        for fill in [("SoCo", solid), ("vscg", Data("SoCo".utf8) + solid)] {
            for enabled in [false, true] {
                for damaged in [false, true] {
                    let channels: [(Int16, Data)] = [(-1, damaged ? Data([0, 0, 255]) : Data(count: 2))]
                    let input = try open(bottom: damaged ? 14 : 0, channels: channels,
                                         blocks: [fill, path, stroke(enabled: enabled, fill: false)])
                    #expect(!input.canSaveInPlace)
                    #expect(input.document.layers.first?.vectorMask != nil)
                    let center = IntPoint(x: 8, y: 8)
                    #expect(CPUComposite(input.document).pixel(at: center).w == 0)
                    try withIOTestDirectory { directory in
                        let url = directory.appendingPathComponent("hollow.psd")
                        try DocumentIO.writePSD(input.document, flattened: PixelBuffer(width: 16, height: 16), to: url)
                        let copy = try DocumentIO.read(from: url)
                        #expect(CPUComposite(copy).pixel(at: center).w == 0)
                    }
                }
            }
        }
    }
}

extension PSDLayerRecordTests {
    @Test func strokeWithoutOutlineRetainsItsRaster() throws {
        let channels: [(Int16, Data)] = [(-1, plane(255)), (0, plane(0)), (1, plane(0)), (2, plane(255))]
        let wrapped = ("vscg", Data("SoCo".utf8) + PSDAdjustments.solid(.black))
        for fill in [false, true] {
            let input = try open(bottom: 16, channels: channels, blocks: [wrapped, stroke(enabled: true, fill: fill)])
            #expect(!input.canSaveInPlace)
            #expect(CPUComposite(input.document).pixel(at: .zero) == SIMD4<Float>(0, 0, 1, 1))
        }
    }
}

extension PSDLayerRecordTests {
    private func writerResources() throws -> Data {
        var resources = Data()
        for (id, values): (UInt16, [UInt32]) in [(1005, [72 << 16, 65537, 72 << 16, 65537]), (1037, [120]), (1049, [30])] {
            resources.appendTag("8BIM")
            resources.appendBE(id)
            resources.appendBE(UInt16(0))
            resources.appendBE(UInt32(values.count * 4))
            for value in values { resources.appendBE(value) }
        }
        return resources
    }

    @Test func explicitMaskPlanesWithAndWithoutClippingFlag() throws {
        var name = Data()
        name.appendUnicode("Shape\0")
        let resources = try writerResources()
        let fill = ("GdFl", PSDEffects.writeGradientFill(GradientFill()))
        let hides = ("vmgm", Data(count: 4))
        let number = ("lyid", Data([0, 0, 0, 5]))
        for code: UInt8 in 0...3 {
            var path = try rectangle()
            let full = code < 2
            path[8 + 26 + 3] = full ? 1 : 0
            path[8 + 52 + 5] = code
            for tags in [[], [hides], [number, hides]] {
                let blocks = [("luni", name)] + tags + [fill, ("vmsk", path)]
                let input = try open(blocks: blocks, resources: resources)
                #expect(input.canSaveInPlace)
                #expect(input.document.layers.first?.vectorMask?.path.startsFilled == full)
                let external = try open(blocks: blocks)
                #expect(!external.canSaveInPlace)
                #expect(external.document.layers.first?.vectorMask?.path.startsFilled != full)
            }
        }
    }

    @Test func leadingContinuationProtectsAmbiguousFullPlane() throws {
        var path = try rectangle()
        path[8 + 26 + 3] = 1
        path[8 + 52 + 4] = 255
        path[8 + 52 + 5] = 255
        let input = try open(bottom: 16, channels: [(-1, plane(255)), (0, plane(255))],
                             blocks: [("vmsk", path + Data(count: 2))])
        #expect(!input.canSaveInPlace)
        #expect(input.document.layers.first?.vectorMask?.path.subpaths.count == 1)
    }
}

extension PSDLayerRecordTests {
    @Test func fillChannelsFollowVisibleMaskBounds() throws {
        var reader = ByteReader(try rectangle())
        let original = try #require(try PSDPathResources.vectorMask(&reader, size: size))
        let canvas = IntRect(origin: .zero, size: size)
        var feathered = original, disabled = original, partial = original
        feathered.adjustments = .init(feather: 2)
        disabled.isEnabled = false
        partial.adjustments = .init(density: 0.8)
        var path = original.path
        path.initialFill = true
        path.subpaths[0].operation = .subtract
        let inverted = try #require(VectorMask(path: path))
        path.subpaths[0].operation = .combine
        let full = try #require(VectorMask(path: path))
        let moved = original.path.applying(CGAffineTransform(translationX: 20, y: 0))
        let outside = try #require(VectorMask(path: moved))
        let tile = Pattern(name: "Tile", buffer: PixelBuffer(width: 2, height: 2, fill: .white))
        let fills: [LayerContent] = [.solidColor(.black), .gradientFill(GradientFill()), .patternFill(PatternFill(pattern: tile))]
        for fill in fills {
            for (mask, expected) in [(original, original.bounds), (feathered, feathered.effectiveBounds.intersection(canvas)),
                                     (partial, canvas), (disabled, canvas), (inverted, canvas), (full, canvas), (outside, .zero)] {
                var layer = Layer(name: "Fill", content: fill)
                layer.vectorMask = mask
                let document = Document(size: size, layers: [layer])
                try withIOTestDirectory { directory in
                    let url = directory.appendingPathComponent("shape.psd")
                    try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 16, height: 16), to: url)
                    var data = ByteReader(try Data(contentsOf: url))
                    try data.skip(26)
                    for _ in 0..<2 { let length = try data.u32(); try data.skip(length) }
                    try data.skip(10)
                    #expect(try PSDStructure.rect(&data) == expected)
                    let copy = try DocumentIO.read(from: url)
                    #expect(copy.layers.first?.kind == layer.kind)
                    #expect(copy.layers.first?.vectorMask != nil)
                    let before = CPUComposite(document), after = CPUComposite(copy)
                    for x in 0..<16 {
                        let point = IntPoint(x: x, y: 8)
                        #expect(before.pixel(at: point) == after.pixel(at: point))
                    }
                }
            }
        }
    }
}
