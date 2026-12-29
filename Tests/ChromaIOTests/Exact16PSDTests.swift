import ChromaCore
import Compression
import Foundation
import PrismColorCatalog
import Testing
@testable import ChromaIO

@Suite struct Exact16PSDTests {
    @Test(arguments: [false, true], Array(0..<8))
    func editablePlanesSurviveImportNativeSaveAndLayeredExport(gray: Bool, variant: Int) throws {
        let large = variant >= 4
        let compression = variant % 4
        let profile = try exactFixtureICC(gray: gray)
        let fixture = Exact16PSD(gray: gray, large: large, compression: compression, icc: profile,
                                 untagged: compression.isMultiple(of: 2))
        try withIOTestDirectory { directory in
            let sourceURL = directory.appendingPathComponent("source.\(large ? "psb" : "psd")")
            try fixture.file().write(to: sourceURL)
            let document = try DocumentIO.read(from: sourceURL)
            try fixture.check(document)
            let nativeURL = directory.appendingPathComponent("round-trip.chroma")
            try DocumentIO.writeNative(document, to: nativeURL)
            let native = try Data(contentsOf: nativeURL)
            #expect(native[11] == 8)
            let restored = try DocumentIO.read(from: nativeURL)
            try fixture.check(restored)
            try compareRasterBytes(restored, to: document)

            let outputURL = directory.appendingPathComponent("output.\(large ? "psb" : "psd")")
            try DocumentIO.writePSD(restored, flattened: PixelBuffer(size: document.size), to: outputURL)
            let exported = try PSDTestDecoder.decode(Data(contentsOf: outputURL))
            #expect(exported.large == large)
            #expect(exported.mode == (gray ? 1 : 3))
            #expect(exported.icc == profile && exported.untagged == fixture.untagged)
            #expect(exported.layers.map(\.bounds) == fixture.layers.map(\.bounds))
            #expect(exported.layers.map(\.planes) == fixture.layers.map(\.planes))
            #expect(exported.layers.first?.maskFlags == (fixture.invertedMask ? 5 : 1))
        }
    }

    @Test(arguments: [false, true])
    func maskOverlayColorRecordsAreSkipped(gray: Bool) throws {
        let fixture = Exact16PSD(gray: gray, large: false, compression: 1, icc: try exactFixtureICC(gray: gray), untagged: false)
        let document = try PSDReader.read(maskOverlayRecords(addedTo: fixture.file()))
        try fixture.check(document)
    }

