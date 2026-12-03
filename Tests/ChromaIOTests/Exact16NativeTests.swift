import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct Exact16NativeTests {
    @Test func reopensLegacyGrayCacheFromBeforeManagedProfiles() throws {
        let document = try Self.fixture(gray: true, exact: false)
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("legacy-gray.chroma")
            try DocumentIO.writeNative(document, to: url)
            let bytes = try Data(contentsOf: url)
            let offset = Int(bytes.beWord(12, as: UInt64.self))
            let end = offset + Int(bytes.beWord(20, as: UInt64.self))
            var manifest = try #require(JSONSerialization.jsonObject(with: bytes[offset..<end]) as? [String: Any])
            manifest.removeValue(forKey: "workingICC")
            manifest["colorProfile"] = ColorProfile.displayP3.rawValue
            let json = try JSONSerialization.data(withJSONObject: manifest)
            var fixture = Data(bytes.prefix(offset))
            fixture.replaceBE(10, with: UInt16(3))
            fixture.replaceBE(20, with: UInt64(json.count))
            fixture.append(json)
            fixture.append(bytes.suffix(from: end))

            let opened = try NativeDocument.read(fixture)
            #expect(opened.usesGrayProfile && opened.colorProfile.origin == .assumed)
            try Self.checkMigrated(opened, from: document)
            try DocumentIO.writeNative(opened, to: url)
            try compareRasterBytes(DocumentIO.read(from: url), to: opened)
        }
    }

    @Test func halfGuideRetainsCorrectionsIncludingHiddenColor() throws {
        let generated = Exact16CodecBenchmark.halfDerivedWords()
        let tile = generated.withUnsafeBytes { Tile(format: .rgba16u, bytes: $0) }
        let (codec, payload) = NativeTileCodec.encode(tile)
        try #require(codec == .uint16HalfGuide)
        let decoded = try UInt16HalfGuide.decode(payload)
        #expect(decoded.withUnsafeBytes { a in generated.withUnsafeBytes { b in a.elementsEqual(b) } })
        var invalidLength = payload
        invalidLength.replaceBE(0, with: UInt32.max)
        #expect(throws: IOError.self) { try UInt16HalfGuide.decode(invalidLength) }
        #expect(throws: IOError.self) { try UInt16HalfGuide.decode(Data(payload.prefix(8))) }
    }

    @Test(arguments: [false, true], [false, true])
    func preservesEveryRasterIncludingVectorCaches(gray: Bool, exact: Bool) throws {
        let document = try Self.fixture(gray: gray, exact: exact)
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("layer-caches.chroma")
            try DocumentIO.writeNative(document, to: url)
            #expect(try Data(contentsOf: url).beWord(10, as: UInt16.self) == (exact ? 7 : gray ? 6 : 5))
            let reopened = try DocumentIO.read(from: url)
            #expect(reopened.colorProfile.bytes == document.colorProfile.bytes && reopened.colorMode == document.colorMode)
            try Self.checkMigrated(reopened, from: document)
            try DocumentIO.writeNative(reopened, to: url)
            try compareRasterBytes(DocumentIO.read(from: url), to: reopened)
        }
    }

    @Test func mixedStorageAndBandMasksUpgradeOnOpen() throws {
        var document = try Self.fixture(gray: false, exact: true)
        var legacy = try Self.fixture(gray: false, exact: false)
        let size = IntSize(width: 1200, height: 510)
        var mask = LayerMask(size: size, fill: 83, origin: IntPoint(x: -19, y: 7))
        mask.isLinked = false
        mask.buffer[899, 508] = 101
        legacy.layers[0].mask = mask
        document.layers.append(contentsOf: legacy.layers)
        for format in [PixelFormat.rgba8, .rgba32f] {
            document.layers.append(.pixels("Mixed", buffer: PixelBuffer(width: 1, height: 1, fill: .white),
                                           format: format))
        }
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("mixed.chroma")
            try DocumentIO.writeNative(document, to: url)
            let opened = try DocumentIO.read(from: url)
            try Self.checkMigrated(opened, from: document)
            let words = try #require(opened.layer(legacy.layers[0].id)?.mask)
            #expect(words.wordBuffer?.data == mask.buffer.data.map { UInt16($0) * 257 })
            #expect(words.origin == mask.origin && words.defaultValue == mask.defaultValue && !words.isLinked)
            try DocumentIO.writeNative(opened, to: url)
            #expect(try Data(contentsOf: url).beWord(10, as: UInt16.self) == 8)
        }
    }

    private static func checkMigrated(_ opened: Document, from original: Document) throws {
        #expect(opened.pixelFormat == .rgba16u && opened.bitDepth == .sixteen)
        for layer in original.allLayers {
            guard let raster = layer.raster else { continue }
            let restored = try #require(opened.layer(layer.id)?.raster)
            #expect(restored.surface.format == .rgba16u)
            #expect(restored.offset == raster.offset && restored.declaredExtent == raster.declaredExtent)
            #expect(restored.surface.tiles.keys == raster.surface.tiles.keys)
            var shared: [ObjectIdentifier: TileStorage] = [:]
            for (coord, tile) in raster.surface.tiles {
                let output = try #require(restored.surface.tiles[coord])
                let key = ObjectIdentifier(tile.storage)
                if let storage = shared[key] { #expect(storage === output.storage) }
                shared[key] = output.storage
                if tile.format == .rgba16u {
                    #expect(tile.withUnsafeBytes { source in output.withUnsafeBytes { source.elementsEqual($0) } })
                } else if tile.format == .rgba16f {
                    let matches = tile.withUnsafeBytes { source in
                        output.withUnsafeBytes { destination in
                            let halves = source.bindMemory(to: SIMD4<Float16>.self)
                            let words = destination.bindMemory(to: SIMD4<UInt16>.self)
                            return halves.indices.allSatisfy { i in
                                let half = halves[i]
                                let alpha = Double(half.w)
                                func code(_ value: Double) -> UInt16 {
                                    UInt16(clamping: Int((65535 * value).rounded()))
                                }
                                guard alpha > 0 else { return words[i] == .zero }
                                let expected = SIMD4(code(Double(half.x) / alpha), code(Double(half.y) / alpha),
                                                     code(Double(half.z) / alpha), code(alpha))
                                return words[i] == expected
                            }
                        }
                    }
                    #expect(matches)
                } else {
                    let pixel = raster.pixel(atDocument: raster.offset)
                    let words = restored.exact16Pixel(at: raster.offset)
                    #expect(pixel == SIMD4<Float>(repeating: 1) && words == SIMD4<UInt16>(repeating: 65535))
                }
            }
        }
    }

    @Test func rejectsInvalidDirectoryAndCachedRasterDeclarations() throws {
        let document = try Self.fixture(gray: false, exact: true)
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("invalid.chroma")
            try DocumentIO.writeNative(document, to: url)
            let bytes = try Data(contentsOf: url)
            let offset = Int(bytes.beWord(12, as: UInt64.self))
            let length = Int(bytes.beWord(20, as: UInt64.self))
            let directory = offset + length
            let count = Int(bytes.beWord(28, as: UInt32.self))
            let tile = try #require((0..<count).map { directory + 24 * $0 }.first { bytes.beWord($0 + 20, as: UInt32.self) >> 8 == 4 })
            #expect(bytes.beWord(tile + 20, as: UInt32.self) & 255 == 6)

            for (position, word) in [(tile + 20, UInt32(0x404)), (tile + 20, UInt32(0x206)), (tile + 16, UInt32(100))] {
                var corrupted = bytes
                corrupted.replaceBE(position, with: word)
                #expect(throws: IOError.self) { try NativeDocument.read(corrupted) }
            }
            var older = bytes
            older.replaceBE(10, with: UInt16(6))
            #expect(throws: IOError.self) { try NativeDocument.read(older) }

            let manifest = try #require(String(data: bytes[offset..<directory], encoding: .utf8))
            let variants = [
                manifest.replacingOccurrences(of: "\"rgba16u\"", with: "\"rgba16f\""),
                manifest.replacingOccurrences(of: "\"rgb\"", with: "\"grayscale\""),
                manifest.replacingOccurrences(of: "\"bitDepth\":16", with: "\"bitDepth\":8"),
                manifest.replacingOccurrences(of: "\"rgb\"", with: "\"bitmap\"")
            ]
            for variant in variants {
                try #require(variant != manifest)
                var invalid = Data(bytes.prefix(offset))
                let json = Data(variant.utf8)
                invalid.replaceBE(20, with: UInt64(json.count))
                invalid.append(json)
                invalid.append(bytes.suffix(from: directory))
                #expect(throws: (any Error).self) { try NativeDocument.read(invalid) }
            }
        }
    }

    static func fixture(gray: Bool, exact: Bool) throws -> Document {
        let format: PixelFormat = exact ? .rgba16u : .rgba16f
        let offset = IntPoint(x: -20, y: 37)
        var surface = TiledSurface(format: format)
        let words = (0..<(Tile.size * Tile.size)).map { i -> SIMD4<UInt16> in
            let value = UInt16(i)
            if exact { return SIMD4(value, gray ? value : ~value, value, UInt16(truncatingIfNeeded: 255 * i)) }
            if i == 0 { return SIMD4(0x3400, 0x3400, 0x3400, 0) }
            if i == 1 { return SIMD4(repeating: 1) }
            let color = Float16(0.25).bitPattern
            return SIMD4(color, color, color, Float16(0.5).bitPattern &- (value % 63))
        }
        let shared = words.withUnsafeBytes { Tile(format: format, bytes: $0) }
        surface.setTile(shared, at: TileCoord(x: -1, y: 0))
        surface.setTile(shared, at: TileCoord(x: 0, y: 0))
        let raster = RasterContent(surface: surface, offset: offset,
                                   declaredExtent: exact ? IntRect(x: -260, y: -4, width: 520, height: 261) : nil)
        let text = Layer(name: "Editable Type", content: .text(TextContent(string: "Native cache"), rendered: raster))
        let shape = Layer(name: "Editable Shape", content: .shape(ShapeContent(kind: .ellipse, rect: .zero), rendered: raster))
        let profile = try WorkingColorProfile(bytes: exactFixtureICC(gray: gray), origin: .embedded, intentionallyUntagged: true)
        var document = Document(size: IntSize(width: 17, height: 19), workingProfile: profile, pixelFormat: .rgba16f,
                                layers: [Layer.group("Caches", children: [text, shape]), Layer(name: "Pixels", content: .pixels(raster))])
        if gray { document.colorMode = .grayscale }
        return document
    }
}

extension Data {
    func beWord<T: FixedWidthInteger>(_ offset: Int, as: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    mutating func replaceBE<T: FixedWidthInteger>(_ offset: Int, with word: T) {
        Swift.withUnsafeBytes(of: word.bigEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
