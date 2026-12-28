import ChromaCore

/// Tracks what each canvas has rendered independently of shared cache hits or evictions.
struct CompositeDamage {
    private struct Raster {
        var revision: UInt64
        var tiles: [TileCoord: UInt64]
    }

    private var rasters: [LayerID: Raster] = [:]
    private var masks: [LayerID: (revision: UInt64, bounds: IntRect)] = [:]
    private var vectorMasks: [LayerID: (revision: UInt64, bounds: IntRect, inverted: Bool)] = [:]

    mutating func update(_ layers: [Layer], within bounds: IntRect) -> IntRect? {
        var dirty: IntRect?
        LayerTreeStack.visit(layers) { layer in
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
            if let mask = layer.mask, mask.isEnabled {
                let effective = mask.effectiveBounds
                let old = masks.updateValue((mask.revision, effective), forKey: layer.id)
                if old?.revision != mask.revision || old?.bounds != effective {
                    let painted = old.flatMap { effective.contains($0.bounds) ? mask.paintDamage(since: $0.revision) : nil }
                    dirty = dirty.union(painted ?? (old?.bounds ?? .zero).union(effective))
                }
            }
            let before = vectorMasks[layer.id]
            let current = (layer.vectorMask ?? layer.effectShapeMask).flatMap { $0.affectsCoverage ? $0 : nil }
            if before?.revision != current?.revision {
                vectorMasks[layer.id] = current.map { ($0.revision, $0.effectiveBounds, $0.isInverted) }
                // Enabling or removing the clip changes the previously unbounded coverage.
                if let before, let current, before.inverted == current.isInverted {
                    dirty = dirty.union(before.bounds.union(current.effectiveBounds))
                } else {
                    dirty = dirty.union(bounds)
                }
            }
        }
        return dirty?.intersection(bounds)
    }
}
