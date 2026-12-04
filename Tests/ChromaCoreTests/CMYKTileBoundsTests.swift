import ChromaCore
import Testing

/// Placement bounds follow the alpha plane alone, to the pixel.
@Test(arguments: CMYKFormat.allCases)
func inkTileBoundsAreThoseOfTheCoveredPixels(format: CMYKFormat) {
    let hidden = CMYKSample(ink: [3, 5, 7, format.maximum], alpha: 0)
    let shown = CMYKSample(ink: [0, 0, 0, 0], alpha: 1)
    let last = Tile.size - 1
    func bounds(_ points: [(Int, Int)]) -> (IntRect?, Bool) {
        var raster = CMYKRaster(format: format)
        raster.fill(IntRect(x: 0, y: 0, width: Tile.size, height: Tile.size), with: hidden)
        for (x, y) in points { raster.edit(IntRect(x: x, y: y, width: 1, height: 1)) { _, _ in shown } }
        guard let tile = raster.tiles[TileCoord(x: 0, y: 0)] else { return (nil, false) }
        return (tile.opaqueBounds(), tile.hasCoverage)
    }
    #expect(bounds([]) == (nil, false))
    for points in [[(0, 0)], [(last, last)], [(0, last), (last, 0)], [(13, 40), (12, 41), (14, 42)],
                   [(14, 40), (12, 41), (13, 42)], [(200, 9), (30, 9), (31, 90)]] {
        let xs = points.map(\.0), ys = points.map(\.1)
        let expected = IntRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()! + 1, height: ys.max()! - ys.min()! + 1)
        #expect(bounds(points) == (expected, true))
    }
}
