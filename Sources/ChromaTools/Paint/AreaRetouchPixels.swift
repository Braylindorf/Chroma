import ChromaCore

extension PaintDestination {
    /// Applies a sparse result in place at native precision, restricted to the captured selection.
    func retouch(_ layer: inout Layer, region: IntRect, cancellation: RetouchCancellation,
                 effect: (Int, Int, SIMD4<Float>, Float) -> SIMD4<Float>) -> IntRect? {
        let area = region.intersection(selectionBounds)
        guard !area.isEmpty, !cancellation.isCancelled else { return nil }
        if isMask {
            guard var mask = layer.mask else { return nil }
            layer.mask = nil
            let unexpanded = mask.containPaintArea(area, canvas: area)
            let origin = mask.origin, stride = mask.buffer.width
            let changed = mask.buffer.data.withUnsafeMutableBufferPointer { pixels in
                var changed = false
                for y in area.minY..<area.maxY where !cancellation.isCancelled {
                    for x in area.minX..<area.maxX {
                        let k = selection?.value(x, y) ?? 1
                        guard k > 0 else { continue }
                        let i = (y - origin.y) * stride + x - origin.x
                        let value = maskValue(effect(x, y, grayPixel(pixels[i]), k))
                        if value != pixels[i] {
                            pixels[i] = value
                            changed = true
                        }
                    }
                }
                return changed
            }
            if changed { mask.touch() }
            layer.mask = changed ? mask : unexpanded ?? mask
            return changed ? area : nil
        }

        var dirty: IntRect?
        layer.withPixels { raster in
            let offset = raster.offset
            if raster.surface.format == .rgba16u {
                for coord in TiledSurface.tileCoords(covering: area.offset(by: .zero - offset)) {
                    guard !cancellation.isCancelled else { break }
                    guard raster.surface.tiles[coord] != nil else { continue }
                    let version = raster.surface.storageRevision
                    let hit = area.intersection(TiledSurface.tileRect(coord).offset(by: offset))
                    raster.editExact16(in: hit) { point, words in
                        let k = selection?.value(point.x, point.y) ?? 1
                        guard k > 0, words.w != 0 else { return words }
                        let original = PixelConversion.unpackRGBA16(words)
                        return Exact16.encodeEdit(effect(point.x, point.y, original, k), over: words)
                    }
                    if raster.surface.storageRevision != version { dirty = dirty.union(hit) }
                }
                return
            }
            for coord in TiledSurface.tileCoords(covering: area.offset(by: .zero - offset)) {
                guard !cancellation.isCancelled else { break }
                guard raster.surface.tiles[coord] != nil else { continue }
                let tile = TiledSurface.tileRect(coord).offset(by: offset)
                let overlap = area.intersection(tile)
                let selectionStride = selection?.width ?? 0
                let changed = withOptionalBuffer(selection?.data) { selected in
                    raster.editPaintTile(coord) { pixels in
                        var changed = false
                        for y in overlap.minY..<overlap.maxY {
                            var index = (y - tile.y) * Tile.size + overlap.x - tile.x
                            var s = y * selectionStride + overlap.x
                            for x in overlap.minX..<overlap.maxX {
                                defer { index += 1; s += 1 }
                                let k = selected.isEmpty ? 1 : Float(selected[s]) / 255
                                guard k > 0 else { continue }
                                let original = pixels.read(index)
                                guard original.w > 0 else { continue }
                                let result = effect(x, y, original, k)
                                if result != original, pixels.write(result, at: index) { changed = true }
                            }
                        }
                        return changed
                    }
                }
                if changed { dirty = dirty.union(overlap) }
            }
        }
        return dirty
    }
}
