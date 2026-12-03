// CONTRACT. Pixel operations behind Edit menu commands.
import ChromaCore

public enum StrokeLocation: String, Codable, Sendable, CaseIterable { case inside, center, outside }

public enum PixelOps {
    /// Fills the selection (or the whole canvas when nil) on a raster with `color`.
    public static func fill(_ raster: inout RasterContent, canvas: IntSize, selection: Selection?,
                            color: RGBA, opacity: Float = 1, blendMode: BlendMode = .normal,
                            preserveTransparency: Bool = false) {
        let opacity = clamp(opacity, 0, 1)
        let src = color.premultiplied
        guard opacity > 0, src.w > 0 else { return }
        let area = selectionArea(selection, canvas: canvas)
        if raster.surface.format == .rgba16u {
            let paint = Exact16Paint(source: src, mode: blendMode, preserveTransparency: preserveTransparency, gray: nil)
            raster.editExact16(in: area, allocatedOnly: preserveTransparency) { point, original in
                let k = selection?.coverage(point.x, point.y) ?? 1
                return paint.pixel(over: original, coverage: opacity * k,
                                   noise: blendMode == .dissolve ? paintNoise(point.x, point.y) : 0)
            }
            return
        }
        modify(&raster, area: area, selection: selection?.mask, skipMissingTiles: preserveTransparency) { x, y, dst, k in
            paintComposite(src, over: dst, mode: blendMode, opacity: opacity * k,
                           preserveTransparency: preserveTransparency,
                           noise: blendMode == .dissolve ? paintNoise(x, y) : 0)
        }
    }

    /// Clears selected pixels to transparent (Delete key on a pixel layer).
    public static func clear(_ raster: inout RasterContent, canvas: IntSize, selection: Selection?) {
        let area = selectionArea(selection, canvas: canvas)
        guard !area.isEmpty else { return }
        if raster.surface.format == .rgba16u {
            raster.editExact16(in: area, allocatedOnly: true) { point, original in
                Exact16.reducingAlpha(original, by: selection?.coverage(point.x, point.y) ?? 1)
            }
            return
        }
        if selection == nil {
            let offset = raster.offset
            raster.surface.clear(area.offsetBy(dx: -offset.x, dy: -offset.y))
            return
        }
        modify(&raster, area: area, selection: selection?.mask, skipMissingTiles: true) { _, _, dst, k in
            dst * (1 - k)
        }
    }

    /// Selected pixels as a buffer plus its document origin (Copy / Layer via Copy). nil if empty.
    public static func copy(_ raster: RasterContent, canvas: IntSize, selection: Selection?) -> (buffer: PixelBuffer, origin: IntPoint)? {
        guard raster.surface.format != .rgba16u else { return nil }
        let bounds = selection.map { $0.bounds ?? .zero } ?? raster.contentBounds() ?? .zero
        let area = bounds.intersection(IntRect(size: canvas))
        guard !area.isEmpty else { return nil }
        var buffer = raster.read(documentRect: area)
        if let mask = selection?.mask {
            mask.data.withUnsafeBufferPointer { selection in
                buffer.data.withUnsafeMutableBufferPointer { pixels in
                    let source = UnsafeBufferPointer(pixels)
                    for y in 0..<area.height {
                        var i = y * area.width * 4
                        var s = (y + area.y) * mask.width + area.x
                        for _ in 0..<area.width {
                            let k = selection[s]
                            if k != 255 { writePaintPixel(readPaintPixel(source, i) * (Float(k) / 255), pixels, i) }
                            i += 4
                            s += 1
                        }
                    }
                }
            }
        }
        return (buffer, area.origin)
    }

    /// Strokes the selection edge with `width` px of `color`.
    public static func stroke(_ raster: inout RasterContent, canvas: IntSize, selection: Selection,
                              width: Int, color: RGBA, location: StrokeLocation, opacity: Float = 1, blendMode: BlendMode = .normal) {
        stroke(&raster, canvas: canvas, selection: selection, width: width, color: color, location: location,
               opacity: opacity, blendMode: blendMode, preserveTransparency: false)
    }

