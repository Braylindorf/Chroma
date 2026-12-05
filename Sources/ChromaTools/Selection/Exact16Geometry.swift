import ChromaCore
import CoreGraphics

extension RasterContent {
    /// Maps the tile grid along with the pixels. Each destination tile comes from one source tile.
    func permutingExact16(_ mapping: ImageMapping) -> RasterContent? {
        guard mapping.isPixelPermutation, let affine = mapping.affine else { return nil }
        if let delta = mapping.integerTranslation {
            var result = self
            result.offset = offset + delta
            return result
        }
        let side = Tile.size
        guard let grid = mapping.bounds(of: IntRect(origin: offset, size: IntSize(width: side, height: side)))
        else { return nil }
        var result = RasterContent(format: .rgba16u, at: grid.origin)
        result.declaredExtent = declaredExtent.flatMap {
            mapping.bounds(of: $0.offset(by: offset))?.offset(by: .zero - grid.origin)
        }
        let a = Int(affine.a.rounded()), b = Int(affine.b.rounded())
        let c = Int(affine.c.rounded()), d = Int(affine.d.rounded())
        let tx = a < 0 || c < 0 ? side - 1 : 0
        let ty = b < 0 || d < 0 ? side - 1 : 0
        for (coord, tile) in surface.tiles {
            let target = TileCoord(x: a * coord.x + c * coord.y, y: b * coord.x + d * coord.y)
            if tile.uniformPixelBits != nil {
                result.surface.setTile(tile, at: target)
                continue
            }
            tile.withUnsafeBytes { bytes in
                let source = bytes.bindMemory(to: UInt64.self)
                _ = result.surface.editTileBytes(at: target) { bytes in
                    let output = bytes.assumingMemoryBound(to: UInt64.self)
                    var differs = false
                    for y in 0..<side {
                        for x in 0..<side {
                            let index = (b * x + d * y + ty) * side + a * x + c * y + tx
                            let word = source[y * side + x]
                            output[index] = word
                            differs = differs || word != source[index]
                        }
                    }
                    return differs
                }
            }
            if result.surface.tiles[target] == nil { result.surface.setTile(tile, at: target) }
        }
        return result
    }

    /// Hard selection moves are raw replacement, including transparent samples and empty pixels.
    func movingExact16(_ selection: Selection, by delta: IntPoint) -> RasterContent {
        guard delta != .zero, let from = selection.bounds else { return self }
        if !selection.isHardEdged { return movingFeatheredExact16(selection, from: from, by: delta) }
        let to = from.offset(by: delta)
        var result = self
        // Compute both sides from the snapshot, so overlap never feeds a preview back into the move.
        let union = from.union(to)
        for coord in TiledSurface.tileCoords(covering: from.offset(by: .zero - offset))
            where surface.tiles[coord] != nil || TiledSurface.tileRect(coord).offset(by: offset).intersects(to) {
            let tile = TiledSurface.tileRect(coord).offset(by: offset)
            result.editExact16(in: tile.intersection(union)) { point, current in
                let incoming = point - delta
                if selection.coverage(incoming.x, incoming.y) == 1 { return exact16Pixel(at: incoming) ?? .zero }
                return selection.coverage(point.x, point.y) == 1 ? .zero : current
            }
        }
        for coord in TiledSurface.tileCoords(covering: to.offset(by: .zero - offset)) {
            let tile = TiledSurface.tileRect(coord).offset(by: offset)
            guard !tile.intersects(from) else { continue }
            result.editExact16(in: tile.intersection(to)) { point, current in
                let incoming = point - delta
                return selection.coverage(incoming.x, incoming.y) == 1 ? exact16Pixel(at: incoming) ?? .zero : current
            }
        }
        return result
    }

    private func movingFeatheredExact16(_ selection: Selection, from: IntRect, by delta: IntPoint) -> RasterContent {
        let to = from.offset(by: delta)
        let sourceTiles = TiledSurface.tileCoords(covering: from.offset(by: .zero - offset))
        let targetTiles = TiledSurface.tileCoords(covering: to.offset(by: .zero - offset))
        var result = self
        for coord in Set(sourceTiles).union(targetTiles) {
            let tile = TiledSurface.tileRect(coord).offset(by: offset)
            result.editExact16(in: tile.intersection(from.union(to))) { point, original in
                let outgoing = selection.coverage(point.x, point.y)
                let incomingPoint = point - delta
                let incoming = selection.coverage(incomingPoint.x, incomingPoint.y)
                guard outgoing > 0 || incoming > 0 else { return original }

                let behind = SIMD4<Float>(original) / 65535
                // Solve source-over for the retained coverage. Recombining the lifted piece with
                // its own remainder yields the original alpha, including opaque feathered edges.
                let remainder = Self.retainedCoverage(alpha: behind.w, selection: outgoing)
                if incoming == 0 {
                    return SIMD4(original.x, original.y, original.z, Exact16.quantize(remainder))
                }
                let source = exact16Pixel(at: incomingPoint) ?? .zero
                let front = SIMD4<Float>(source) / 65535
                let lifted = front.w * incoming
                if lifted == 0 {
                    return SIMD4(original.x, original.y, original.z, Exact16.quantize(remainder))
                }
                let retained = remainder * (1 - lifted)
                let alpha = lifted + retained
                let color = (front * lifted + behind * retained) / alpha
                return SIMD4(Exact16.quantize(color.x), Exact16.quantize(color.y), Exact16.quantize(color.z),
                             Exact16.quantize(alpha))
            }
        }
        return result
    }