    @Test(arguments: [false, true])
    func ordinaryOpenAllocatesWordRastersAndMasks(gray: Bool) throws {
        let fixture = Exact16PSD(gray: gray, large: false, compression: 0, icc: try exactFixtureICC(gray: gray), untagged: false)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("default.psd")
            try fixture.file().write(to: url)
            let document = try DocumentIO.read(from: url)
            #expect(document.pixelFormat == .rgba16u)
            #expect(document.layers.first?.mask?.is16Bit == true)
            #expect(document.layers.allSatisfy { $0.raster?.surface.format == .rgba16u })
        }
    }

    @Test(arguments: [false, true])
    func absentICCStaysAbsent(untagged: Bool) throws {
        let fixture = Exact16PSD(gray: false, large: false, compression: 0, icc: Data(), untagged: untagged)
        let document = try PSDReader.read(fixture.file())
        #expect(document.colorProfile.origin == .assumed)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("untagged.psd")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
            let exported = try PSDTestDecoder.decode(Data(contentsOf: url))
            #expect(exported.icc == nil && exported.untagged == untagged)
        }
    }

    @Test(arguments: [0, 1, 2, 3])
    func maskBudgetErrorsNeverTriggerByteFallback(compression: Int) throws {
        let fixture = Exact16PSD(gray: false, large: false, compression: compression,
                                 icc: try exactFixtureICC(gray: false), untagged: false)
        let data = try fixture.file()
        let rowBytes = fixture.maskBounds.width * 2
        try PSDStructure.$maximumMaskBandBytes.withValue(rowBytes) {
            try fixture.check(PSDReader.read(data))
        }
        try PSDStructure.$maximumMaskBandBytes.withValue(rowBytes - 1) {
            do {
                _ = try PSDReader.read(data)
                Issue.record("Reinterpreted an oversized channel as a byte mask")
            } catch IOError.tooLarge {}
        }
    }

    @Test func discardedSourcePlanesAndRecordsRequireSaveAs() throws {
        let fixture = Exact16PSD(gray: false, large: false, compression: 0, icc: Data(), untagged: false)
        try withIOTestDirectory { (directory: URL) throws -> Void in
            let url = directory.appendingPathComponent("original.psd")
            func mayReplace(_ bytes: Data) throws -> Bool {
                try bytes.write(to: url)
                let input = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
                #expect(try Data(contentsOf: url) == bytes)
                return input.canSaveInPlace
            }
            #expect(try mayReplace(fixture.file()))
            #expect(try mayReplace(fixture.file(problem: .matte)))
            for problem in [Exact16PSD.Problem.extraLayerPlane, .extraImagePlane, .extendedMask, .typeLayer] {
                #expect(try !mayReplace(fixture.file(problem: problem)))
            }
            for channels in 3...5 {
                var file = Data("8BPS".utf8)
                file.testBE(UInt16(1))
                file.append(Data(count: 6))
                file.testBE(UInt16(channels))
                file.testBE(UInt32(1))
                file.testBE(UInt32(1))
                file.testBE(UInt16(8))
                file.testBE(UInt16(3))
                file.append(Data(count: 14))
                file.append(Data([255, 0, 0, 255, 37]).prefix(channels))
                #expect(try mayReplace(file) == (channels == 3))
            }
        }
    }

    /// Photoshop writes these on every layer. Their usual values describe nothing a save would lose.
    @Test func onlyMeaningfulPhotoshopLayerRecordsRequireSaveAs() throws {
        let fixture = Exact16PSD(gray: false, large: false, compression: 0, icc: Data(), untagged: false)
        func metadata(_ key: String = "cust", entries: [String]) -> Data {
            let descriptor = PSDDescriptor(type: "metadata", entries: entries.map { ($0, .double(1_795_000_000.5)) })
            let body = descriptor.versionedBytes()
            var data = Data()
            data.testBE(UInt32(1))
            data.append(contentsOf: ("8BIM" + key).utf8)
            data.testBE(UInt32(0))
            data.testBE(UInt32(body.count))
            return data + body
        }
        let usual: [(String, Data)] = [
            ("lyid", Data([0, 0, 0, 7])), ("lyvr", Data([0, 0, 0, 160])), ("lnsr", Data("layr".utf8)),
            ("fxrp", Data(repeating: 63, count: 16)), ("lclr", Data(count: 8)), ("infx", Data(count: 4)),
            ("knko", Data(count: 4)), ("clbl", Data([1, 0, 0, 0])), ("tsly", Data([1, 0, 0, 0])),
            ("shmd", metadata(entries: ["layerTime"])), ("shmd", Data(count: 4))
        ]
        let lossy: [(String, Data)] = [
            ("lclr", Data([0, 1, 0, 0, 0, 0, 0, 0])), ("infx", Data([2, 0, 0, 0])), ("knko", Data([2, 0, 0, 0])),
            ("clbl", Data([0, 0, 0, 1])), ("tsly", Data(count: 4)), ("shmd", metadata(entries: ["layerTime", "note"])),
            ("shmd", metadata("mlst", entries: ["layerTime"])), ("shmd", Data([0, 0, 0, 1])), ("SoLd", Data(count: 4)),
            ("zzzz", Data(count: 4))
        ]
        try withIOTestDirectory { (directory: URL) throws -> Void in
            let url = directory.appendingPathComponent("photoshop.psd")
            func mayReplace(_ blocks: [(String, Data)]) throws -> Bool {
                try fixture.file(blocks: blocks).write(to: url)
                return try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init()).canSaveInPlace
            }
            #expect(try mayReplace(usual))
            for block in lossy { #expect(try !mayReplace(usual + [block]), "\(block)") }
        }
    }

    @Test func onlyRealLayerCompsRequireSaveAs() throws {
        let fixture = Exact16PSD(gray: false, large: false, compression: 0, icc: Data(), untagged: false)
        try withIOTestDirectory { (directory: URL) throws -> Void in
            let url = directory.appendingPathComponent("comps.psd")
            let comp = PSDDescriptor.Value.object(PSDDescriptor(type: "Comp", entries: [("compID", .number(1))]))
            for (comps, allowed) in [([], true), ([comp], false)] {
                let list = PSDDescriptor(type: "CompList", entries: [("list", .list(comps))])
                try fixture.file(layerComps: list.versionedBytes()).write(to: url)
                let input = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
                #expect(input.canSaveInPlace == allowed)
            }
        }
    }

    @Test func partiallyDecodedEffectsKeepTheirSupportedShadowButRequireSaveAs() throws {
        let fixture = Exact16PSD(gray: false, large: false, compression: 0, icc: Data(), untagged: false)
        let first = PSDDescriptor(type: "DrSh", entries: [("enab", .boolean(false)), ("Dstn", .unit("#Pxl", 21))])
        let second = PSDDescriptor(type: "DrSh", entries: [("enab", .boolean(true)), ("Dstn", .unit("#Pxl", 99))])
        let pattern = PSDDescriptor(type: "Ptrn", entries: [("Idnt", .text("unresolved"))])
        let missing = PSDDescriptor(type: "patternFill", entries: [("Ptrn", .object(pattern))])
        let stroke = PSDDescriptor(type: "FrFX", entries: [("PntT", .enumeration("FrFl", "Ptrn"))])
        let unsupported: [PSDEffects.Entry] = [
            ("dropShadowMulti", .list([.object(first), .object(second)])),
            ("patternFill", .object(missing)),
            ("GrFl", .object(PSDDescriptor(type: "GrFl", entries: []))),
            ("FrFX", .object(stroke))
        ]
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("effects.psd")
            for entry in unsupported {
                let entries: [PSDEffects.Entry] = entry.0 == "dropShadowMulti" ? [entry] : [("DrSh", .object(first)), entry]
                let root = PSDDescriptor(type: "null", entries: entries)
                let bytes = try fixture.file(effects: Data(count: 4) + root.versionedBytes())
                try bytes.write(to: url)
                let input = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
                #expect(!input.canSaveInPlace)
                #expect(input.document.layers.first?.style?.dropShadow?.distance == 21)
                #expect(try Data(contentsOf: url) == bytes)
            }
            let supported = try fixture.file(effects: PSDEffects.write(configuredStyle()))
            try supported.write(to: url)
            let control = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
            #expect(control.canSaveInPlace)
        }
    }

    /// Some writers store a layer mask at 8 bits in a 16-bit document.
    @Test(arguments: [0, 1])
    func anEightBitMaskWidensToWords(compression: Int) throws {
        let fixture = Exact16PSD(gray: false, large: false, compression: compression,
                                 icc: try exactFixtureICC(gray: false), untagged: false)
        let mask = try #require(PSDReader.read(fixture.file(problem: .eightBitMask)).layers.first?.mask)
        #expect(mask.bounds.size == fixture.maskBounds.size && mask.origin == fixture.maskBounds.origin)
        let expected = fixture.maskCodes.map { code -> UInt16 in
            let byte = UInt8(truncatingIfNeeded: code &* 7)
            return UInt16(fixture.invertedMask ? ~byte : byte) * 257
        }
        #expect(mask.wordBuffer?.data == expected)
    }

    @Test(arguments: [false, true])
    func extraPlanesAndWhiteMatteKeepWordPrecision(large: Bool) throws {
        let fixture = Exact16PSD(gray: false, large: large, compression: 0, icc: try exactFixtureICC(gray: false), untagged: false)
        for problem in [Exact16PSD.Problem.extraLayerPlane, .extraImagePlane, .extendedMask] {
            try fixture.check(PSDReader.read(fixture.file(problem: problem)))
        }
        let matted = try PSDReader.read(fixture.file(problem: .matte))
        #expect(matted.pixelFormat == .rgba16u)
        #expect(matted.activeLayer?.raster?.exact16Pixel(at: .zero) == SIMD4(65535, 65535, 65535, 0x7f7f))
    }
}