    /// Strokes a selection while optionally preserving the destination alpha.
    package static func stroke(_ raster: inout RasterContent, canvas: IntSize, selection: Selection,
                              width: Int, color: RGBA, location: StrokeLocation, opacity: Float,
                              blendMode: BlendMode, preserveTransparency: Bool) {
        guard width > 0, opacity > 0, color.a > 0, let bounds = selection.bounds else { return }
        let canvasRect = IntRect(size: canvas)
        let width = min(width, max(canvas.width, canvas.height) * 2)
        guard width > 0 else { return }
        let inside: Float, outside: Float
        switch location {
        case .inside: inside = Float(width); outside = 0
        case .center: inside = Float(width) / 2; outside = inside
        case .outside: inside = 0; outside = Float(width)
        }
        let halo = Int(outside.rounded(.up)) + 1
        let fieldArea = bounds.insetBy(dx: -halo, dy: -halo)
            .intersection(canvasRect.insetBy(dx: -1, dy: -1))
        let effectArea = (outside > 0 ? fieldArea : bounds).intersection(canvasRect)
        guard !effectArea.isEmpty else { return }
        let field = StrokeDistanceField(mask: selection.mask, area: fieldArea)
        let src = color.premultiplied
        let opacity = min(opacity, 1)
        func coverage(_ x: Int, _ y: Int) -> Float {
            let d = field.distance(x, y)
            return max(0, min(d + 0.5, outside) - max(d - 0.5, -inside))
        }
        if raster.surface.format == .rgba16u {
            let paint = Exact16Paint(source: src, mode: blendMode, preserveTransparency: preserveTransparency, gray: nil)
            raster.editExact16(in: effectArea, allocatedOnly: preserveTransparency) { point, original in
                paint.pixel(over: original, coverage: opacity * coverage(point.x, point.y),
                            noise: blendMode == .dissolve ? paintNoise(point.x, point.y) : 0)
            }
            return
        }
        modify(&raster, area: effectArea, skipMissingTiles: preserveTransparency) { x, y, dst, _ in
            let k = coverage(x, y)
            guard k > 0 else { return dst }
            return paintComposite(src, over: dst, mode: blendMode, opacity: opacity * k, preserveTransparency: preserveTransparency,
                                  noise: blendMode == .dissolve ? paintNoise(x, y) : 0)
        }
    }

    /// Applies a layer mask to native alpha using integer rounding and keeps all color words.
    package static func applyExact16Mask(_ mask: LayerMask, to raster: inout RasterContent) {
        guard raster.surface.format == .rgba16u, let area = raster.surface.allocatedBounds?.offset(by: raster.offset) else { return }
        raster.editExact16(in: area, allocatedOnly: true) { point, original in
            var result = original
            // A divisor of 65535 has no half ties. The multiply and rounding bias fit in UInt32.
            result.w = UInt16((UInt32(original.w) * UInt32(mask.code(atDocument: point)) + 32767) / 65535)
            return result
        }
    }

    private static func selectionArea(_ selection: Selection?, canvas: IntSize) -> IntRect {
        let rect = IntRect(size: canvas)
        return selection.map { ($0.bounds ?? .zero).intersection(rect) } ?? rect
    }

