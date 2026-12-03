// What a Move-tool click picks with Auto-Select on, shared by the click and the canvas hover outline so the
// outline always shows what a click would select.
import ChromaCore
import CoreGraphics

/// Supplies the Move tool's app-wide click preferences (the options bar's gear menu). A context that does not
/// conform gets the defaults.
@MainActor
public protocol MoveTargetingContext: AnyObject {
    /// Expand Layer Group on Click: an Auto-Select click expands the collapsed groups that hold its target.
    var expandsGroupsOnAutoSelect: Bool { get }
}

/// Auto-Select hit testing and Layer/Group resolution.
@MainActor
public enum MoveTargeting {
    /// What an Auto-Select click at `point` selects, and the groups that hold it (outermost first).
    public struct Target: Equatable, Sendable {
        public var id: LayerID
        public var ancestors: [LayerID]

        public init(id: LayerID, ancestors: [LayerID]) {
            self.id = id
            self.ancestors = ancestors
        }
    }

    /// The layer or group a Move click at `point` selects, or nil when the click keeps the current target:
    /// Auto-Select is off, a pixel selection is active (the click moves selected pixels), the click is inside
    /// the active artboard (it moves the board), or nothing visible is under the pointer.
    public static func autoSelectTarget(in doc: Document, at point: IntPoint, options: SelectionOptions) -> Target? {
        guard options.autoSelectLayer, doc.selection == nil,
              doc.activeLayer?.artboard?.rect.contains(point) != true else { return nil }
        return target(in: doc.layers, at: point, mode: options.autoSelectTarget)
    }

    /// The topmost visible layer with pixels at `point`, resolved to its outermost group in `.group` mode.
    /// Artboards are not groups here: Group picks the outermost group inside the board, and a layer that is in
    /// no group is picked itself.
    public static func target(in layers: [Layer], at point: IntPoint, mode: AutoSelectTarget) -> Target? {
        var path: [Layer] = []
        guard hit(in: layers, at: point, path: &path), let leaf = path.last else { return nil }
        let ancestors = path.dropLast()
        if mode == .group, let i = ancestors.firstIndex(where: { $0.isGroup && $0.artboard == nil }) {
            return Target(id: path[i].id, ancestors: path[..<i].map(\.id))
        }
        return Target(id: leaf.id, ancestors: ancestors.map(\.id))
    }

    /// Depth-first from the top of the stack; on a hit, `path` holds the hit layer and its ancestors, outermost
    /// first. Reads one pixel (and one mask code) per layer whose subtree it enters: a dictionary lookup each.
    private static func hit(in layers: [Layer], at point: IntPoint, path: inout [Layer]) -> Bool {
        for layer in layers.reversed() where isDrawn(layer) {
            if let mask = layer.mask, mask.isEnabled, mask.code(atDocument: point) == 0 { continue }
            if let board = layer.artboard, !board.rect.contains(point) { continue }
            path.append(layer)
            if let children = layer.children, hit(in: children, at: point, path: &path) { return true }
            if let board = layer.artboard, board.background.color.a > 0 { return true }
            if layer.raster?.pixel(atDocument: point).w ?? 0 > 0 { return true }
            if case .solidColor(let color) = layer.content, color.a > 0 { return true }
            path.removeLast()
        }
        return false
    }

    /// Whether the layer's own settings let the compositor draw it. At Fill 0% only its visible effects are drawn; a
    /// group's take the shape of its children, so a click on them still picks the child.
    private static func isDrawn(_ layer: Layer) -> Bool {
        layer.isVisible && layer.opacity > 0 && (layer.fillOpacity > 0 || layer.style?.hasVisibleEffects == true)
    }

    /// Document-space bounds of a layer's visible content: an artboard's rectangle, a fill layer's canvas,
    /// a raster's opaque pixels, or the union of a group's visible descendants. Nil when there is nothing to
    /// outline (an empty layer, an adjustment, an empty group).
    ///
    /// Scans tiles (only the outermost tile columns and rows that hold content, as `SnapBoundsCache` does) and
    /// touches no shared state, so callers run it off the main thread on a snapshot of the layer.
    public nonisolated static func contentBounds(of layer: Layer, documentBounds: IntRect) -> CGRect? {
        if let board = layer.artboard { return board.rect.cgRect }
        if let children = layer.children {
            return children.reduce(nil as CGRect?) { r, child in
                guard child.isVisible, let b = contentBounds(of: child, documentBounds: documentBounds) else { return r }
                return r?.union(b) ?? b
            }
        }
        if case .solidColor = layer.content { return documentBounds.cgRect }
        guard let raster = layer.raster else { return nil }
        return opaqueBounds(of: raster)?.cgRect
    }

    private nonisolated static func opaqueBounds(of raster: RasterContent) -> IntRect? {
        let all = raster.surface.tiles
        guard !all.isEmpty else { return nil }
        let size = TiledSurface.tileSize
        var scanned: [TileCoord: IntRect?] = [:]
        func local(_ c: TileCoord) -> IntRect? {
            if let r = scanned[c] { return r }
            let r = all[c]?.opaqueBounds()
            scanned[c] = r
            return r
        }
        let columns = Dictionary(grouping: all.keys, by: \.x), rows = Dictionary(grouping: all.keys, by: \.y)
        /// The extreme value over the first line (column or row, in `order`) that has any content.
        func edge(_ lines: [Int: [TileCoord]], _ order: [Int], _ value: (TileCoord, IntRect) -> Int,
                  _ pick: ([Int]) -> Int?) -> Int? {
            for key in order {
                if let v = pick(lines[key, default: []].compactMap { c in local(c).map { value(c, $0) } }) { return v }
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
}