    /// Resamples the lifted piece from the original words, then composites and encodes the final edit once.
    func transformingExact16(_ selection: Selection, mapping: ImageMapping, interpolation: Interpolation) -> RasterContent {
        guard let bounds = selection.bounds, let plane = planeBounds() else { return self }
        if let delta = mapping.integerTranslation { return movingExact16(selection, by: delta) }
        let hardPermutation = mapping.isPixelPermutation && selection.isHardEdged
        let source = hardPermutation ? bounds : bounds.intersection(plane)
        guard !source.isEmpty, let destination = mapping.bounds(of: source), !destination.isEmpty else { return self }
        let method = mapping.isPixelPermutation ? .nearestNeighbor : interpolation
        let sourceTiles = surface.tiles.keys.filter { TiledSurface.tileRect($0).offset(by: offset).intersects(source) }
        var affected = Set(sourceTiles)
        if hardPermutation {
            affected.formUnion(surface.tiles.keys.filter { TiledSurface.tileRect($0).offset(by: offset).intersects(destination) })
        }
        for coord in sourceTiles {
            let block = TiledSurface.tileRect(coord).offset(by: offset).insetBy(dx: -2, dy: -2).intersection(source)
            if let mapped = mapping.bounds(of: block) {
                affected.formUnion(TiledSurface.tileCoords(covering: mapped.intersection(destination).offset(by: .zero - offset)))
            }
        }
        var result = self
        for coord in affected {
            let area = TiledSurface.tileRect(coord).offset(by: offset).intersection(source.union(destination))
            result.editExact16(in: area) { point, baseline in
                let outgoing = selection.mask[point.x, point.y]
                if hardPermutation, destination.contains(point) {
                    let p = mapping.sourcePoint(Double(point.x) + 0.5, Double(point.y) + 0.5)
                    let input = IntPoint(x: Int(floor(p.x)), y: Int(floor(p.y)))
                    if selection.mask[input.x, input.y] == 255 { return exact16Pixel(at: input) ?? .zero }
                }
                let incoming = destination.contains(point) && !hardPermutation
                    ? ImageResampler.resampled(x: Double(point.x) + 0.5, y: Double(point.y) + 0.5, source: source,
                                               mapping: mapping, method: method, area: false, exact: true) { x, y in
                        let source = SIMD4<Float>(exact16Pixel(at: .init(x: x, y: y)) ?? .zero) / 65535
                        let a = source.w * (Float(selection.mask[x, y]) / 255)
                        return SIMD4(source.x * a, source.y * a, source.z * a, a)
                    } : .zero
                return Self.placing(incoming, over: baseline, outgoing: outgoing)
            }
        }
        return result
    }

    /// Bends the selected words and puts them over the ones that stay.
    func bendingExact16(_ selection: Selection, by surface: WarpSurface, interpolation: Interpolation) -> RasterContent {
        guard let bounds = selection.bounds, let plane = planeBounds() else { return self }
        let source = bounds.intersection(plane)
        guard !source.isEmpty else { return self }
        let resampler = WarpResampler(surface, of: source, interpolation: interpolation)
        let leaving = Set(self.surface.tiles.keys.filter { TiledSurface.tileRect($0).offset(by: offset).intersects(source) })
        let arriving = resampler.map { TiledSurface.tileCoords(covering: $0.output.offset(by: .zero - offset)) } ?? []
        let tiles = Array(leaving.union(arriving))
        var result = self
        for first in stride(from: 0, to: tiles.count, by: 16) {
            let batch = tiles[first..<min(first + 16, tiles.count)]
            let areas = batch.map { TiledSurface.tileRect($0).offset(by: offset) }
            let incoming = resampler?.samples(in: areas) { window in
                var pixels = readFloatPixels(in: window)
                for y in 0..<window.height {
                    for x in 0..<window.width {
                        pixels[y * window.width + x] *= Float(selection.mask[window.x + x, window.y + y]) / 255
                    }
                }
                return pixels
            } ?? areas.map { _ in nil }
            for ((coord, area), pixels) in zip(zip(batch, areas), incoming) where pixels != nil || leaving.contains(coord) {
                result.editExact16(in: area) { point, baseline in
                    let sample = pixels?[(point.y - area.y) * area.width + point.x - area.x] ?? .zero
                    return Self.placing(sample, over: baseline, outgoing: selection.mask[point.x, point.y])
                }
            }
        }
        return result
    }

    /// One word with what left it taken out and what comes in on top.
    private static func placing(_ incoming: SIMD4<Float>, over baseline: SIMD4<UInt16>, outgoing: UInt8) -> SIMD4<UInt16> {
        let alpha = Float(baseline.w) / 65535
        let behind = retainedCoverage(alpha: alpha, selection: Float(outgoing) / 255)
        if incoming.w <= 0 {
            if outgoing == 255 { return .zero }
            return SIMD4(baseline.x, baseline.y, baseline.z, Exact16.quantize(behind))
        }
        let a = behind * (1 - incoming.w)
        let rgb = SIMD4<Float>(baseline) / 65535
        let candidate = Exact16.encodeAssociated(incoming + SIMD4(rgb.x * a, rgb.y * a, rgb.z * a, a))
        if candidate.w == 0 && outgoing != 255 { return SIMD4(baseline.x, baseline.y, baseline.z, 0) }
        return candidate
    }

    static func retainedCoverage(alpha: Float, selection: Float) -> Float {
        let lifted = alpha * selection
        return lifted == 1 ? 0 : (alpha - lifted) / (1 - lifted)
    }

}
