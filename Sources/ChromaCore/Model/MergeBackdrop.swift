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
        var list = layers
        for index in path.dropLast() {
            if Self.mayShow(list[..<index]) || list[index].artboard.map({ $0.background.color.a > 0 }) == true { return bases }
            list = list[index].children ?? []
        }
        if Self.mayShow(list[..<range.lowerBound]) { return bases }
        return path.count == 1 && Self.contains(in: list[(range.upperBound + 1)...], where: { $0.activeKnockout != .none }) ? bases : []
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
            switch layer.content {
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
