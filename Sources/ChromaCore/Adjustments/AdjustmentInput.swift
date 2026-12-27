import Foundation

extension Document {
    /// A document whose composite is the image going into the adjustment layer `id`: what the compositor holds when it
    /// reaches that layer, without the layer itself or anything above it. A clipped adjustment gets the layer it is
    /// clipped to, on its backdrop if that is what the layer's clips blend with. One in an isolated group gets the group's
    /// own content. In a Pass Through group with Fill below 100% it also gets the group's own pixels, blended with the part
    /// of the backdrop that the group lets through. A clipped group starts from the colors of its clipping stack. The
    /// artboards that hold the adjustment crop its input. Nil when `id` isn't an adjustment layer.
    public func inputOfAdjustment(_ id: LayerID) -> Document? {
        guard let path = indexPath(of: id), layer(id)?.kind == .adjustment else { return nil }
        // Inward, as the compositor goes: a clipping stack ignores the knockouts in it, down through the groups that pass
        // through. One of those that would cut therefore passes through as well.
        var levels: [(list: [Layer], isClipped: Bool, isOpen: Bool, passesThrough: Bool)] = [], list = layers, ignoresKnockout = false
        for index in path {
            let layer = list[index], base = Self.clippingBase(of: index, in: list), isClipped = base != nil
            ignoresKnockout = ignoresKnockout || isClipped
            let passesThrough = layer.passesThrough(hasClips: Self.hasClippedLayers(above: index, in: list), ignoringKnockout: ignoresKnockout)
            levels.append((list, isClipped, base.map { list[$0].separatesClippedLayers } ?? true, passesThrough))
            ignoresKnockout = ignoresKnockout && passesThrough
            list = layer.children ?? []
        }
        var below = Self.below(path[path.count - 1], in: levels[path.count - 1].list), hasOwnPixels = false, isOpen = true
        // Outward again, up to a clipping stack that blends as a group or a group that isn't Pass Through. Neither lets in what is below it. From
        // there on only an artboard changes what the adjustment gets, because it crops it.
        for level in path.indices.dropLast().reversed() {
            let (list, isClipped, _, _) = levels[level], index = path[level]
            isOpen = isOpen && levels[level + 1].isOpen
            let passesThrough = isOpen && levels[level].passesThrough
            var group = list[index]
            let fill = group.fillOpacity
            guard case .group(var content) = group.content else { return nil }
            if !isOpen {
                guard content.artboard != nil else { continue }
                content.artboard?.background = .transparent
            }
            content.children = below
            content.showsOnlyItself = passesThrough && fill < 1
            hasOwnPixels = hasOwnPixels || content.showsOnlyItself
            content.isMeasuredClipped = passesThrough && hasOwnPixels && isClipped
            group.content = .group(content)
            group = Self.plain(group)
            guard passesThrough else {
                group.blendMode = .normal
                group.isClippingMask = false
                below = [group]
                isOpen = false
                continue
            }
            group.fillOpacity = fill
            // On top of its clipping chain rather than in it, because a chain has the coverage of its base.
            if hasOwnPixels { group.isClippingMask = false }
            below = Self.below(index, in: list, adding: group, atFullCoverage: content.isMeasuredClipped)
        }
        var input = self
        input.layers = below
        return input
    }

    /// A document showing only the pixels of the layer `id`, without its opacity, mask, effects and blending. Nil when
    /// the layer has none.
    public func contentOfLayer(_ id: LayerID) -> Document? {
        guard let raster = layer(id)?.raster else { return nil }
        var content = self
        content.layers = [Layer(id: id, name: "", content: .pixels(raster))]
        return content
    }

    /// What lies under the layer at `index`: everything below it, or the layers it is clipped with.
    /// With `group` on it, in the place of that layer. `atFullCoverage` keeps the opacity of the colors that the group is drawn on.
    private static func below(_ index: Int, in list: [Layer], adding group: Layer? = nil, atFullCoverage: Bool = false) -> [Layer] {
        let group = group.map { [$0] } ?? []
        guard let base = clippingBase(of: index, in: list) else { return list[..<index] + group }
        if list[base].separatesClippedLayers {
            // Its opacity, mask, knockout and place decide which colors its clipped layers get, so it keeps them.
            var bottom = list[base]
            (bottom.isVisible, bottom.isClippingMask, bottom.measuredStack) = (true, false, atFullCoverage ? .atFullCoverage : .withCoverage)
            return list[..<base] + [bottom] + list[(base + 1)..<index] + group
        }
        var bottom = plain(list[base])
        bottom.blendMode = .normal
        bottom.isClippingMask = false
        // A group that replaces the colors can leave some places without any.
        if !group.isEmpty { bottom.measuredStack = atFullCoverage ? .atFullCoverage : .withCoverage }
        return [bottom] + list[(base + 1)..<index] + group
    }

    private static func clippingBase(of index: Int, in list: [Layer]) -> Int? {
        guard list[index].isClippingMask else { return nil }
        guard let base = list[..<index].lastIndex(where: { !$0.isClippingMask }) ?? (index > 0 ? 0 : nil),
              list[base].kind != .adjustment else { return nil }
        return base
    }

    /// Whether a visible layer is clipped to the one at `index`.
    package static func hasClippedLayers(above index: Int, in list: [Layer]) -> Bool {
        clippingBase(of: index, in: list) == nil && list[(index + 1)...].prefix { $0.isClippingMask }.contains(where: \.isVisible)
    }

    /// The layers whose clipped layers blend one by one with them on their backdrop. Hidden ones count, because they can be shown.
    /// Keeps no call per group on the stack, for deeply nested documents.
    package static func separatedBases(in list: [Layer]) -> Set<LayerID> {
        var result: Set<LayerID> = [], pending = [list]
        while let list = pending.popLast() {
            var base = 0
            for index in list.indices {
                if index > 0, list[index].isClippingMask {
                    if list[base].separatesClippedLayers { result.insert(list[base].id) }
                } else {
                    base = index
                }
                if let children = list[index].children { pending.append(children) }
            }
        }
        return result
    }

    /// The layer's content on its own: shown, and with nothing that mixes it with what is below.
    private static func plain(_ layer: Layer) -> Layer {
        var layer = layer
        layer.isVisible = true
        layer.opacity = 1
        layer.fillOpacity = 1
        layer.knockout = .none
        layer.mask = nil
        layer.vectorMask = nil
        layer.style = nil
        return layer
    }
}

extension LayerMask {
    /// How much of `canvas` has each of the 256 coverage levels.
    package func counts(in canvas: IntRect) -> [Int] {
        // The implicit area alone can exceed UInt32.max, even with just one stored pixel.
        var bins = [Int](repeating: 0, count: 256)
        let stored = bounds.offset(by: origin).intersection(canvas), local = stored.offset(by: .zero - origin)
        bins[Int(defaultValue)] = canvas.area - stored.area
        guard !local.isEmpty else { return bins }
        // A live mask materializes the plane and replays its paint tiles on every read.
        if let (words, rect) = wordPlane(for: local) {
            words.data.withUnsafeBufferPointer { samples in
                for y in rect.minY..<rect.maxY {
                    let row = y * words.size.width
                    for x in rect.minX..<rect.maxX { bins[Int(samples[row + x]) / 257] += 1 }
                }
            }
        } else {
            let (bytes, rect) = bytePlane(for: local)
            bytes.data.withUnsafeBufferPointer { samples in
                for y in rect.minY..<rect.maxY {
                    let row = y * bytes.width
                    for x in rect.minX..<rect.maxX { bins[Int(samples[row + x])] += 1 }
                }
            }
        }
        return bins
    }
}
