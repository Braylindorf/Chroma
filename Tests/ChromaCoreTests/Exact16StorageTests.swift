import ChromaCore
import Testing

@Suite struct Exact16StorageTests {
    @Test func uniqueMaskPlanesStayInPlaceDuringDenseEdits() throws {
        func address<T>(_ samples: [T]) -> UInt {
            samples.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        }
        var mask = LayerMask(size: IntSize(width: 32, height: 32), fill: 0)
        let byteAddress = address(mask.buffer.data)
        mask.buffer.data[0] = 1
        #expect(address(mask.buffer.data) == byteAddress)
        #expect(mask.code(atDocument: .zero) == 257)

        mask.promoteTo16Bit()
        let wordAddress = try #require(mask.wordBuffer.map { address($0.data) })
        mask.wordBuffer?.data[0] = 12345
        #expect(mask.wordBuffer.map { address($0.data) } == wordAddress)
        #expect(mask.code(atDocument: .zero) == 12345)
    }

    @Test func interningPruningAndNoOpEditsKeepHiddenWords() throws {
        let coord = TileCoord(x: -1, y: 2)
        let uniform = Array(repeating: SIMD4<UInt16>(0x1234, 0x1235, 0x1236, 0), count: Tile.size * Tile.size)
        let tile = uniform.withUnsafeBytes { Tile(format: .rgba16u, bytes: $0) }
        let twin = uniform.withUnsafeBytes { Tile(format: .rgba16u, bytes: $0) }
        let half = uniform.withUnsafeBytes { Tile(format: .rgba16f, bytes: $0) }
        #expect(twin.storage === tile.storage)
        #expect(half.storage !== tile.storage)
        #expect(tile.uniformPixelBits == 0x0000_1236_1235_1234)
        var surface = TiledSurface(format: .rgba16u)
        surface.setTile(tile, at: coord)
        surface.setTile(Tile(format: .rgba16u), at: .init(x: 0, y: 0))
        surface.prune()
        #expect(surface.tiles.count == 1)
        #expect(surface.losslessBounds() == TiledSurface.tileRect(coord))
        #expect(surface.contentBounds() == nil)
        let revision = surface.storageRevision
        #expect(!surface.editTileBytes(at: coord) { _ in false })
        let afterNoOp = try #require(surface.tiles[coord])
        #expect(afterNoOp.version == tile.version && afterNoOp.storage === tile.storage)
        #expect(surface.storageRevision == revision)
        #expect(afterNoOp.withUnsafeBytes { a in uniform.withUnsafeBytes { b in a.elementsEqual(b) } })
        #expect(surface.editTileBytes(at: coord) { raw in
            raw.storeBytes(of: UInt16(1), toByteOffset: 6, as: UInt16.self)
            return true
        })
        #expect(surface.tiles[coord]?.storage !== tile.storage)
        #expect(tile.isFullyTransparent)
        #expect(surface.contentBounds() == IntRect(origin: TiledSurface.tileRect(coord).origin, size: IntSize(width: 1, height: 1)))
    }

    #if DEBUG
    @Test func legacyModifyDiagnosesAnExactSurface() async {
        await #expect(processExitsWith: .failure) {
            var surface = TiledSurface(format: .rgba16u)
            surface.modify(IntRect(x: 0, y: 0, width: 1, height: 1)) { _ in }
        }
    }
    #else
    @Test func legacyModifyLeavesAnExactSurfaceIntact() {
        var surface = TiledSurface(format: .rgba16u)
        let rect = IntRect(x: 0, y: 0, width: 1, height: 1)
        surface.fill(premultiplied: SIMD4(0.8, 0.4, 0.5, 1), in: rect)
        let revision = surface.storageRevision
        surface.modify(rect) { _ in Issue.record("The legacy closure ran for an exact surface.") }
        #expect(surface.storageRevision == revision)
    }
    #endif

    @Test func explicitFormatConversionExpandsAllStraightWords() throws {
        let bytes = Array(repeating: SIMD4<UInt8>(17, 123, 254, 0), count: Tile.size * Tile.size)
        let tile = bytes.withUnsafeBytes { Tile(format: .rgba8, bytes: $0) }
        let coord = TileCoord(x: 0, y: 0)
        var surface = TiledSurface(format: .rgba8)
        surface.setTile(tile, at: coord)
        var document = Document(size: IntSize(width: 256, height: 256), layers: [Layer(name: "Hidden", content: .pixels(.init(surface: surface)))])
        document.convertPixelFormat(to: .rgba16u)
        #expect(document.pixelFormat == .rgba16u && document.bitDepth == .sixteen)
        let exact = try #require(document.activeLayer?.raster?.surface.tiles[coord])
        #expect(exact.withUnsafeBytes { $0.load(as: SIMD4<UInt16>.self) } == SIMD4(4369, 31611, 65278, 0))
        document.convertPixelFormat(to: .rgba8)
        #expect(document.activeLayer?.raster?.surface.tiles[coord]?.storage === tile.storage)
    }
}
