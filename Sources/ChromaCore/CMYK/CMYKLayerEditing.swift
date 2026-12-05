import Foundation

public extension Document {
    /// Composites the visible ink stack, or selected siblings, into native straight plates.
    /// A sibling merge leaves ancestor groups live. A paper matte covers exactly the canvas.
    func rasterizingInks(only ids: Set<LayerID>? = nil, paperMatte: Bool = false) throws -> CMYKRaster {
        try rasterizingInks(only: ids, paperMatte: paperMatte, region: nil)
    }

    /// Combine clipped siblings into a single source that will still clip to their live base.
    package func rasterizingInkClips(_ ids: Set<LayerID>) throws -> CMYKRaster {
        try rasterizingInks(only: ids, paperMatte: false, region: nil, mergingClips: true)
    }

    /// Composites only the visible samples in an image region, clearing hidden ink in the result.
    package func rasterizingInks(in region: IntRect) throws -> CMYKRaster {
        try rasterizingInks(only: nil, paperMatte: false, region: region.intersection(bounds))
    }

    private func rasterizingInks(only ids: Set<LayerID>?, paperMatte: Bool, region: IntRect?,
                                 mergingClips: Bool = false) throws -> CMYKRaster {
        try validateInkStack()
        guard let format = inkFormat else { throw CMYKDocumentError.mixedStorage }
        let selected: [Layer]
        if let ids {
            guard let first = ids.first, let siblings = siblings(of: first)?.layers else {
                throw CMYKDocumentError.invalidMergeLayers
            }
            guard siblings.filter({ ids.contains($0.id) }).count == ids.count else {
                throw CMYKDocumentError.invalidMergeLayers
            }
            selected = siblings.compactMap { layer in
                var layer = layer
                if mergingClips {
                    guard ids.contains(layer.id) else { return nil }
                    layer.isClippingMask = false
                } else if !ids.contains(layer.id) {
                    // Keep missing bases as separators. Their clips don't draw on the
                    // preceding visible layer in a Merge Visible composite.
                    layer.isVisible = false
                }
                return layer
            }
        } else {
            selected = layers
        }

        var occupied = Set<TileCoord>()
        let canvas = region ?? bounds
        let sources = Self.inkMergeSources(selected) { raster in
            for coord in raster.tiles.keys {
                let rect = TiledSurface.tileRect(coord).offset(by: raster.offset)
                occupied.formUnion(TiledSurface.tileCoords(covering: paperMatte || region != nil ? rect.intersection(canvas) : rect))
            }
        }
        if region == nil, !paperMatte, sources.count == 1, let source = sources.first,
           source.opacity == 1, source.fillOpacity == 1, source.mask?.isEnabled != true,
           source.vectorMask?.affectsCoverage != true, let raster = source.inkRaster {
            return raster
        }

        let used = occupied
        let coords = paperMatte ? TiledSurface.tileCoords(covering: canvas) : Array(used)
        let paper = paperMatte ? CMYKTile(format: format, filledWith: .paper(format)) : nil
        var output = CMYKRaster(format: format)
        output.editIndependentTiles(at: coords) { coord, tileRect, tile in
            let area = paperMatte || region != nil ? tileRect.intersection(canvas) : tileRect
            if let paper, area == tileRect, !used.contains(coord) {
                tile = paper
            } else {
                tile = Self.composeInkTile(sources, format: format, tileRect: tileRect, area: area, paperMatte: paperMatte)
            }
            return tile != nil
        }
        return output
    }

    /// Finds differences from clear coverage or the merged top-left sample, before quantization.
    package func inkTrimBounds(transparent: Bool) throws -> IntRect? {
        try validateInkStack()
        let canvas = bounds
        guard !canvas.isEmpty else { return nil }
        let corner = transparent ? AssociatedInks() : mergedInks(at: .zero)
        func differs(_ value: AssociatedInks) -> Bool {
            transparent ? value.alpha > 0 : value.alpha != corner.alpha || value.ink != corner.ink
        }
        // An opaque stack reaching all four edges can finish after sampling the canvas corners.
        if transparent,
           [IntPoint.zero, IntPoint(x: canvas.maxX - 1, y: 0),
            IntPoint(x: 0, y: canvas.maxY - 1), IntPoint(x: canvas.maxX - 1, y: canvas.maxY - 1)]
            .allSatisfy({ differs(mergedInks(at: $0)) }) {
            return canvas
        }

        var occupied = Set<TileCoord>()
        let sources = Self.inkMergeSources(layers) { raster in
            for coord in raster.tiles.keys {
                let rect = TiledSurface.tileRect(coord).offset(by: raster.offset).intersection(canvas)
                occupied.formUnion(TiledSurface.tileCoords(covering: rect))
            }
        }
        let missingDiffers = corner.alpha > 0
        let coords = missingDiffers ? TiledSurface.tileCoords(covering: canvas) : occupied.sorted {
            ($0.y, $0.x) < ($1.y, $1.x)
        }
        let word = bitDepth == .sixteen
        var found: IntRect?
        for coord in coords {
            let tile = TiledSurface.tileRect(coord).intersection(canvas)
            if found?.contains(tile) == true { continue }
            if missingDiffers && !occupied.contains(coord) {
                found = found.union(tile)
            } else {
                // Visit the outside rows first. Once the result encloses the tile, its interior cannot extend it.
                for i in 0..<tile.height {
                    let y = i.isMultiple(of: 2) ? tile.minY + i / 2 : tile.maxY - 1 - i / 2
                    let scan = IntRect(x: tile.x, y: y, width: tile.width, height: 1)
                    if found?.contains(scan) == true { continue }
                    let row = Self.inkRow(sources, at: scan.origin, width: scan.width, word: word)
                    guard let first = row.firstIndex(where: differs), let last = row.lastIndex(where: differs) else { continue }
                    found = found.union(IntRect(x: tile.x + first, y: y, width: last - first + 1, height: 1))
                    if found?.contains(tile) == true { break }
                }
            }
            if found == canvas { break }
        }
        return found
    }

