import ChromaCore

/// Each worker holds the last source storage it read. Walks within that tile and
/// bilinear taps that share a tile avoid re-indexing the raster's tile dictionary.
struct FilterRasterTiles: Sendable {
    private let raster: RasterContent
    private var bounds: IntRect = .zero
    private var storage: TileStorage?

    init(_ raster: RasterContent) {
        self.raster = raster
    }

    @inline(__always)
    private mutating func tileIndex(_ x: Int, _ y: Int) -> Int {
        if x < bounds.minX || x >= bounds.maxX || y < bounds.minY || y >= bounds.maxY {
            let coord = TileCoord(x: floorDiv(x - raster.offset.x, Tile.size),
                                  y: floorDiv(y - raster.offset.y, Tile.size))
            bounds = TiledSurface.tileRect(coord).offset(by: raster.offset)
            storage = raster.surface.tiles[coord]?.storage
        }
        return (y - bounds.y) * Tile.size + x - bounds.x
    }

    @inline(__always)
    mutating func pixel(_ x: Int, _ y: Int, format: PixelFormat) -> SIMD4<Float> {
        let index = tileIndex(x, y)
        guard let storage else { return .zero }
        return PixelConversion.read(storage.baseAddress, at: index, format: format)
    }

    @inline(__always)
    mutating func word(_ x: Int, _ y: Int) -> SIMD4<UInt16> {
        let index = tileIndex(x, y)
        guard let storage else { return .zero }
        return storage.baseAddress.load(fromByteOffset: index * 8, as: SIMD4<UInt16>.self)
    }
}
