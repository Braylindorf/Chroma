/// Merged pixels blend with what is below them only as a whole. A base that separates its clipped layers can give them colors from
/// below the merge, which are missing in the merged pixels.
extension Document {
    /// The bases in the merge of the siblings `range`, among them the layer `id`, whose clipped layers may lose colors from outside the
    /// merge. Empty when there is no such base, or nothing outside: only empty and hidden layers below the merge and below every group
    /// around it. It doesn't work out which of the layers, groups or modes in between keep the colors apart, because that is easy to
    /// get wrong and a refused merge does no harm. A layer above that knocks out counts as well, because it shows the Background,
    /// which can be part of the merge.
    package func basesLosingTheirBackdrop(ifMerging range: ClosedRange<Int>, besides id: LayerID) -> [LayerID] {
        guard let path = indexPath(of: id), let siblings = siblings(of: id)?.layers else { return [] }
        let bases = Self.shownSeparatedBases(in: siblings[range])
        guard !bases.isEmpty else { return [] }
        if hasBackdrop(below: range.lowerBound, path: path) { return bases }
        return path.count == 1 && Self.contains(in: layers[(range.upperBound + 1)...], where: { $0.activeKnockout != .none }) ? bases : []
    }

    private func hasBackdrop(below index: Int, path: [Int]) -> Bool {
        var list = layers
        for parent in path.dropLast() {
            if Self.mayShow(list[..<parent]) || list[parent].artboard.map({ $0.background.color.a > 0 }) == true { return true }
            list = list[parent].children ?? []
        }
        return Self.mayShow(list[..<index])
    }

    /// The first layer whose effects can see colors below this merge. Grouped clips see only
    /// their base's colors. Separated clips are checked by basesLosingTheirBackdrop.
    package func layerLosingEffectBackdrop(in siblings: ArraySlice<Layer>, besides id: LayerID) -> String? {
        var pending = [siblings]
        while let list = pending.popLast() {
            for index in list.indices {
                let layer = list[index]
                guard layer.isVisible, layer.opacity > 0, index == 0 || !layer.isClippingMask else { continue }
                if layer.effectUsesBackdrop {
                    guard let path = indexPath(of: id), hasBackdrop(below: siblings.startIndex, path: path) else { return nil }
                    return layer.name
                }
                if layer.passesThrough(), let children = layer.children { pending.append(children[...]) }
            }
        }
        return nil
    }

    /// The visible bases in the list and anywhere in its groups with a visible layer clipped to them that blends on its own. One at 0%
    /// opacity counts, as it does for the compositor. The list keeps the indices it has among its siblings: a layer that starts it
    /// but is clipped to one below it isn't a base.
    private static func shownSeparatedBases(in list: ArraySlice<Layer>) -> [LayerID] {
        var result: [LayerID] = [], pending = [list]
        while let list = pending.popLast() {
            var current: Int?
            for index in list.indices {
                if index == 0 || !list[index].isClippingMask { current = index }
                guard list[index].isVisible else { continue }
                if let base = current, index != base, list[base].isVisible, list[base].opacity > 0, list[base].separatesClippedLayers {
                    result.append(list[base].id)
                    // The other layers clipped to it don't count it again.
                    current = nil
                }
                if list[index].opacity > 0, let children = list[index].children { pending.append(children[...]) }
            }
        }
        return result
    }

    /// Whether the list has anything but hidden layers, layers at 0% opacity, pixel layers without pixels, and groups of those.
    private static func mayShow(_ list: ArraySlice<Layer>) -> Bool {
        contains(in: list) { layer in
            if !layer.transparencyShapesLayer && layer.style?.drawsEffects == true { return true }
            return switch layer.content {
            case .group(let group): group.artboard.map { $0.background.color.a > 0 } ?? false
            case .pixels(let raster): !raster.surface.tiles.isEmpty
            default: true
            }
        }
    }

    /// Looks through the list and its groups, except for hidden layers and those at 0% opacity.
    private static func contains(in list: ArraySlice<Layer>, where matches: (Layer) -> Bool) -> Bool {
        var pending = [list]
        while let list = pending.popLast() {
            for layer in list where layer.isVisible && layer.opacity > 0 {
                if matches(layer) { return true }
                if let children = layer.children { pending.append(children[...]) }
            }
        }
        return false
    }
}

private extension Layer {
    /// Exterior effects meet the backdrop directly. Inside the shape, the backdrop
    /// also shows through reduced Fill or a layer blend mode.
    var effectUsesBackdrop: Bool {
        guard kind != .adjustment, let style, style.drawsEffects else { return false }
        func blends(_ enabled: Bool?, _ mode: BlendMode?, _ opacity: Float?) -> Bool {
            enabled == true && mode != .normal && mode != .dissolve && (opacity ?? 0) > 0
        }
        let finished = drawsEffectsOnComposite()
        if let shadow = style.dropShadow, blends(shadow.isEnabled, shadow.blendMode, shadow.opacity) { return true }
        if let glow = style.outerGlow, blends(glow.isEnabled, glow.blendMode, glow.opacity) { return true }
        if let stroke = style.stroke, finished || stroke.position != .inside,
           blends(stroke.isEnabled, stroke.blendMode, stroke.opacity) { return true }
        if style.drawsBevel, let bevel = style.bevelEmboss, finished || bevel.style != .innerBevel,
           blends(true, bevel.highlightMode, bevel.highlightOpacity) || blends(true, bevel.shadowMode, bevel.shadowOpacity) { return true }
        guard finished else { return false }
        if let shadow = style.innerShadow, blends(shadow.isEnabled, shadow.blendMode, shadow.opacity) { return true }
        guard !groupsInteriorEffects else { return false }
        return blends(style.colorOverlay?.isEnabled, style.colorOverlay?.blendMode, style.colorOverlay?.opacity)
            || blends(style.gradientOverlay?.isEnabled, style.gradientOverlay?.blendMode, style.gradientOverlay?.opacity)
            || blends(style.drawsPattern, style.patternOverlay?.blendMode, style.patternOverlay?.opacity)
            || blends(style.satin?.isEnabled, style.satin?.blendMode, style.satin?.opacity)
            || blends(style.innerGlow?.isEnabled, style.innerGlow?.blendMode, style.innerGlow?.opacity)
    }
}
