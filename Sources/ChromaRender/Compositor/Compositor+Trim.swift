import ChromaCore
import Foundation

extension Compositor {
    /// Read the same full-resolution pixels as the color sampler, including effects across tile boundaries.
    /// An offset shadow may be the only thing on the canvas, so include the halo before intersecting it.
    package func trimBounds(_ document: Document, transparent: Bool) throws -> IntRect? {
        let canvas = document.bounds
        guard !canvas.isEmpty else { return nil }
        let corner = transparent ? SIMD4<Float>.zero
            : try samplePrecise(document, in: IntRect(x: 0, y: 0, width: 1, height: 1)).colors[0]
        func differs(_ color: SIMD4<Float>) -> Bool { transparent ? color.w > 0 : color != corner }
        var found: IntRect?
        func scan(_ rect: IntRect) throws {
            guard found?.contains(rect) != true else { return }
            let pixels = try autoreleasepool { try samplePrecise(document, in: rect).colors }
            for i in 0..<rect.height {
                // Try the top and bottom first. Most of an opaque tile then needs no scan.
                let y = i.isMultiple(of: 2) ? i / 2 : rect.height - 1 - i / 2
                let start = y * rect.width
                let row = pixels[start..<(start + rect.width)]
                guard let first = row.firstIndex(where: differs), let last = row.lastIndex(where: differs) else { continue }
                found = found.union(IntRect(x: rect.x + first - start, y: rect.y + y, width: last - first + 1, height: 1))
                if found?.contains(rect) == true { break }
            }
        }

        if corner == .zero, let tiles = Self.possibleTrimTiles(in: document) {
            for tile in tiles {
                try scan(TiledSurface.tileRect(tile).intersection(canvas))
                if found == canvas { break }
            }
        } else {
            // A fill can cover the canvas. Clear space also counts when the top-left color isn't clear.
            let step = Self.compositeChunk
            let lastX = (canvas.width - 1) / step, lastY = (canvas.height - 1) / step
            for row in 0...lastY {
                let y = (row.isMultiple(of: 2) ? row / 2 : lastY - row / 2) * step
                for col in 0...lastX {
                    let x = (col.isMultiple(of: 2) ? col / 2 : lastX - col / 2) * step
                    try scan(IntRect(x: x, y: y, width: step, height: step).intersection(canvas))
                    if found == canvas { return found }
                }
            }
        }
        return found
    }

    /// Bound sparse documents by occupied tiles and cached shape outlines, allowing for all the effects on the way up the tree.
    /// Return nil when procedural content could paint anywhere.
    private static func possibleTrimTiles(in document: Document) -> Set<TileCoord>? {
        var tiles = Set<TileCoord>()
        func include(_ source: IntRect, padding: Int) -> Bool {
            let area = source.insetBy(dx: -padding, dy: -padding).intersection(document.bounds)
            // Switch to a streaming scan before large or deeply nested halos grow the index unbounded.
            guard area.area <= 4096 * Tile.size * Tile.size, tiles.count <= 8192 else { return false }
            tiles.formUnion(TiledSurface.tileCoords(covering: area))
            return true
        }
        var pending = [(document.layers, 0)]
        while let (layers, inherited) = pending.popLast() {
            for (index, layer) in layers.enumerated() where layer.isVisible && layer.opacity > 0 {
                // A clip cannot add coverage outside its base.
                if index > 0 && layer.isClippingMask { continue }
                if !layer.transparencyShapesLayer && (layer.style?.drawsEffects == true || layer.separatesClippedLayers) {
                    return nil
                }
                var padding = inherited
                if let style = layer.style, style.drawsEffects {
                    padding += LayerStyleParameters(style, light: document.globalLight, factor: 1).padding
                    // A cached PSD gradient can fade out before the outline that shapes its effects.
                    if let shape = layer.activeEffectShapeMask {
                        guard shape.effectiveOutside == 0, include(shape.effectiveBounds, padding: padding) else { return nil }
                    }
                }
                if let raster = layer.raster {
                    for coord in raster.surface.tiles.keys {
                        let source = TiledSurface.tileRect(coord).offset(by: raster.offset)
                        guard include(source, padding: padding) else { return nil }
                    }
                } else if let children = layer.children {
                    if let board = layer.artboard, board.background.color.a > 0 { return nil }
                    pending.append((children, padding))
                } else if layer.kind != .adjustment { return nil }
            }
        }
        return tiles
    }
}
