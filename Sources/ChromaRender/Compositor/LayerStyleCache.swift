import ChromaCore
import Metal

/// Per-compositor state. Geometry tiles are independent of the canvas target and can
/// be reused when the backdrop, viewport, or a layer outside their halo changes.
final class LayerStyleCache {
    struct Dependency: Equatable {
        let layer: LayerSignature
        let versions: [TileCoord: UInt64]
        let exact: Bool
        let maskRevision: UInt64?
        let vectorMaskRevision: UInt64?
        let transformRevision: UInt64?
        let alignment: IntRect?
    }

    struct TileKey: Hashable {
        let layer: LayerID
        let rect: IntRect
        var isFill = false
    }

    struct Geometry {
        let source: CompositePlane
        let masks: (any MTLTexture)?
        /// Content stored separately only when its transparency doesn't shape the effects.
        var paint: CompositePlane? = nil
        var residency: [Metal4Residency.Lease] = []
        var bytes: Int { source.texture.allocatedSize + (masks?.allocatedSize ?? 0) + (paint?.texture.allocatedSize ?? 0) }
    }

    struct Fill {
        let value: GradientFill
        let bounds: IntRect
        let table: [SIMD4<Float>]
    }

    struct PatternKey: Hashable {
        let pixels: PatternFillPixels
        let first: PatternFillSource
        let second: PatternFillSource
    }

    struct PatternBuffers {
        let first: any MTLBuffer
        let second: any MTLBuffer
    }

    // Pixel stages survive viewport and layer-placement changes. Only composited tiles depend on placement.
    var patternBuffers = RenderTextureLRU<PatternKey, PatternBuffers>(budget: 96 * 1024 * 1024)

    private struct Entry {
        let dependencies: [Dependency]
        let geometry: Geometry
        var touched: UInt64
    }

    private struct TileBounds {
        let version: UInt64
        let bounds: IntRect?
    }

    private var entries: [TileKey: Entry] = [:]
    var cachedFillTexels: Int {
        entries.keys.reduce(0) { $0 + ($1.isFill ? $1.rect.area : 0) }
    }

    var cachedStyleTexels: Int {
        entries.keys.reduce(0) { $0 + ($1.isFill ? 0 : $1.rect.area) }
    }

    private var shapeMaskRevisions: [LayerID: UInt64] = [:]
    private(set) var paintedShapeMasks: Set<LayerID> = []
    private var boundsCache: [LayerID: [TileCoord: TileBounds]] = [:]
    private(set) var parameters: [LayerID: LayerStyleParameters] = [:]
    private(set) var fills: [LayerID: Fill] = [:]
    private(set) var patterns: [LayerID: PatternFill] = [:]
    private(set) var alignments: [LayerID: IntRect] = [:]
    private(set) var dirtyPadding = 0
    private(set) var canvas: IntRect = .zero
    private(set) var domain: IntRect = .zero
    private var effectBounds: IntRect?
    private(set) var grid = DisplayGrid.full
    private(set) var documentBounds: IntRect = .zero
    var effectTiles: DisplayGrid { DisplayGrid(factor: grid.factor == 1 ? 1 : 2) }
    private var frame: UInt64 = 0
    private var bytes = 0
    private let budget: Int

    init(budget: Int = 192 * 1024 * 1024) { self.budget = budget }

    func removeAll(keepingPatternBuffers: Bool = false) {
        entries.removeAll()
        if !keepingPatternBuffers { patternBuffers.removeAll() }
        parameters.removeAll()
        fills.removeAll()
        patterns.removeAll()
        boundsCache.removeAll()
        shapeMaskRevisions.removeAll()
        paintedShapeMasks.removeAll()
        alignments.removeAll()
        bytes = 0
        dirtyPadding = 0
        canvas = .zero
        domain = .zero
    }

