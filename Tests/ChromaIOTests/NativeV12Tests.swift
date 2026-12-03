import ChromaCore
import Compression
import Foundation
import Testing
@testable import ChromaIO

@Suite struct NativeV12Tests {
    @Test(arguments: [PixelFormat.rgba8, .rgba16f])
    func predictorRoundTripsRawBits(format: PixelFormat) throws {
        let size = Tile.size * Tile.size * format.bytesPerPixel
        for photographic in [false, true] {
            var state: UInt64 = 0x78efba18
            let bytes = Data((0..<size).map { i -> UInt8 in
                state = state &* 2_862_933_555_777_941_757 &+ 3_037_000_493
                let noise = UInt8(truncatingIfNeeded: state >> 32)
                if !photographic { return noise }
                let pixel = i / format.bytesPerPixel
                let value = (pixel % Tile.size) / 2 + (pixel / Tile.size) / 4 + Int(noise & 7)
                return i % format.bytesPerPixel == format.bytesPerPixel - 1 ? 255 : UInt8(value)
            })
            var predicted = bytes.withUnsafeBytes { NativeTileCodec.predict($0, format: format) }
            let restored = try NativeTileCodec.restore(&predicted, format: format)
            #expect(bytes == restored.withUnsafeBytes { Data($0) })
        }
    }

    @Test func mixedSurfacesAndSharedStorage() async throws {
        let shared = Tile(pixels: PixelBuffer(width: Tile.size, height: Tile.size, fill: .white).data, format: .rgba8)
        let uniform = Tile(pixels: PixelBuffer(width: Tile.size, height: Tile.size,
                                               fill: RGBA(r: 0.42, g: 0.27, b: 0.9)).data, format: .rgba16f)
        var colored = TiledSurface(format: .rgba8)
        colored.setTile(shared, at: TileCoord(x: -1, y: 0))
        colored.setTile(shared, at: TileCoord(x: 0, y: 0))
        var wide = TiledSurface(format: .rgba16f)
        wide.setTile(uniform, at: TileCoord(x: 0, y: 0))
        let rawHalf = (0..<(Tile.componentCount * 2)).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 7)) }
        let sharedHalf = rawHalf.withUnsafeBytes { Tile(format: .rgba16f, bytes: $0) }
        wide.setTile(sharedHalf, at: TileCoord(x: 1, y: 0))
        wide.setTile(sharedHalf, at: TileCoord(x: 2, y: 0))
        let layer = Layer(name: "shared", content: .pixels(RasterContent(surface: colored, offset: IntPoint(x: 13, y: -9))))
        let half = Layer(name: "wide", content: .pixels(RasterContent(surface: wide)))
        var withMask = half
        let size = IntSize(width: 1500, height: 600)
        var mask = LayerMask(size: size, fill: 194)
        mask.buffer[901, 564] = 17
        withMask.mask = mask
        let document = Document(size: size, pixelFormat: .rgba8, layers: [layer, withMask])

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("mixed.chroma")
        // The save uses a Sendable snapshot on a background task.
        try await Task.detached { try DocumentIO.writeNative(document, to: path) }.value
        let file = try Data(contentsOf: path)
        var header = ByteReader(file)
        try header.skip(8)
        #expect(try header.u16() == 1)
        #expect(try header.u16() == 5)
        try header.skip(16)
        #expect(try header.u32() == 6) // Three storages, two mask bands, one preview.
        let restored = try DocumentIO.read(from: path)
        #expect(restored.pixelFormat == .rgba8)
        #expect(restored.layers[1].mask?.buffer == mask.buffer)
        for (source, target) in zip(document.layers, restored.layers) {
            let a = try #require(source.raster)
            let b = try #require(target.raster)
            #expect(a.offset == b.offset)
            #expect(a.surface.format == b.surface.format)
            for (coordinate, tile) in a.surface.tiles {
                let restoredTile = try #require(b.surface.tiles[coordinate])
                #expect(tile.format == restoredTile.format)
                #expect(tile.withUnsafeBytes { Data($0) } == restoredTile.withUnsafeBytes { Data($0) })
            }
        }
        let tiles = try #require(restored.layers[0].raster?.surface.tiles)
        #expect(tiles[TileCoord(x: -1, y: 0)]?.storage === tiles[TileCoord(x: 0, y: 0)]?.storage)
        let wideTiles = try #require(restored.layers[1].raster?.surface.tiles)
        #expect(wideTiles[TileCoord(x: 1, y: 0)]?.storage === wideTiles[TileCoord(x: 2, y: 0)]?.storage)
    }

    @Test func rgba8NonuniformRoundTripPreservesLowAlphaAndHiddenColor() throws {
        var bytes = [UInt8](repeating: 0, count: Tile.componentCount)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = UInt8(truncatingIfNeeded: i / 4)
            bytes[i + 1] = UInt8(truncatingIfNeeded: i / 17)
            bytes[i + 2] = 201
            bytes[i + 3] = UInt8(truncatingIfNeeded: i / 21) & 7
        }
        let tile = bytes.withUnsafeBytes { Tile(format: .rgba8, bytes: $0) }
        var surface = TiledSurface(format: .rgba8)
        let coordinate = TileCoord(x: 0, y: 0)
        surface.setTile(tile, at: coordinate)
        let layer = Layer(name: "Alpha", content: .pixels(RasterContent(surface: surface)))
        let doc = Document(size: IntSize(width: Tile.size, height: Tile.size), layers: [layer])
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("alpha.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let result = try DocumentIO.read(from: url)
            let restored = try #require(result.layers.first?.raster?.surface.tiles[coordinate])
            #expect(restored.withUnsafeBytes { Array($0) } == bytes)
        }
    }

    @Test(arguments: [UInt16(0), 1])
    func readsLegacyContainer(minor: UInt16) throws {
        let doc = try NativeDocument.read(legacyNativeFixture(minor: minor))
        #expect(doc.pixelFormat == .rgba16u)
        #expect(doc.activeLayer?.raster?.surface.format == .rgba16u)
        #expect(doc.activeLayer?.raster?.pixel(atDocument: .zero) == SIMD4<Float>(1, 1, 1, 1))
        #expect(doc.selection?.mask.data == [0, 20, 33, 255])
    }
}

