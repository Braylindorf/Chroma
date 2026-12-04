// Cheap content bounds for snapping, cached per tile version.
import ChromaCore
import CoreGraphics

/// Tight content bounds of rasters without rescanning pixels on every drag.
///
/// Each tile's opaque bounds are cached under its `Tile.version`. Versions are globally unique
/// (`Revision.next()`), so one shared cache serves every document and a tile that changes simply gets
/// a new entry. A layer's bounds are then the union of its tiles' cached bounds: a dictionary lookup per
/// tile, and a pixel scan only for tiles edited since the last query.
@MainActor
public enum SnapBoundsCache {
    /// Tile version → opaque bounds inside the tile (tile-local), nil when fully transparent.
    private static var tiles: [UInt64: IntRect?] = [:]
    /// Above this many entries the cache starts over (stale versions are never looked up again).
    static let capacity = 65_536
    /// Tiles scanned since launch (tests check that a second query scans nothing).
    public private(set) static var scans = 0

    /// Opaque content bounds of `raster` in document coordinates.
    ///
    /// Only the outermost tile columns and rows that hold any content are looked at: a full-canvas photo
    /// reads its perimeter tiles, not every tile.
    public static func bounds(of raster: RasterContent) -> IntRect? {
        if tiles.count > capacity { tiles.removeAll(keepingCapacity: true) }
        let all = raster.surface.tiles
        guard !all.isEmpty else { return nil }
        let size = TiledSurface.tileSize
        func local(_ coord: TileCoord) -> IntRect? {
            guard let tile = all[coord] else { return nil }
            if let cached = tiles[tile.version] { return cached }
            let r = PixelBuffer(width: size, height: size, data: tile.pixels).opaqueBounds()
            tiles[tile.version] = r
            scans += 1
            return r
        }
        let columns = Dictionary(grouping: all.keys, by: \.x), rows = Dictionary(grouping: all.keys, by: \.y)
        /// The extreme value over the first line (column or row, in `order`) that has any content.
        func edge(_ lines: [Int: [TileCoord]], _ order: [Int], _ value: (TileCoord, IntRect) -> Int, _ pick: ([Int]) -> Int?) -> Int? {
            for key in order {
                let values = lines[key, default: []].compactMap { c in local(c).map { value(c, $0) } }
                if let v = pick(values) { return v }
            }
            return nil
        }
        let xs = columns.keys.sorted(), ys = rows.keys.sorted()
        guard let minX = edge(columns, xs, { c, r in c.x * size + r.minX }, { $0.min() }),
              let maxX = edge(columns, xs.reversed(), { c, r in c.x * size + r.maxX }, { $0.max() }),
              let minY = edge(rows, ys, { c, r in c.y * size + r.minY }, { $0.min() }),
              let maxY = edge(rows, ys.reversed(), { c, r in c.y * size + r.maxY }, { $0.max() }) else { return nil }
        return IntRect(x: minX + raster.offset.x, y: minY + raster.offset.y, width: maxX - minX, height: maxY - minY)
    }

    /// Bounds used to snap to (or with) a layer: its drawn pixels, a fill layer's canvas, nothing for
    /// groups and adjustments. Text and shape layers use their rendered pixels.
    public static func bounds(of layer: Layer, documentBounds: IntRect) -> CGRect? {
        if let board = layer.artboard { return board.rect.cgRect }
        if layer.kind == .solidColor || layer.kind == .gradientFill { return documentBounds.cgRect }
        guard let raster = layer.raster, let r = bounds(of: raster) else { return nil }
        return r.cgRect
    }
}