    /// Returns true if procedural paint changed outside the reported pixel damage.
    func prepare(_ plan: [RenderLayer], canvas documentBounds: IntRect, light: GlobalLight, scopeChanged: Bool,
                 grid: DisplayGrid = .full, effectDomain: IntRect? = nil) -> Bool {
        frame &+= 1
        if self.documentBounds != documentBounds || self.grid != grid || effectBounds != effectDomain || scopeChanged {
            removeAll(keepingPatternBuffers: true)
        }
        self.documentBounds = documentBounds
        effectBounds = effectDomain
        self.grid = grid
        let canvas = grid.covering(documentBounds)
        self.canvas = canvas
        var active = Set<LayerID>()
        var activeFills = Set<LayerID>()
        var fillAlignmentChanged = false
        var compositionPadding = 0
        var nextMaskRevisions: [LayerID: UInt64] = [:]
        paintedShapeMasks.removeAll(keepingCapacity: true)
        dirtyPadding = 0

        // Swift can reserve a large frame for the style and fill temporaries.
        // Keep pending siblings and accumulated padding off the call stack.
        var pending: [(ArraySlice<RenderLayer>, Int)] = [(plan[...], 0)]
        while let (nodes, ancestorPadding) = pending.popLast() {
            for index in nodes.indices where nodes[index].isDrawn {
                let node = nodes[index]
                let layer = node.layer
                var padding = 0
                if node.includesLayer, case .gradientFill(let fill) = layer.content {
                    let id = layer.id
                    patterns[id] = nil
                    var source = layer
                    if let mask = node.transformedVectorMask { source.vectorMask = mask }
                    let bounds = fill.bounds(in: documentBounds, for: source, movedMask: node.transform?.linkedMaskBounds)
                    let previous = fills[id]
                    if previous?.value != fill || previous?.bounds != bounds {
                        if let previous, previous.bounds != bounds { fillAlignmentChanged = true }
                        let table: [SIMD4<Float>]
                        if let previous, previous.value.gradient == fill.gradient { table = previous.table }
                        else { table = fill.gradient.lut().map(\.simd) }
                        fills[id] = Fill(value: fill, bounds: bounds, table: table)
                        for key in entries.keys where key.layer == id { remove(key) }
                    }
                    activeFills.insert(id)
                }
                if node.includesLayer, case .patternFill(var fill) = layer.content, fill.isValid {
                    let id = layer.id
                    fills[id] = nil
                    if fill.linkWithLayer, let transform = node.transform?.vectorAffine {
                        fill = fill.applying(transform)
                    }
                    if fill.isValid {
                        if patterns[id] != fill {
                            if patterns[id] != nil { fillAlignmentChanged = true }
                            patterns[id] = fill
                            for key in entries.keys where key.layer == id { remove(key) }
                        }
                        activeFills.insert(id)
                    }
                }
                if node.includesLayer, layer.kind != .adjustment, var style = layer.style, style.drawsEffects {
                    if let overlay = style.patternOverlay, overlay.linkWithLayer,
                       let preview = node.transform, !preview.isIdentity, preview.source.selection == nil,
                       let affine = preview.vectorAffine {
                        let mapped = overlay.fill.applying(affine)
                        if mapped.isValid { style.patternOverlay?.fill = mapped }
                    }
                    let id = layer.id
                    if parameters[id]?.style != style || parameters[id]?.light != light {
                        let previous = parameters[id]
                        let next = LayerStyleParameters(style, light: light, factor: grid.factor)
                        if previous?.pattern != next.pattern
                            || (next.pattern != nil && previous?.style.patternOverlay != next.style.patternOverlay) {
                            fillAlignmentChanged = true
                        }
                        parameters[id] = next
                        for key in entries.keys where key.layer == id { remove(key) }
                    }
                    active.insert(id)
                    if !layer.layerMaskHidesEffects, let mask = layer.mask, mask.isEnabled {
                        nextMaskRevisions[id] = mask.revision
                        if let previous = shapeMaskRevisions[id], mask.paintDamage(since: previous) != nil {
                            paintedShapeMasks.insert(id)
                        }
                    }
                    padding = parameters[id]?.padding ?? 0
                }
                dirtyPadding = max(dirtyPadding, ancestorPadding + padding)
                compositionPadding = max(compositionPadding, ancestorPadding)
                if !node.children.isEmpty {
                    if index + 1 < nodes.endIndex { pending.append((nodes[(index + 1)...], ancestorPadding)) }
                    pending.append((node.children[...], ancestorPadding + padding))
                    break
                }
            }
        }
        shapeMaskRevisions = nextMaskRevisions
        domain = (effectDomain.map(grid.covering) ?? canvas).insetBy(dx: -compositionPadding, dy: -compositionPadding)
        for id in parameters.keys where !active.contains(id) {
            if parameters[id]?.pattern != nil { fillAlignmentChanged = true }
            parameters[id] = nil
        }
        for id in fills.keys where !activeFills.contains(id) { fills[id] = nil }
        for id in patterns.keys where !activeFills.contains(id) { patterns[id] = nil }
        for key in entries.keys where !(key.isFill ? activeFills : active).contains(key.layer) { remove(key) }

        let previous = alignments
        alignments.removeAll(keepingCapacity: true)
        var measured = Set<LayerID>()
        func align(_ nodes: [RenderLayer]) {
            for node in nodes where node.isDrawn {
                if parameters[node.layer.id]?.needsAlignedBounds == true {
                    let bounds = contentBounds(node, measured: &measured)
                    alignments[node.layer.id] = maskedBounds(bounds, of: node, shaping: true) ?? documentBounds
                }
                align(node.children)
            }
        }
        align(plan)
        for id in boundsCache.keys where !measured.contains(id) { boundsCache[id] = nil }
        return fillAlignmentChanged || alignments != previous
    }