/// Independent v1.0/v1.1 fixture. Legacy tiles have no format field and always contain Float16.
func legacyNativeFixture(minor: UInt16) throws -> Data {
    func json<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
    }
    let id = LayerID()
    let size = IntSize(width: 2, height: 2)
    let raw = PixelBuffer(width: Tile.size, height: Tile.size, fill: .white).data.withUnsafeBytes { Data($0) }
    let packed = try #require(FileIO.compress(raw, algorithm: COMPRESSION_LZFSE))
    let selection = Data([0, 20, 33, 255])
    let preview = Data([0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10])
    var manifest: [String: Any] = [
        "size": try json(size), "resolution": 72, "colorProfile": try json(ColorProfile.sRGB),
        "selection": ["size": try json(size), "chunk": 1],
        "activeLayerID": try json(id), "selectedLayerIDs": try json(Set([id])), "guides": [],
        "layers": [[
            "id": try json(id), "name": "Background", "isVisible": true, "opacity": 1, "fillOpacity": 1,
            "blendMode": try json(BlendMode.normal), "locks": try json(LayerLocks.position), "isClippingMask": false,
            "content": ["pixels": ["_0": ["offset": try json(IntPoint.zero),
                                          "tiles": [["coordinate": try json(TileCoord(x: 0, y: 0)), "chunk": 0]]]]]
        ]]
    ]
    if minor >= 1 { manifest["globalLight"] = try json(GlobalLight()) }
    let jsonData = try JSONSerialization.data(withJSONObject: manifest)
    var bytes = NativeDocument.magic
    bytes.appendBE(UInt16(1))
    bytes.appendBE(minor)
    bytes.appendBE(UInt64(36 + packed.count + selection.count + preview.count))
    bytes.appendBE(UInt64(jsonData.count))
    bytes.appendBE(UInt32(3))
    bytes.appendBE(UInt32(2))
    bytes.append(packed)
    bytes.append(selection)
    bytes.append(preview)
    bytes.append(jsonData)
    var offset = 36
    for (stored, expanded, codec) in [(packed.count, raw.count, 1), (selection.count, selection.count, 0), (preview.count, preview.count, 0)] {
        bytes.appendBE(UInt64(offset))
        bytes.appendBE(UInt64(stored))
        bytes.appendBE(UInt32(expanded))
        bytes.appendBE(UInt32(codec))
        offset += stored
    }
    return bytes
}
