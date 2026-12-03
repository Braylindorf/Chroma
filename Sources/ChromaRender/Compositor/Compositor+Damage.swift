import ChromaCore

/// Tracks what each canvas has rendered independently of shared cache hits or evictions.
struct CompositeDamage {
    private struct Raster {
        var revision: UInt64
        var tiles: [TileCoord: UInt64]
    }

    private var rasters: [LayerID: Raster] = [:]
    private var masks: [LayerID: UInt64] = [:]

    mutating func update(_ layers: [Layer], within bounds: IntRect) -> IntRect? {
        var dirty: IntRect?
        for layer in layers {
            if let raster = layer.raster, raster.surface.storageRevision != rasters[layer.id]?.revision {
                let tiles = raster.surface.tiles
                let previous = rasters[layer.id]?.tiles ?? [:]
                let local = bounds.offsetBy(dx: -raster.offset.x, dy: -raster.offset.y)
                let coords = TiledSurface.tileCoords(covering: local)
                var next: [TileCoord: UInt64] = [:]
                next.reserveCapacity(min(tiles.count, coords.count))

                for coord in coords {
                    let version = tiles[coord]?.version
                    next[coord] = version
                    if previous[coord] != version {
                        dirty = dirty.union(TiledSurface.tileRect(coord).offset(by: raster.offset))
                    }
                }
                rasters[layer.id] = Raster(revision: raster.surface.storageRevision, tiles: next)
            }
            if let mask = layer.mask, mask.isEnabled, masks[layer.id] != mask.revision {
                masks[layer.id] = mask.revision
                dirty = dirty.union(mask.bounds.offset(by: mask.origin))
            }
        }
        return dirty?.intersection(bounds)
    }
}
