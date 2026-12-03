import ChromaCore
import Testing

@Test func uniformTilesShareStorageAndPreserveExactBitsAfterMutation() throws {
    let bits: [UInt16] = [0x8000, 0x7e42, 0x3555, 0x3c00]
    let components = (0..<Tile.componentCount).map { Float16(bitPattern: bits[$0 % 4]) }
    let tileSize = Tile.size
    let buffer = PixelBuffer(width: tileSize, height: tileSize, data: components)
    let first = TileCoord(x: -1, y: 0)
    let second = TileCoord(x: 0, y: 0)
    let firstRect = TiledSurface.tileRect(first)
    var surface = TiledSurface()
    surface.write(buffer, at: firstRect.origin)
    surface.setTile(Tile(pixels: components.map { $0 }), at: second)
    surface.prune()

    let original = surface
    let a = try #require(surface.tiles[first])
    let b = try #require(surface.tiles[second])
    #expect(a.storage === b.storage)
    let changed = IntRect(origin: firstRect.origin, size: IntSize(width: 1, height: 1))
    surface.modify(changed) { $0.setPixel(0, 0, SIMD4(1, 1, 1, 1)) }
    #expect(surface.tiles[first]?.version != a.version)
    #expect(surface.tiles[second]?.version == b.version)
    #expect(surface.read(changed).data.map(\.bitPattern) == [0x3c00, 0x3c00, 0x3c00, 0x3c00])
    #expect(original.read(changed).data.map(\.bitPattern) == bits)
    #expect(surface.read(IntRect(x: 0, y: 0, width: 1, height: 1)).data.map(\.bitPattern) == bits)

    surface.write(buffer, at: firstRect.origin)
    let restored = try #require(surface.tiles[first])
    #expect(restored.storage === b.storage)
}

@Test func deferredFillKeepsContiguousBufferAndTiledWritesEquivalent() throws {
    let size = Tile.size + 3
    let color = RGBA(r: 0.5, g: 0.25, b: 1, a: 0.75)
    let buffer = PixelBuffer(width: size, height: size, fill: color)
    let eager = PixelBuffer(width: size, height: size, data: buffer.data)
    #expect(buffer == eager)
    let origin = IntPoint(x: -3, y: -9)
    let rect = IntRect(origin: origin, size: buffer.size)
    let tiled = TiledSurface(buffer: buffer, origin: origin)
    #expect(tiled.read(rect) == eager)
    #expect(tiled.pixel(at: IntPoint(x: -4, y: 0)) == .zero)

    var copy = buffer
    copy.data[0] = 0
    #expect(copy.pixel(0, 0).x == 0)
    #expect(buffer.pixel(0, 0) == color.premultiplied)
    #expect(copy.pixel(1, 0) == buffer.pixel(1, 0))
    copy = buffer
    copy.setPixel(0, 0, .zero)
    #expect(copy.pixel(0, 0) == .zero)
    #expect(buffer.pixel(0, 0) == color.premultiplied)
}