/// Adds the records PSD files can carry for the color mask overlays show with:
/// the global mask record, an `LMsk` block before the other tagged blocks and an `FMsk` block after them.
func maskOverlayRecords(addedTo psd: Data) throws -> Data {
    func length(at offset: Int) throws -> Int {
        guard offset >= 0, offset + 4 <= psd.count else { throw PSDTestError.invalid }
        return psd[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
    }
    var position = 26
    position += 4 + (try length(at: position))
    position += 4 + (try length(at: position))
    let start = position + 4, end = start + (try length(at: position))
    let global = start + 4 + (try length(at: start))
    guard global + 4 <= end, try length(at: global) == 0 else { throw PSDTestError.invalid }
    let overlay: [UInt8] = [0, 0, 0xff, 0xff, 0, 0, 0, 0, 0, 0, 0, 0x32, 0x80, 0, 0, 0]
    var section = Data(psd[start..<global])
    section.testBE(UInt32(overlay.count))
    section.append(contentsOf: overlay)
    section.append(contentsOf: "8BIMLMsk".utf8)
    section.testBE(UInt32(14))
    section.append(contentsOf: overlay)
    section.append(psd[(global + 4)..<end])
    section.append(contentsOf: "8BIMFMsk".utf8)
    section.testBE(UInt32(12))
    section.append(contentsOf: overlay[..<12])
    var result = Data(psd[..<position])
    result.testBE(UInt32(section.count))
    result.append(section)
    result.append(psd[end...])
    return result
}

private struct Exact16PSD {
    enum Problem { case extraLayerPlane, extraImagePlane, extendedMask, eightBitMask, matte, typeLayer }
    var gray: Bool
    var large: Bool
    var compression: Int
    var icc: Data
    var untagged: Bool
    let size = IntSize(width: 252, height: 245)
    let maskBounds = IntRect(x: -9, y: 27, width: 256, height: 256)
    var maskCodes: [UInt16] { (0...65535).map(UInt16.init) }

    var colorPlanes: Int { gray ? 1 : 3 }
    var invertedMask: Bool { compression.isMultiple(of: 2) }
    var layers: [PSDTestLayer] {
        let bounds = IntRect(x: -13, y: -7, width: 261, height: 260)
        var ramp = Array(repeating: UInt16(0), count: bounds.area)
        var green = ramp, blue = ramp, alpha = ramp
        let alphas: [UInt16] = [0, 1, 2, 65534, 65535]
        for y in 0..<256 {
            for x in 0..<256 {
                let i = (y + 2) * bounds.width + x + 2
                let code = UInt16(y * 256 + x)
                ramp[i] = code
                green[i] = 5 &* code &+ 713
                blue[i] = ~code
                alpha[i] = alphas[Int(code) % alphas.count]
            }
        }
        var planes = [0: ramp, -1: alpha, -2: maskCodes]
        if !gray { planes[1] = green; planes[2] = blue }
        let hidden = IntRect(x: -264, y: 249, width: 4, height: 2)
        var hiddenPlanes: [Int: [UInt16]] = [-1: Array(repeating: 0, count: 8)]
        for c in 0..<colorPlanes { hiddenPlanes[c] = [0, UInt16(65432 + c), 0, 0, 0, 0, 0, 0] }
        let clear = IntRect(x: 268, y: -18, width: 5, height: 11)
        var clearPlanes: [Int: [UInt16]] = [:]
        for plane in -1..<colorPlanes { clearPlanes[plane] = Array(repeating: 0, count: clear.area) }
        return [PSDTestLayer(bounds: bounds, planes: planes), PSDTestLayer(bounds: hidden, planes: hiddenPlanes),
                PSDTestLayer(bounds: clear, planes: clearPlanes)]
    }

    func file(problem: Problem? = nil, effects: Data? = nil, blocks: [(String, Data)] = [],
              layerComps: Data? = nil) throws -> Data {
        var header = Data("8BPS".utf8)
        header.testBE(UInt16(large ? 2 : 1))
        header.append(Data(count: 6))
        header.testBE(UInt16(colorPlanes + (problem == .matte || problem == .extraImagePlane ? 1 : 0)))
        header.testBE(UInt32(size.height))
        header.testBE(UInt32(size.width))
        header.testBE(UInt16(16))
        header.testBE(UInt16(gray ? 1 : 3))
        header.testBE(UInt32(0))
        var resources = Data()
        func resource(_ id: UInt16, bytes: Data) {
            resources.append(contentsOf: "8BIM".utf8)
            resources.testBE(id)
            resources.testBE(UInt16(0))
            resources.testBE(UInt32(bytes.count))
            resources.append(bytes)
            if !bytes.count.isMultiple(of: 2) { resources.append(0) }
        }
        if !icc.isEmpty { resource(1039, bytes: icc) }
        if untagged { resource(1041, bytes: Data([1])) }
        if let layerComps { resource(1065, bytes: layerComps) }
        header.testBE(UInt32(resources.count))
        header.append(resources)

        var section = Data()
        section.testLength(0, large: large)
        section.testBE(UInt32(0))
        if problem == .matte {
            section.append(contentsOf: "8BIMMt16".utf8)
            section.testLength(0, large: large)
        } else {
            var records = Data(), payloads = Data()
            records.testBE(Int16(layers.count))
            for (index, layer) in layers.enumerated() {
                var planes = layer.planes
                if index == 0 && problem == .extraLayerPlane { planes[colorPlanes] = planes[0] }
                let extendedMask = index == 0 && problem == .extendedMask
                if extendedMask { planes[-3] = maskCodes.reversed() }
                records.testRect(layer.bounds)
                records.testBE(UInt16(planes.count))
                for (id, codes) in planes.sorted(by: { $0.key < $1.key }) {
                    let width = id <= -2 ? maskBounds.width : layer.bounds.width
                    let bytes = id == -2 && problem == .eightBitMask
                        ? Data([0, 0]) + codes.map { UInt8(truncatingIfNeeded: $0 &* 7) }
                        : try channel(codes, width: width)
                    records.testBE(Int16(id))
                    records.testLength(bytes.count, large: large)
                    payloads.append(bytes)
                }
                records.append(contentsOf: "8BIMnorm".utf8)
                records.append(contentsOf: [255, 0, 0, 0])
                var extra = Data()
                let hasMask = planes[-2] != nil
                extra.testBE(UInt32(extendedMask ? 38 : (hasMask ? 20 : 0)))
                if hasMask {
                    extra.testRect(maskBounds)
                    let flags: UInt8 = invertedMask ? 5 : 1
                    if extendedMask {
                        extra.append(contentsOf: [127, flags | 16, 1, 255, 1, 0])
                        extra.testRect(maskBounds)
                    } else {
                        extra.append(contentsOf: [127, flags, 0, 0])
                    }
                }
                extra.testBE(UInt32(0))
                extra.append(contentsOf: [1, UInt8(65 + index), 0, 0])
                if index == 0 && problem == .typeLayer {
                    try PSDStructure.appendTaggedBlock("TySh", Data([0, 1]), to: &extra)
                }
                if index == 0 {
                    for (key, body) in blocks { try PSDStructure.appendTaggedBlock(key, body, to: &extra) }
                }
                if index == 0, let effects {
                    try PSDStructure.appendTaggedBlock("lmfx", effects, to: &extra)
                }
                records.testBE(UInt32(extra.count))
                records.append(extra)
            }
            records.append(payloads)
            if !records.count.isMultiple(of: 2) { records.append(0) }
            section.append(contentsOf: "8BIMLr16".utf8)
            section.testLength(records.count, large: large)
            section.append(records)
            while !section.count.isMultiple(of: 4) { section.append(0) }
        }
        header.testLength(section.count, large: large)
        header.append(section)
        header.testBE(UInt16(0))
        header.append(Data(repeating: 255, count: size.area * colorPlanes * 2))
        if problem == .matte || problem == .extraImagePlane {
            header.append(Data(repeating: 127, count: size.area * 2))
        }
        return header
    }

    private func channel(_ words: [UInt16], width: Int) throws -> Data {
        var channel = Data(), rows: [Data] = []
        channel.testBE(UInt16(compression))
        for start in stride(from: 0, to: words.count, by: width) {
            var row = Data()
            var left: UInt16 = 0
            for word in words[start..<(start + width)] {
                row.testBE(compression == 3 ? word &- left : word)
                left = word
            }
            if compression == 1 {
                var packBits = Data()
                for offset in stride(from: 0, to: row.count, by: 128) {
                    let end = min(row.count, offset + 128)
                    packBits.append(UInt8(end - offset - 1))
                    packBits.append(row[offset..<end])
                }
                rows.append(packBits)
                if large { channel.testBE(UInt32(packBits.count)) }
                else { channel.testBE(UInt16(packBits.count)) }
            } else { rows.append(row) }
        }
        let bytes = rows.reduce(into: Data()) { $0.append($1) }
        if compression < 2 { channel.append(bytes); return channel }
        channel.append(contentsOf: [0x78, 0x9c])
        var packed = Data(count: bytes.count + 4096)
        let length = packed.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            bytes.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                compression_encode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, out.count,
                                          input.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard length > 0 else { throw PSDTestError.invalid }
        channel.append(packed.prefix(length))
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in bytes {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        channel.testBE(b << 16 | a)
        return channel
    }

    func check(_ document: Document) throws {
        #expect(document.pixelFormat == .rgba16u && document.bitDepth == .sixteen)
        #expect(document.colorMode == (gray ? .grayscale : .rgb))
        #expect(document.colorProfile.bytes == icc && document.colorProfile.intentionallyUntagged == untagged)
        try #require(document.layers.count == layers.count)
        for (layer, expected) in zip(document.layers, layers) {
            let raster = try #require(layer.raster)
            #expect(raster.surface.format == .rgba16u)
            #expect(raster.declaredExtent == IntRect(size: expected.bounds.size))
            #expect(raster.planeBounds() == expected.bounds)
            var actual = Array(repeating: SIMD4<UInt16>.zero, count: expected.bounds.area)
            let extent = IntRect(size: expected.bounds.size)
            for (coord, tile) in raster.surface.tiles {
                let rect = TiledSurface.tileRect(coord)
                let hit = rect.intersection(extent)
                tile.withUnsafeBytes { raw in
                    let words = raw.bindMemory(to: SIMD4<UInt16>.self)
                    for y in hit.minY..<hit.maxY {
                        for x in hit.minX..<hit.maxX {
                            actual[y * extent.width + x] = words[(y - rect.y) * Tile.size + x - rect.x]
                        }
                    }
                }
            }
            let red = try #require(expected.planes[0])
            let green = try #require(expected.planes[gray ? 0 : 1])
            let blue = try #require(expected.planes[gray ? 0 : 2])
            let alpha = try #require(expected.planes[-1])
            #expect(actual.indices.allSatisfy { actual[$0] == SIMD4(red[$0], green[$0], blue[$0], alpha[$0]) })
        }
        let mask = try #require(document.layers.first?.mask)
        #expect(mask.origin == maskBounds.origin && mask.size == maskBounds.size)
        #expect(mask.wordBuffer?.data == maskCodes.map { invertedMask ? ~$0 : $0 })
        #expect(mask.defaultValue == (invertedMask ? 128 : 127) && !mask.isLinked)
        #expect(mask.psdInverted == invertedMask)
        let hidden = try #require(document.layers[1].raster)
        #expect(hidden.contentBounds() == nil && hidden.losslessBounds() != nil)
        #expect(document.layers[2].raster?.surface.isEmpty == true)
    }
}

private struct PSDTestLayer {
    let bounds: IntRect
    let planes: [Int: [UInt16]]
    var maskFlags: UInt8? = nil
}

private enum PSDTestError: Error { case invalid }

private extension Data {
    mutating func testBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func testLength(_ length: Int, large: Bool) {
        if large { testBE(UInt64(length)) } else { testBE(UInt32(length)) }
    }

    mutating func testRect(_ bounds: IntRect) {
        for edge in [bounds.y, bounds.x, bounds.maxY, bounds.maxX] { testBE(Int32(edge)) }
    }
}

private struct PSDTestDecoder {
    var data: Data
    var offset = 0

    mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let bytes = try take(MemoryLayout<T>.size)
        return bytes.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(as: T.self)) }
    }

    mutating func take(_ length: Int) throws -> Data {
        guard length >= 0, length <= data.count - offset else { throw PSDTestError.invalid }
        defer { offset += length }
        return data.subdata(in: offset..<(offset + length))
    }

    mutating func length(large: Bool) throws -> Int {
        try large ? Int(number(UInt64.self)) : Int(number(UInt32.self))
    }

    mutating func plane(width: Int, height: Int, large: Bool) throws -> [UInt16] {
        let compression = try number(UInt16.self)
        var raw = Data()
        if compression == 0 {
            raw = try take(width * height * 2)
        } else if compression == 1 {
            let lengths = try (0..<height).map { _ in try large ? Int(number(UInt32.self)) : Int(number(UInt16.self)) }
            for length in lengths {
                var row = PSDTestDecoder(data: try take(length))
                let start = raw.count
                while row.offset < length {
                    let header = try row.number(Int8.self)
                    if header >= 0 { raw.append(try row.take(Int(header) + 1)) }
                    else if header != .min {
                        raw.append(Data(repeating: try row.number(UInt8.self), count: 1 - Int(header)))
                    }
                }
                guard raw.count - start == width * 2 else { throw PSDTestError.invalid }
            }
        } else if compression == 2 || compression == 3 {
            raw = try decodePSDTestZIP(take(data.count - offset), width: width, height: height, depth: 16,
                                      predicted: compression == 3)
        } else { throw PSDTestError.invalid }
        guard offset == data.count else { throw PSDTestError.invalid }
        return raw.withUnsafeBytes { raw in
            (0..<(width * height)).map { UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self)) }
        }
    }

    static func decode(_ bytes: Data) throws -> (large: Bool, mode: Int, icc: Data?, untagged: Bool, layers: [PSDTestLayer]) {
        var file = Self(data: bytes)
        guard try file.take(4) == Data("8BPS".utf8) else { throw PSDTestError.invalid }
        let large = try file.number(UInt16.self) == 2
        _ = try file.take(16)
        guard try file.number(UInt16.self) == 16 else { throw PSDTestError.invalid }
        let mode = Int(try file.number(UInt16.self))
        _ = try file.take(Int(file.number(UInt32.self)))
        var resources = Self(data: try file.take(Int(file.number(UInt32.self))))
        var icc: Data?, untagged = false
        while resources.offset < resources.data.count {
            guard try resources.take(4) == Data("8BIM".utf8) else { throw PSDTestError.invalid }
            let id = try resources.number(UInt16.self)
            let nameLength = try Int(resources.number(UInt8.self))
            _ = try resources.take(nameLength + (nameLength + 1) % 2)
            let count = try Int(resources.number(UInt32.self))
            let value = try resources.take(count)
            _ = try resources.take(count % 2)
            if id == 1039 { icc = value }
            if id == 1041 { untagged = value == Data([1]) }
        }
        var section = Self(data: try file.take(file.length(large: large)))
        _ = try section.take(section.length(large: large))
        _ = try section.take(Int(section.number(UInt32.self)))
        guard try section.take(8) == Data("8BIMLr16".utf8) else { throw PSDTestError.invalid }
        var layerInfo = Self(data: try section.take(section.length(large: large)))
        let count = abs(Int(try layerInfo.number(Int16.self)))
        let records = try (0..<count).map { _ in
            let top = try Int(layerInfo.number(Int32.self)), left = try Int(layerInfo.number(Int32.self))
            let bottom = try Int(layerInfo.number(Int32.self)), right = try Int(layerInfo.number(Int32.self))
            let rect = IntRect(x: left, y: top, width: right - left, height: bottom - top)
            let count = try Int(layerInfo.number(UInt16.self))
            let channels = try (0..<count).map { _ in
                (try Int(layerInfo.number(Int16.self)), try layerInfo.length(large: large))
            }
            _ = try layerInfo.take(12)
            let extra = try layerInfo.take(Int(layerInfo.number(UInt32.self)))
            var extraInfo = Self(data: extra)
            let hasMask = try extraInfo.number(UInt32.self) != 0
            var mask = IntSize.zero
            var maskFlags: UInt8?
            if hasMask {
                let t = try Int(extraInfo.number(Int32.self)), l = try Int(extraInfo.number(Int32.self))
                mask.height = try Int(extraInfo.number(Int32.self)) - t
                mask.width = try Int(extraInfo.number(Int32.self)) - l
                _ = try extraInfo.number(UInt8.self)
                maskFlags = try extraInfo.number(UInt8.self)
            }
            return (rect, mask, maskFlags, channels)
        }
        let layers = try records.map { rect, mask, maskFlags, channels in
            var planes: [Int: [UInt16]] = [:]
            for (id, length) in channels {
                var input = Self(data: try layerInfo.take(length))
                let size = id == -2 ? mask : rect.size
                planes[id] = try input.plane(width: size.width, height: size.height, large: large)
            }
            return PSDTestLayer(bounds: rect, planes: planes, maskFlags: maskFlags)
        }
        return (large, mode, icc, untagged, layers)
    }
}

func exactFixtureICC(gray: Bool) throws -> Data {
    if !gray { return WorkingColorProfile.system(.displayP3).bytes }
    let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
    guard case .available(let profile, _) = CatalogResolver(files: []).resolve(entry).availability else {
        throw PSDTestError.invalid
    }
    return profile.bytes
}

func compareRasterBytes(_ actual: Document, to expected: Document) throws {
    #expect(actual.allLayers.count == expected.allLayers.count)
    for before in expected.allLayers {
        guard let source = before.raster else { continue }
        let raster = try #require(actual.layer(before.id)?.raster)
        #expect(raster.surface.format == source.surface.format)
        #expect(raster.offset == source.offset && raster.declaredExtent == source.declaredExtent)
        #expect(raster.surface.tiles.keys == source.surface.tiles.keys)
        for (coordinate, tile) in source.surface.tiles {
            let read = try #require(raster.surface.tiles[coordinate])
            #expect(read.withUnsafeBytes { a in tile.withUnsafeBytes { b in a.elementsEqual(b) } })
        }
    }
}
