import Darwin

/// Native-precision regions used by Float32 GPU filters.
package extension RasterContent {
    func readFloatPixels(in rect: IntRect) -> [SIMD4<Float>] {
        precondition(surface.format == .rgba32f || surface.format == .rgba16u)
        let format = surface.format
        let region = rect.offsetBy(dx: -offset.x, dy: -offset.y)
        var pixels = [SIMD4<Float>](repeating: .zero, count: region.area)
        pixels.withUnsafeMutableBufferPointer { output in
            guard let base = output.baseAddress else { return }
            for coordinate in TiledSurface.tileCoords(covering: region) {
                guard let tile = surface.tiles[coordinate] else { continue }
                let bounds = TiledSurface.tileRect(coordinate)
                let overlap = bounds.intersection(region)
                tile.withUnsafeBytes { bytes in
                    guard let source = bytes.baseAddress else { return }
                    for y in overlap.minY..<overlap.maxY {
                        let from = (y - bounds.y) * Tile.size + overlap.x - bounds.x
                        let to = (y - region.y) * region.width + overlap.x - region.x
                        if format == .rgba32f {
                            (base + to).update(from: source.assumingMemoryBound(to: SIMD4<Float>.self) + from, count: overlap.width)
                        } else {
                            for i in 0..<overlap.width { base[to + i] = PixelConversion.read(source, at: from + i, format: format) }
                        }
                    }
                }
            }
        }
        return pixels
    }

    /// Copies a borrowed premultiplied Float32 region into native tiles. The stride is in pixels.
    mutating func writeFloatPixels(_ pixels: UnsafeBufferPointer<SIMD4<Float>>, stride: Int, in rect: IntRect) {
        precondition(surface.format == .rgba32f && stride >= rect.width && pixels.count >= stride * rect.height)
        guard let base = pixels.baseAddress, !rect.isEmpty else { return }
        let region = rect.offsetBy(dx: -offset.x, dy: -offset.y)
        let coordinates = TiledSurface.tileCoords(covering: region)
        let lanes = min(8, max(1, coordinates.count / 4))
        // The borrowed pixels are read-only and the tile workers finish before this call returns.
        nonisolated(unsafe) let source = base
        _ = surface.editIndependentTiles(at: coordinates, lanes: lanes) { coordinate, address in
            let bounds = TiledSurface.tileRect(coordinate)
            let overlap = bounds.intersection(region)
            let bytesPerPixel = MemoryLayout<SIMD4<Float>>.stride
            let byteCount = overlap.width * bytesPerPixel
            var changed = false
            for y in overlap.minY..<overlap.maxY {
                let from = source + (y - region.y) * stride + overlap.x - region.x
                let to = address + ((y - bounds.y) * Tile.size + overlap.x - bounds.x) * bytesPerPixel
                if memcmp(from, to, byteCount) != 0 {
                    to.copyMemory(from: from, byteCount: byteCount)
                    changed = true
                }
            }
            return changed
        }
    }

    /// Process corrupt baseline samples like the filter input when blending a feathered edit.
    mutating func writeFloatPixels(_ pixels: [SIMD4<Float>], in rect: IntRect, selection: Selection?,
                                   finiteBaseline: Bool = false) {
        precondition(surface.format == .rgba32f && pixels.count == rect.area)
        let offset = self.offset
        let region = rect.offsetBy(dx: -offset.x, dy: -offset.y)
        let coordinates = TiledSurface.tileCoords(covering: region)
        let lanes = min(8, max(1, coordinates.count / 4))
        _ = surface.editIndependentTiles(at: coordinates, lanes: lanes) { coordinate, address in
            let bounds = TiledSurface.tileRect(coordinate)
            let overlap = bounds.intersection(region)
            let tile = address.assumingMemoryBound(to: SIMD4<Float>.self)
            var changed = false
            for y in overlap.minY..<overlap.maxY {
                for x in overlap.minX..<overlap.maxX {
                    let coverage = selection?.mask[x + offset.x, y + offset.y] ?? 255
                    guard coverage != 0 else { continue }
                    let i = (y - bounds.y) * Tile.size + x - bounds.x
                    var before = tile[i]
                    if finiteBaseline {
                        if !before.w.isFinite || before.w <= 0 { before = .zero }
                        else {
                            for channel in 0..<3 where !before[channel].isFinite { before[channel] = 0 }
                            before.w = min(1, before.w)
                        }
                    }
                    let new = pixels[(y - region.y) * region.width + x - region.x]
                    let weight = Float(coverage) / 255
                    var result = coverage == 255 ? new : before + (new - before) * weight
                    if coverage < 255 && (!result.x.isFinite || !result.y.isFinite || !result.z.isFinite) {
                        // Opposite finite extremes can overflow the difference before weighting.
                        let limit = Float.greatestFiniteMagnitude
                        for channel in 0..<3 where !result[channel].isFinite && before[channel].isFinite && new[channel].isFinite {
                            result[channel] = clamp(before[channel] * (1 - weight) + new[channel] * weight, -limit, limit)
                        }
                    }
                    if result != tile[i] {
                        tile[i] = result
                        changed = true
                    }
                }
            }
            return changed
        }
    }
}
