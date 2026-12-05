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
        fill(&raster, in: area, coverage: selection?.mask, origin: .zero, color: color,
             opacity: opacity, blendMode: blendMode, preserveTransparency: preserveTransparency)
    }

    /// Fills a non-exact raster with byte coverage stored relative to `origin`.
    static func fill(_ raster: inout RasterContent, in area: IntRect, coverage: GrayBuffer?, origin: IntPoint,
                     color: RGBA, opacity: Float, blendMode: BlendMode, preserveTransparency: Bool) {
        let src = color.premultiplied
        modify(&raster, area: area, selection: coverage, selectionOrigin: origin,
               skipMissingTiles: preserveTransparency) { x, y, dst, k in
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

    /// Copies pixels for a new layer. Exact integer planes keep their storage; other copies use the
    /// document format. Float32 destinations are built directly from the source tiles.
    package static func copyRaster(_ source: RasterContent, canvas: IntSize, selection: Selection?,
                                   format: PixelFormat) -> RasterContent? {
        switch (source.surface.format, format) {
        case (.rgba16u, _):
            guard var copied = copyExact16(source, selection: selection)?.raster else { return nil }
            if selection != nil { copied.surface.prune() }
            return copied
        case (_, .rgba32f):
            return copyFloat32Raster(source, area: selectionArea(selection, canvas: canvas), mask: selection?.mask)
        default:
            guard let (buffer, origin) = copy(source, canvas: canvas, selection: selection) else { return nil }
            return RasterContent(buffer: buffer, at: origin, format: format)
        }
    }

    private static func copyFloat32Raster(_ source: RasterContent, area: IntRect, mask: GrayBuffer?) -> RasterContent? {
        guard !area.isEmpty else { return nil }
        var result = RasterContent(format: .rgba32f, at: source.offset)
        let side = Tile.size
        let stride = mask?.width ?? 0
        withOptionalBuffer(mask?.data) { coverage in
            for (coordinate, stored) in source.surface.tiles {
                let tileRect = TiledSurface.tileRect(coordinate).offset(by: source.offset)
                let hit = area.intersection(tileRect)
                guard !hit.isEmpty, !stored.isFullyTransparent else { continue }
                let tile = stored.converted(to: .rgba32f)
                tile.withUnsafeBytes { bytes in
                    let pixels = bytes.bindMemory(to: SIMD4<Float>.self)
                    let fullySelected = hit == tileRect && (coverage.isEmpty || (hit.minY..<hit.maxY).allSatisfy { y in
                        let start = y * stride + hit.x
                        return coverage[start..<(start + side)].allSatisfy { $0 == 255 }
                    })
                    // Whole tiles share storage when there is no color below zero alpha to clear.
                    if fullySelected && (tile.uniformPixelBits != nil || !pixels.contains(where: { $0.w == 0 && $0 != .zero })) {
                        result.surface.setTile(tile, at: coordinate)
                        return
                    }
                    _ = result.surface.editTileBytes(at: coordinate) { address in
                        let output = address.assumingMemoryBound(to: SIMD4<Float>.self)
                        var hasPixels = false
                        for y in hit.minY..<hit.maxY {
                            var index = (y - tileRect.y) * side + hit.x - tileRect.x
                            var sample = y * stride + hit.x
                            for _ in 0..<hit.width {
                                defer { index += 1; sample += 1 }
                                let weight = coverage.isEmpty ? 255 : coverage[sample]
                                guard weight != 0 else { continue }
                                let pixel = pixels[index]
                                let value = weight == 255 ? pixel : pixel * (Float(weight) / 255)
                                guard value.w != 0 else { continue }
                                output[index] = value
                                hasPixels = true
                            }
                        }
                        return hasPixels
                    }
                }
            }
        }
        return result
    }

    /// Selected pixels as a working buffer plus its document origin. nil if the copy area is empty.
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
        guard opacity > 0, color.a > 0 else { return }
        let src = color.premultiplied
        let opacity = min(opacity, 1)
        withStrokeCoverage(canvas: canvas, selection: selection, width: width, location: location) { effectArea, coverage in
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
    }

    /// Supplies the same antialiased stroke geometry for rasters and layer masks.
    static func withStrokeCoverage(canvas: IntSize, selection: Selection, width: Int, location: StrokeLocation,
                                   _ apply: (IntRect, (Int, Int) -> Float) throws -> Void) rethrows {
        guard width > 0, let bounds = selection.bounds else { return }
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
        func coverage(_ x: Int, _ y: Int) -> Float {
            let d = field.distance(x, y)
            return max(0, min(d + 0.5, outside) - max(d - 0.5, -inside))
        }
        try apply(effectArea, coverage)
    }

    /// Applies coverage in each raster tile's own storage format.
    package static func applyMask(_ mask: LayerMask, to raster: inout RasterContent, word: Bool) {
        let coverage = LayerCoverage(pixel: mask, vector: nil)
        let offset = raster.offset
        let format = raster.surface.format
        let coords = raster.surface.tiles.keys.filter {
            mask.effectiveOutside != 1 || mask.effectiveBounds.intersects(TiledSurface.tileRect($0).offset(by: offset))
        }
        if format == .rgba16u {
            _ = raster.surface.editIndependentTiles(at: coords, lanes: 2) { coord, storage in
                let rect = TiledSurface.tileRect(coord).offset(by: offset)
                let samples = MaskBakeTile(coverage, in: rect, word: true)
                let pixels = storage.assumingMemoryBound(to: SIMD4<UInt16>.self)
                var changed = false
                for row in 0..<Tile.size {
                    for column in 0..<Tile.size {
                        let index = row * Tile.size + column
                        let old = pixels[index].w
                        guard old != 0 else { continue }
                        let code = UInt32(samples.wordCode(at: IntPoint(x: rect.x + column, y: rect.y + row)))
                        let alpha = UInt16((UInt32(old) * code + 32767) / 65535)
                        if alpha != old { pixels[index].w = alpha; changed = true }
                    }
                }
                return changed
            }
            return
        }
        for coord in coords {
            let rect = TiledSurface.tileRect(coord).offset(by: offset)
            let samples = MaskBakeTile(coverage, in: rect, word: word)
            _ = raster.editPaintTile(coord) { pixels in
                var changed = false
                for row in 0..<Tile.size {
                    for column in 0..<Tile.size {
                        let index = row * Tile.size + column
                        let old = pixels.read(index)
                        guard old.w > 0 else { continue }
                        let value = samples.value(at: IntPoint(x: rect.x + column, y: rect.y + row))
                        if value != 1, pixels.write(old * value, at: index) { changed = true }
                    }
                }
                return changed
            }
        }
    }

    package static func applyFloatMask(_ mask: LayerMask, to raster: inout RasterContent) {
        guard raster.surface.format == .rgba32f else { return }
        applyMask(mask, to: &raster, word: true)
    }

    package static func applyExact16Mask(_ mask: LayerMask, to raster: inout RasterContent) {
        guard raster.surface.format == .rgba16u else { return }
        applyMask(mask, to: &raster, word: true)
    }

    static func selectionArea(_ selection: Selection?, canvas: IntSize) -> IntRect {
        let rect = IntRect(size: canvas)
        return selection.map { ($0.bounds ?? .zero).intersection(rect) } ?? rect
    }

    private static func modify(_ raster: inout RasterContent, area: IntRect, selection: GrayBuffer? = nil,
                               selectionOrigin: IntPoint = .zero, skipMissingTiles: Bool = false,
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
                        var s = (y - selectionOrigin.y) * maskStride + overlap.x - selectionOrigin.x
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