    /// Small mask edits share a single source halo across their damaged output.
    func usesPaintRegion(for layer: LayerID, region: IntRect) -> Bool {
        paintedShapeMasks.contains(layer) && region.width <= 512 && region.height <= 512
    }

    /// A styled layer draws its own content over its effect geometry and sample halo.
    /// Sibling layers only need source textures for the rectangle actually being composited.
    func contentRegion(for layer: LayerID, drawnIn region: IntRect) -> IntRect {
        guard let style = parameters[layer], !style.effects.isEmpty else { return region }
        let clipped = region.intersection(domain)
        guard !clipped.isEmpty else { return .zero }
        if usesPaintRegion(for: layer, region: clipped) {
            return clipped.insetBy(dx: -style.padding, dy: -style.padding).union(region)
        }
        let side = Tile.size / effectTiles.factor
        let x = floorDiv(clipped.minX, side) * side
        let y = floorDiv(clipped.minY, side) * side
        let right = -floorDiv(-clipped.maxX, side) * side
        let bottom = -floorDiv(-clipped.maxY, side) * side
        return IntRect(x: x, y: y, width: right - x, height: bottom - y)
            .intersection(domain).insetBy(dx: -style.padding, dy: -style.padding).union(region)
    }

    private func contentBounds(_ node: RenderLayer, measured: inout Set<LayerID>) -> IntRect? {
        let layer = node.layer
        if !layer.transparencyShapesLayer, parameters[layer.id] != nil { return documentBounds }
        if layer.vectorMask == nil, !layer.vectorMaskHidesEffects,
           let shape = node.transformedEffectShapeMask ?? layer.effectShapeMask,
           shape.affectsCoverage, parameters[layer.id] != nil {
            return shape.effectiveOutside == 0 ? shape.effectiveBounds : documentBounds
        }
        if node.hasTransformedRaster, let transform = node.transform {
            let remainder = transform.source.remainder
            return transform.bounds.union(remainder?.surface.allocatedBounds?.offset(by: remainder?.offset ?? .zero) ?? .zero)
        }
        if let raster = layer.raster {
            measured.insert(layer.id)
            var local = boundsCache[layer.id] ?? [:]
            for coord in local.keys where raster.surface.tiles[coord] == nil { local[coord] = nil }
            var bounds: IntRect?
            for (coord, tile) in raster.surface.tiles {
                if local[coord]?.version != tile.version {
                    local[coord] = TileBounds(version: tile.version, bounds: Self.opaqueBounds(tile))
                }
                if let rect = local[coord]?.bounds {
                    bounds = bounds.union(rect.offset(by: TiledSurface.tileRect(coord).origin + raster.offset))
                }
            }
            boundsCache[layer.id] = local
            return bounds
        }

        if case .solidColor(let color) = layer.content, color.a > 0 { return documentBounds }
        if case .gradientFill(let fill) = layer.content, fill.gradient.stops.contains(where: { $0.color.a > 0 }) {
            return documentBounds
        }
        if patterns[layer.id] != nil { return documentBounds }
        if let board = layer.artboard, board.background.color.a > 0 { return board.rect.intersection(documentBounds) }
        var bounds: IntRect?
        var base: IntRect?
        for (index, child) in node.children.enumerated() {
            var childBounds: IntRect?
            // Match CompositePass. Fill affects only the content of a styled child.
            // A skipped base must still reset the clipping chain below.
            let style = parameters[child.layer.id].flatMap { $0.effects.isEmpty ? nil : $0 }
            let opacity = child.layer.opacity * (style == nil ? child.layer.fillOpacity : 1)
            // Its clips can show without the content.
            let onlyClips = opacity <= 0 && child.layer.opacity > 0 && child.layer.separatesClippedLayers
            if child.isDrawn && (!child.includesLayer || opacity > 0 || onlyClips) {
                childBounds = contentBounds(child, measured: &measured)
                if child.includesLayer {
                    if let style {
                        childBounds = maskedBounds(childBounds, of: child, shaping: true)
                        let extent = LayerStyleParameters.extent(style.style)
                        childBounds = childBounds?.insetBy(dx: -extent, dy: -extent)
                        childBounds = maskedBounds(childBounds, of: child, shaping: false)
                    } else {
                        childBounds = maskedBounds(childBounds, of: child, shaping: nil)
                    }
                }
            }
            // The first child has no base, even with a clipping flag.
            if child.clipsToBase && index > 0 {
                childBounds = childBounds.flatMap { rect in base.map { $0.intersection(rect) } }
            } else {
                base = !child.layer.transparencyShapesLayer && child.layer.separatesClippedLayers && child.isDrawn && child.layer.opacity > 0
                    ? maskedBounds(documentBounds, of: child, shaping: nil) : childBounds
                if onlyClips { childBounds = nil }
            }
            bounds = bounds.union(childBounds)
        }
        if let board = layer.artboard { return bounds?.intersection(board.rect).intersection(documentBounds) }
        return bounds
    }

