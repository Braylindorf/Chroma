import ChromaCore

/// Tracks what each canvas has rendered independently of shared cache hits or evictions.
struct CompositeDamage {
    private struct Raster {
        var revision: UInt64
        var tiles: [TileCoord: UInt64]
    }

    private var rasters: [LayerID: Raster] = [:]
    private var masks: [LayerID: UInt64] = [:]
    private var vectorMasks: [LayerID: (revision: UInt64, bounds: IntRect, inverted: Bool)] = [:]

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
            let before = vectorMasks[layer.id]
            let current = layer.vectorMask.flatMap { $0.affectsCoverage ? $0 : nil }
            if before?.revision != current?.revision {
                vectorMasks[layer.id] = current.map { ($0.revision, $0.bounds, $0.isInverted) }
                // Enabling or removing the clip changes the previously unbounded coverage.
                if let before, let current, before.inverted == current.isInverted {
                    dirty = dirty.union(before.bounds.union(current.bounds))
                } else {
                    dirty = dirty.union(bounds)
                }
            }
        }
        return dirty?.intersection(bounds)
    }
}