    private static func modify(_ raster: inout RasterContent, area: IntRect, selection: GrayBuffer? = nil,
                               skipMissingTiles: Bool = false,
                               _ color: (Int, Int, SIMD4<Float>, Float) -> SIMD4<Float>) {
        guard raster.surface.format != .rgba16u, !area.isEmpty else { return }
        let offset = raster.offset
        let maskStride = selection?.width ?? 0
        withOptionalBuffer(selection?.data) { mask in
            for coord in TiledSurface.tileCoords(covering: area.offsetBy(dx: -offset.x, dy: -offset.y)) {
                if skipMissingTiles && raster.surface.tiles[coord] == nil { continue }
                let tile = TiledSurface.tileRect(coord).offset(by: offset)
                let overlap = area.intersection(tile)
                _ = raster.editPaintTile(coord) { pixels in
                    var changed = false
                    for y in overlap.minY..<overlap.maxY {
                        var i = (y - tile.y) * Tile.size + overlap.x - tile.x
                        var s = y * maskStride + overlap.x
                        for x in overlap.minX..<overlap.maxX {
                            defer { i += 1; s += 1 }
                            let k = mask.isEmpty ? 1 : Float(mask[s]) / 255
                            if k == 0 { continue }
                            let dst = pixels.read(i)
                            let result = color(x, y, dst, k)
                            if result != dst, pixels.write(result, at: i) { changed = true }
                        }
                    }
                    return changed
                }
            }
        }
    }
}

/// Signed Euclidean distance in pixel-center coordinates. Running the exact
/// squared distance transform along each axis avoids scanning a neighborhood
/// whose cost grows with stroke width.
private struct StrokeDistanceField {
    let area: IntRect
    let distance: [Float]

    init(mask: GrayBuffer, area: IntRect) {
        self.area = area
        let pixels = mask.cropped(to: area).data
        let threshold = max(1, min(128, pixels.max() ?? 1))
        let inside = Self.squaredDistances(area.size, pixels, threshold: threshold, toInside: true)
        let outside = Self.squaredDistances(area.size, pixels, threshold: threshold, toInside: false)
        distance = Array(unsafeUninitializedCapacity: area.area) { out, count in
            for i in pixels.indices {
                let coverage = pixels[i]
                if coverage > 0 && coverage < 255 {
                    out[i] = 0.5 - Float(coverage) / 255
                } else if coverage >= threshold {
                    out[i] = 0.5 - outside[i].squareRoot()
                } else {
                    out[i] = inside[i].squareRoot() - 0.5
                }
            }
            count = area.area
        }
    }

    @inline(__always)
    func distance(_ x: Int, _ y: Int) -> Float { distance[(y - area.y) * area.width + x - area.x] }

    private static func squaredDistances(_ size: IntSize, _ pixels: [UInt8], threshold: UInt8,
                                         toInside: Bool) -> [Float] {
        var field = pixels.map { ($0 >= threshold) == toInside ? Float(0) : .infinity }
        let limit = max(size.width, size.height)
        var sites = [Int](repeating: 0, count: limit)
        var cutoffs = [Float](repeating: 0, count: limit + 1)
        var input = [Float](repeating: 0, count: limit)
        field.withUnsafeMutableBufferPointer { field in
            func transform(base: Int, stride: Int, count: Int) {
                var end = -1
                for i in 0..<count { input[i] = field[base + i * stride] }
                for i in 0..<count where input[i].isFinite {
                    var cutoff = -Float.infinity
                    while end >= 0 {
                        let j = sites[end]
                        cutoff = 0.5 * (Float(i + j) + (input[i] - input[j]) / Float(i - j))
                        if cutoff > cutoffs[end] { break }
                        end -= 1
                    }
                    end += 1
                    sites[end] = i
                    cutoffs[end] = end == 0 ? -.infinity : cutoff
                }
                guard end >= 0 else { return }
                cutoffs[end + 1] = .infinity
                var site = 0
                for i in 0..<count {
                    while cutoffs[site + 1] < Float(i) { site += 1 }
                    let delta = Float(i - sites[site])
                    field[base + i * stride] = delta * delta + input[sites[site]]
                }
            }
            for y in 0..<size.height { transform(base: y * size.width, stride: 1, count: size.width) }
            for x in 0..<size.width { transform(base: x, stride: size.width, count: size.height) }
        }
        return field
    }
}
