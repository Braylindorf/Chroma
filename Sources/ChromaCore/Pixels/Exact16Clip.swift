import Darwin

extension RasterContent {
    package func clippingExact16(to bounds: IntRect) -> RasterContent {
        clipping(to: bounds)
    }

    /// Preserve native samples and the source grid so a crop can share every surviving whole tile.
    package func clipping(to bounds: IntRect) -> RasterContent {
        var result = self
        let stride = surface.format.bytesPerPixel
        let clear = TileStorage.clear(surface.format)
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
                    var changed = false
                    func erase(_ start: Int, _ count: Int) {
                        let region = bytes + start * stride
                        guard count > 0, memcmp(region, clear.baseAddress, count * stride) != 0 else { return }
                        memset(region, 0, count * stride)
                        changed = true
                    }
                    let left = keep.minX - tile.minX, right = keep.maxX - tile.minX
                    let top = keep.minY - tile.minY, bottom = keep.maxY - tile.minY
                    erase(0, top * Tile.size)
                    for y in top..<bottom {
                        erase(y * Tile.size, left)
                        erase(y * Tile.size + right, Tile.size - right)
                    }
                    erase(bottom * Tile.size, (Tile.size - bottom) * Tile.size)
                    return changed
                }
                if result.surface.tiles[coord]?.storage === clear {
                    result.surface.setTile(nil, at: coord)
                }
            }
        }
        return result
    }
}