    /// Applies a pixel mask to alpha at native depth. Vector coverage stays on the layer.
    mutating func applyInkLayerMask(_ id: LayerID) throws {
        try validateInkStack()
        guard let layer = layer(id) else { return }
        guard layer.inkRaster != nil else { throw CMYKDocumentError.unsupportedLayer(layer.name) }
        guard let mask = layer.mask else { return }
        guard !layer.locks.contains(.pixels), !layer.locks.contains(.transparency) else {
            throw CMYKDocumentError.lockedMaskApplication
        }
        updateLayer(id) {
            $0.withInks { $0.applyPixelMask(mask) }
            $0.mask = nil
        }
    }

    /// Collect only the tiles that can add coverage. Clipped plates change ink within those tiles.
    private static func inkMergeSources(_ layers: [Layer], include: (CMYKRaster) -> Void) -> [Layer] {
        var sources: [Layer] = []
        var index = 0
        while index < layers.count {
            let run = Layer.clippingRun(in: layers, startingAt: index)
            index = run.upperBound
            guard var base = source(layers[run.lowerBound], include: include) else { continue }
            base.isClippingMask = false
            sources.append(base)
            for clip in layers[run.dropFirst()] {
                if let clip = source(clip, include: { _ in }) { sources.append(clip) }
            }
        }
        return sources

        func source(_ layer: Layer, include: (CMYKRaster) -> Void) -> Layer? {
            guard layer.contributesInks else { return nil }
            if let raster = layer.inkRaster, !raster.tiles.isEmpty {
                include(raster)
                return layer
            }
            guard let children = layer.children else { return nil }
            let sources = inkMergeSources(children, include: include)
            guard !sources.isEmpty else { return nil }
            var group = layer
            group.withChildren { $0 = sources }
            return group
        }
    }

    private static func composeInkTile(_ sources: [Layer], format: CMYKFormat, tileRect: IntRect, area: IntRect,
                                       paperMatte: Bool) -> CMYKTile? {
        var tile = CMYKTile(format: format)
        let hasCoverage = tile.editPlanes { inks, alphas in
            func write<T: FixedWidthInteger & UnsignedInteger & SIMDScalar>(_: T.Type) -> Bool {
                let ink = inks.bindMemory(to: SIMD4<T>.self)
                let alpha = alphas.bindMemory(to: T.self)
                var hasCoverage = false
                for y in area.minY..<area.maxY {
                    let row = inkRow(sources, at: IntPoint(x: area.x, y: y), width: area.width, word: format == .cmyk16)
                    let start = (y - tileRect.y) * Tile.size + area.x - tileRect.x
                    for x in row.indices {
                        var composite = row[x]
                        if paperMatte { composite.alpha = 1 }
                        let sample = composite.quantized(to: format)
                        guard sample.alpha > 0 else { continue }
                        ink[start + x] = SIMD4(truncatingIfNeeded: sample.ink)
                        alpha[start + x] = T(sample.alpha)
                        hasCoverage = true
                    }
                }
                return hasCoverage
            }
            return format == .cmyk16 ? write(UInt16.self) : write(UInt8.self)
        }
        return hasCoverage ? tile : nil
    }
}

private extension CMYKRaster {
    mutating func applyPixelMask(_ mask: LayerMask) {
        let coverage = LayerCoverage(pixel: mask, vector: nil)
        let crop = mask.effectiveBounds
        let offset = offset
        let coords = tiles.keys.filter {
            mask.effectiveOutside != 1 || crop.intersects(TiledSurface.tileRect($0).offset(by: offset))
        }
        editIndependentTiles(at: coords) { _, rect, tile in
            guard var edited = tile else { return false }
            tile = nil
            let format = edited.format
            let samples = MaskBakeTile(coverage, in: rect, word: true)
            edited.editPlanes { _, alphas in
                func multiply<T: FixedWidthInteger & UnsignedInteger>(_: T.Type) {
                    let alpha = alphas.bindMemory(to: T.self)
                    for y in rect.minY..<rect.maxY {
                        for x in rect.minX..<rect.maxX {
                            let i = (y - rect.y) * Tile.size + x - rect.x
                            guard alpha[i] != 0 else { continue }
                            let maskCode = UInt32(samples.wordCode(at: IntPoint(x: x, y: y)))
                            // The odd divisor has no half ties and the rounding bias fits in UInt32.
                            alpha[i] = T((UInt32(alpha[i]) * maskCode + 32767) / 65535)
                        }
                    }
                }
                if format == .cmyk16 { multiply(UInt16.self) } else { multiply(UInt8.self) }
            }
            tile = edited
            return true
        }
    }
}