    /// As for a linked fill, finite masks restrict alignment to their placed extent.
    /// Inverted or partially revealing outside coverage cannot reduce that extent.
    private func maskedBounds(_ bounds: IntRect?, of node: RenderLayer, shaping: Bool?) -> IntRect? {
        guard let bounds else { return nil }
        let clipped = finiteMaskBounds(for: node, shaping: shaping).map { bounds.intersection($0) } ?? bounds
        return clipped.isEmpty ? nil : clipped
    }

    /// Pass nil to include both stages. A nil result means coverage is unbounded.
    func finiteMaskBounds(for node: RenderLayer, shaping: Bool?) -> IntRect? {
        let layer = node.layer
        var bounds: IntRect?
        if shaping == nil || shaping == !layer.layerMaskHidesEffects, let mask = layer.mask, mask.isEnabled {
            let outside = node.transform?.linkedMaskBounds != nil
                ? node.transform?.linkedMaskAdjustments.coverage(Double(mask.defaultValue) / 255) : mask.effectiveOutside
            if outside == 0 { bounds = node.transform?.linkedMaskDrawingBounds ?? mask.effectiveBounds }
        }
        if shaping == nil || shaping == !layer.vectorMaskHidesEffects,
           let mask = node.transformedVectorMask ?? layer.vectorMask
               ?? (shaping == true && parameters[layer.id] != nil && !layer.vectorMaskHidesEffects ? node.transformedEffectShapeMask ?? layer.effectShapeMask : nil),
           mask.affectsCoverage, mask.effectiveOutside == 0 {
            bounds = bounds.map { $0.intersection(mask.effectiveBounds) } ?? mask.effectiveBounds
        }
        return bounds
    }

