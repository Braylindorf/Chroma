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
        return target(in: doc.layers, at: point, mode: options.autoSelectTarget, documentBounds: doc.bounds)
    }

    /// The topmost visible layer with pixels at `point`, resolved to its outermost group in `.group` mode.
    /// Artboards are not groups here: Group picks the outermost group inside the board, and a layer that is in
    /// no group is picked itself.
    public static func target(in layers: [Layer], at point: IntPoint, mode: AutoSelectTarget) -> Target? {
        target(in: layers, at: point, mode: mode, documentBounds: nil)
    }

    public static func target(in layers: [Layer], at point: IntPoint, mode: AutoSelectTarget,
                              documentBounds: IntRect?) -> Target? {
        var path: [Layer] = []
        guard hit(in: layers, at: point, path: &path, documentBounds: documentBounds), let leaf = path.last else { return nil }
        let ancestors = path.dropLast()
        if mode == .group, let i = ancestors.firstIndex(where: { $0.isGroup && $0.artboard == nil }) {
            return Target(id: path[i].id, ancestors: path[..<i].map(\.id))
        }
        return Target(id: leaf.id, ancestors: ancestors.map(\.id))
    }

    /// Depth-first from the top of the stack; on a hit, `path` holds the hit layer and its ancestors, outermost
    /// first. Reads one pixel (and one mask code) per layer whose subtree it enters: a dictionary lookup each.
    private static func hit(in layers: [Layer], at point: IntPoint, path: inout [Layer], documentBounds: IntRect?) -> Bool {
        var clipShows: Bool?   // whether the base of the clipping chain being walked shows its clipped layers here
        for (i, layer) in layers.enumerated().reversed() {
            let isClipped = i > 0 && layer.isClippingMask
            if !isClipped { clipShows = nil }
            guard isDrawn(layer) else { continue }
            if isClipped {
                let shows = clipShows ?? base(below: i, in: layers).map { base in
                    var covered: [Layer] = []
                    var base = base
                    guard showsClippedLayers(base) else { return false }
                    if !base.transparencyShapesLayer && !base.blendsClippedLayersAsGroup {
                        return documentBounds?.contains(point) != false && LayerCoverage(base).revealsPixel(at: point)
                    }
                    base.fillOpacity = 1
                    return hit(in: [base], at: point, path: &covered, documentBounds: documentBounds)
                } ?? false
                clipShows = shows
                guard shows else { continue }
            }
            guard LayerCoverage(layer).revealsPixel(at: point) else { continue }
            if let board = layer.artboard, !board.rect.contains(point) { continue }
            path.append(layer)
            if let children = layer.children, hit(in: children, at: point, path: &path, documentBounds: documentBounds) { return true }
            if let board = layer.artboard, board.background.color.a > 0 { return true }
            if layer.inkRaster?.sample(at: point).alpha ?? 0 > 0 { return true }
            if layer.raster?.pixel(atDocument: point).w ?? 0 > 0 { return true }
            if case .solidColor(let color) = layer.content, color.a > 0 { return true }
            if case .gradientFill(let fill) = layer.content, let documentBounds,
               fill.covers(point, in: documentBounds, for: layer) { return true }
            if case .patternFill(let fill) = layer.content, fill.isValid, documentBounds?.contains(point) != false,
               fill.sampler().pixel(at: point).w > 0 { return true }
            path.removeLast()
        }
        return false
    }

    /// Whether the layer's own settings let the compositor draw it. At Fill 0% only its visible effects are drawn; a
    /// group's take the shape of its children, so a click on them still picks the child.
    nonisolated static func isDrawn(_ layer: Layer) -> Bool {
        layer.isVisible && layer.opacity > 0 && (layer.fillOpacity > 0 || layer.style?.hasVisibleEffects == true)
    }

    /// The sibling that the clipped layer at `index` is clipped to. The bottom sibling is a base even when it
    /// keeps a clipping flag.
    nonisolated static func base(below index: Int, in layers: [Layer]) -> Layer? {
        guard index > 0 else { return nil }
        return layers[layers[..<index].lastIndex { !$0.isClippingMask } ?? 0]
    }

    /// Whether layers clipped to `base` are drawn where it has pixels. Its Fill fades them with its own content unless they
    /// blend on their own, and an adjustment has no pixels to clip to.
    nonisolated static func showsClippedLayers(_ base: Layer) -> Bool {
        base.isVisible && base.opacity > 0 && (base.fillOpacity > 0 || !base.blendsClippedLayersAsGroup) && base.kind != .adjustment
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
            var result: CGRect?, clip: CGRect?
            for (i, child) in children.enumerated() {
                // The base normally covers the clip's bounds, except where Fill hides it or its pixels don't shape the clip.
                if i > 0, child.isClippingMask {
                    guard let area = clip, isDrawn(child), child.kind != .adjustment,
                          let bounds = contentBounds(of: child, documentBounds: documentBounds)?.intersection(area),
                          !bounds.isEmpty else { continue }
                    result = result?.union(bounds) ?? bounds
                    continue
                }
                clip = nil
                if !child.transparencyShapesLayer && !child.blendsClippedLayersAsGroup && showsClippedLayers(child) {
                    let masks = LayerCoverage(child)
                    var area = documentBounds
                    if let mask = masks.pixel, mask.effectiveOutside == 0 { area = area.intersection(mask.effectiveBounds) }
                    if let mask = masks.vector, mask.effectiveOutside == 0 { area = area.intersection(mask.effectiveBounds) }
                    clip = area.cgRect
                }
                guard isDrawn(child) || showsClippedLayers(child),
                      let bounds = contentBounds(of: child, documentBounds: documentBounds) else { continue }
                if isDrawn(child) { result = result?.union(bounds) ?? bounds } else if clip == nil { clip = bounds }
            }
            return result
        }
        if [.solidColor, .gradientFill, .patternFill].contains(layer.kind) { return documentBounds.cgRect }
        if let raster = layer.inkRaster {
            return RasterAlphaBounds.bounds(in: raster.tiles, at: raster.offset) { $0.opaqueBounds() }?.cgRect
        }
        guard let raster = layer.raster else { return nil }
        return RasterAlphaBounds.bounds(in: raster.surface.tiles, at: raster.offset) { $0.opaqueBounds() }?.cgRect
    }
}
