extension RasterContent {
    /// The clip keeps the source grid, so every surviving whole tile can be shared.
    package func clippingExact16(to bounds: IntRect) -> RasterContent {
        var result = self
        if let extent = declaredExtent?.offset(by: offset) {
            let clipped = extent.intersection(bounds)
            result.declaredExtent = clipped.isEmpty ? nil : clipped.offset(by: .zero - offset)
        }
        for coord in surface.tiles.keys {
            let tile = TiledSurface.tileRect(coord).offset(by: offset)
            let keep = tile.intersection(bounds)
            if keep.isEmpty {
                result.surface.setTile(nil, at: coord)
            } else if keep != tile {
                _ = result.surface.editTileBytes(at: coord) { bytes in
                    let pixels = bytes.assumingMemoryBound(to: UInt64.self)
                    var changed = false
                    for y in 0..<Tile.size {
                        for x in 0..<Tile.size where !keep.contains(IntPoint(x: x + tile.x, y: y + tile.y)) {
                            let index = y * Tile.size + x
                            if pixels[index] != 0 {
                                pixels[index] = 0
                                changed = true
                            }
                        }
                    }
                    return changed
                }
            }
        }
        return result
    }
}