    func dependencies(_ node: RenderLayer, region: IntRect) -> [Dependency] {
        var result: [Dependency] = []
        func visit(_ node: RenderLayer, region: IntRect, root: Bool) {
            let layer = node.layer
            let halo = root ? 0 : parameters[layer.id]?.padding ?? 0
            let sampled = region.insetBy(dx: -halo, dy: -halo)
            var versions: [TileCoord: UInt64] = [:]
            if let raster = layer.raster {
                let local = grid.documentRect(sampled).offsetBy(dx: -raster.offset.x, dy: -raster.offset.y)
                for coord in TiledSurface.tileCoords(covering: local) {
                    versions[coord] = raster.surface.tiles[coord]?.version
                }
            }
            let pixel = layer.mask.flatMap { $0.isEnabled && (!root || !layer.layerMaskHidesEffects) ? $0 : nil }
            let activeVector = layer.vectorMask ?? (root && parameters[layer.id] != nil && !layer.vectorMaskHidesEffects ? layer.effectShapeMask : nil)
            let vector = activeVector.flatMap { $0.affectsCoverage && (!root || !layer.vectorMaskHidesEffects) ? $0 : nil }
            var signature = LayerSignature(layer)
            if root {
                // Only the root blends after lookup. Child appearance is baked into the group's source.
                signature.opacity = 1
                signature.fillOpacity = 1
                signature.mode = .normal
                signature.isClippingMask = false
                signature.blendsClippedLayersAsGroup = true
                signature.blendsInteriorEffectsAsGroup = false
                if layer.layerMaskHidesEffects {
                    signature.maskOrigin = nil
                    signature.maskSize = nil
                    signature.maskDefault = nil
                    signature.maskEnabled = nil
                    signature.maskAdjustments = nil
                }
                if layer.vectorMaskHidesEffects { signature.vectorMaskAdjustments = nil }
            }
            // Match CompositePass. A word mask or an exact raster anywhere in the root selects Float32 scratch, even when it is
            // hidden or applied at the final blend.
            let exact = layer.mask?.is16Bit == true || root && (layer.containsExact16BitRaster || layer.contains16BitLayerMask)
            result.append(Dependency(layer: signature, versions: versions, exact: exact,
                                     maskRevision: pixel?.coverageRevision(in: grid.documentRect(sampled)),
                                     vectorMaskRevision: vector?.revision,
                                     transformRevision: node.transform?.revision,
                                     alignment: root ? nil : alignments[layer.id]))
            for child in node.children where child.isDrawn { visit(child, region: sampled, root: false) }
        }
        visit(node, region: region, root: true)
        return result
    }

    func lookup(_ key: TileKey, dependencies: [Dependency]) -> Geometry? {
        guard var entry = entries[key], entry.dependencies == dependencies else { return nil }
        entry.touched = frame
        entries[key] = entry
        return entry.geometry
    }

    func store(_ geometry: Geometry, for key: TileKey, dependencies: [Dependency]) {
        remove(key)
        entries[key] = Entry(dependencies: dependencies, geometry: geometry, touched: frame)
        bytes += geometry.bytes
    }

    func trim() {
        guard bytes > budget else { return }
        for (key, _) in entries.sorted(by: { $0.value.touched < $1.value.touched }) {
            remove(key)
            if bytes <= budget { break }
        }
    }

    private func remove(_ key: TileKey) {
        if let old = entries.removeValue(forKey: key) { bytes -= old.geometry.bytes }
    }

    private static func opaqueBounds(_ tile: Tile) -> IntRect? { tile.opaqueBounds() }
}
