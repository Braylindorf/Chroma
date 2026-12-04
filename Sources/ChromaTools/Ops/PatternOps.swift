import ChromaCore
import simd

/// Pattern creation and tiling fill operations (Edit ▸ Define Pattern, Edit ▸ Fill with Pattern).
public enum PatternOps {
    /// Fills the selection (or the whole canvas when `selection == nil`) on `raster` by seamlessly
    /// tiling `pattern` at a percentage of its native size. `origin` sets the repeat's document-space origin.
    public static func fill(
        _ raster: inout RasterContent,
        canvas: IntSize,
        selection: Selection?,
        pattern: Pattern,
        origin: IntPoint = .zero,
        scale: Double = 100,
        opacity: Float = 1,
        blendMode: BlendMode = .normal,
        preserveTransparency: Bool = false
    ) {
        fill(&raster, canvas: canvas, selection: selection, pattern: pattern, origin: origin, scale: scale,
             opacity: opacity,
             blendMode: blendMode, preserveTransparency: preserveTransparency, gray: nil)
    }

    package static func fill(_ raster: inout RasterContent, canvas: IntSize, selection: Selection?, pattern: Pattern,
                             origin: IntPoint, scale: Double, opacity: Float, blendMode: BlendMode,
                             preserveTransparency: Bool,
                             gray: GrayWorkingSpace?) {
        let opacity = clamp(opacity, 0, 1)
        guard opacity > 0, !pattern.isEmpty else { return }
        let canvasRect = IntRect(size: canvas)
        let area = selection.map { ($0.bounds ?? .zero).intersection(canvasRect) } ?? canvasRect
        guard !area.isEmpty else { return }

        let pw = pattern.width
        let ph = pattern.height
        let exact = raster.surface.format == .rgba16u
        let scaled = ScaledPattern(pattern: pattern, percent: scale, origin: origin, format: raster.surface.format)
        if exact {
            raster.editExact16(in: area, allocatedOnly: preserveTransparency) { point, original in
                let weight = selection?.coverage(point.x, point.y) ?? 1
                guard weight > 0 else { return original }
                let source = scaled?.pixel(point.x, point.y)
                    ?? pattern.exactPremultipliedPixel(atX: point.x - origin.x, y: point.y - origin.y)
                let paint = Exact16Paint(source: source, mode: blendMode,
                                         preserveTransparency: preserveTransparency, gray: gray)
                return paint.pixel(over: original, coverage: weight * opacity,
                                   noise: blendMode == .dissolve ? paintNoise(point.x, point.y) : 0)
            }
            return
        }

        let table = scaled == nil ? ScaledPattern.table(of: pattern, for: raster.surface.format) : []
        let offset = raster.offset
        let maskData = selection?.mask.data
        let maskStride = selection?.mask.width ?? 0

        func run(mask: UnsafeBufferPointer<UInt8>) {
            table.withUnsafeBufferPointer { srcPixels in
                for coord in TiledSurface.tileCoords(covering: area.offsetBy(dx: -offset.x, dy: -offset.y)) {
                    if preserveTransparency && raster.surface.tiles[coord] == nil { continue }
                    let tile = TiledSurface.tileRect(coord).offset(by: offset)
                    let overlap = area.intersection(tile)
                    _ = raster.editPaintTile(coord) { pixels in
                        var changed = false
                        for y in overlap.minY..<overlap.maxY {
                            let py = Pattern.wrap(y - origin.y, ph)
                            let rowBase = py * pw
                            var i = (y - tile.y) * Tile.size + overlap.x - tile.x
                            var s = y * maskStride + overlap.x
                            for x in overlap.minX..<overlap.maxX {
                                defer { i += 1; s += 1 }
                                let k = mask.isEmpty ? 1 : Float(mask[s]) * (1 / 255)
                                if k == 0 { continue }
                                let px = Pattern.wrap(x - origin.x, pw)
                                let src = scaled?.pixel(x, y) ?? srcPixels[rowBase + px]
                                if src.w == 0 && blendMode == .normal { continue }
                                let dst = pixels.read(i)
                                let result = paintComposite(
                                    src, over: dst, mode: blendMode, opacity: opacity * k,
                                    preserveTransparency: preserveTransparency,
                                    noise: blendMode == .dissolve ? paintNoise(x, y) : 0
                                )
                                if result != dst, pixels.write(result, at: i) { changed = true }
                            }
                        }
                        return changed
                    }
                }
            }
        }

        if let maskData {
            maskData.withUnsafeBufferPointer { run(mask: $0) }
        } else {
            run(mask: UnsafeBufferPointer(start: nil, count: 0))
        }
    }

    /// Captures a new `Pattern` from the active selection (or the raster's visible content within the canvas).
    /// Returns `nil` when the region is empty.
    public static func definePattern(
        name: String,
        from raster: RasterContent,
        canvas: IntSize,
        selection: Selection?
    ) -> Pattern? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "Pattern" : trimmed
        if raster.surface.format == .rgba16u {
            let area = (selection == nil ? raster.contentBounds() : selection?.bounds)?
                .intersection(IntRect(size: canvas)) ?? .zero
            guard !area.isEmpty else { return nil }
            return captureExact16(name: name, from: raster, in: area, selection: selection)
        }
        guard let copied = PixelOps.copy(raster, canvas: canvas, selection: selection) else { return nil }
        return Pattern(name: name, buffer: copied.buffer)
    }

    /// Captures associated Float32 samples within the selection bounds or visible raster bounds.
    package static func defineFloat32Pattern(name: String, from raster: RasterContent, canvas: IntRect,
                                              selection: Selection?) -> Pattern? {
        let area = (selection.map { $0.bounds ?? .zero } ?? raster.contentBounds() ?? .zero).intersection(canvas)
        guard !area.isEmpty, raster.surface.format == .rgba32f else { return nil }
        return captureFloat32(name: name, pixels: raster.readFloatPixels(in: area), in: area, selection: selection)
    }

    package static func captureFloat32(name: String, pixels: [SIMD4<Float>], in area: IntRect,
                                       selection: Selection?) -> Pattern? {
        guard !area.isEmpty, pixels.count == area.area else { return nil }
        var pixels = pixels
        if let selection {
            pixels.withUnsafeMutableBufferPointer { output in
                for y in area.minY..<area.maxY {
                    let row = (y - area.y) * area.width - area.x
                    for x in area.minX..<area.maxX {
                        output[row + x] *= selection.mask.value(x, y)
                    }
                }
            }
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Pattern(name: name.isEmpty ? "Pattern" : name, size: area.size, floatPixels: pixels)
    }

    /// Captures an exact tile over an explicit rectangle, including any transparent margins.
    package static func captureExact16(name: String, from raster: RasterContent, in area: IntRect,
                                       selection: Selection? = nil) -> Pattern? {
        guard !area.isEmpty, raster.surface.format == .rgba16u else { return nil }
        let words = [SIMD4<UInt16>](unsafeUninitializedCapacity: area.area) { output, count in
            for y in area.minY..<area.maxY {
                for x in area.minX..<area.maxX {
                    let coverage = selection?.mask[x, y] ?? 255
                    let point = IntPoint(x: x, y: y)
                    var pixel: SIMD4<UInt16> = coverage == 0 ? .zero : raster.exact16Pixel(at: point) ?? .zero
                    let weighted = UInt32(pixel.w) * UInt32(coverage)
                    pixel.w = UInt16((weighted + 127) / 255)
                    output.initializeElement(at: count, to: pixel)
                    count += 1
                }
            }
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Pattern(name: name.isEmpty ? "Pattern" : name, size: area.size, words: words)
    }

    /// Captures a new `Pattern` from a document-sized `PixelBuffer` (e.g. flattened/solid-color fallback),
    /// cropped and masked to `selection` when present.
    public static func definePattern(
        name: String,
        from buffer: PixelBuffer,
        selection: Selection?
    ) -> Pattern? {
        let canvas = buffer.size
        guard !canvas.isEmpty else { return nil }
        let area: IntRect
        if let selection {
            guard let bounds = selection.bounds else { return nil }
            area = bounds.intersection(IntRect(size: canvas))
        } else {
            area = IntRect(size: canvas)
        }
        guard !area.isEmpty else { return nil }
        var cropped = buffer.cropped(to: area)
        if let mask = selection?.mask {
            mask.data.withUnsafeBufferPointer { sel in
                cropped.data.withUnsafeMutableBufferPointer { pixels in
                    let src = UnsafeBufferPointer(pixels)
                    for y in 0..<area.height {
                        var i = y * area.width * 4
                        var s = (y + area.y) * mask.width + area.x
                        for _ in 0..<area.width {
                            let k = sel[s]
                            if k != 255 {
                                writePaintPixel(readPaintPixel(src, i) * (Float(k) * (1 / 255)), pixels, i)
                            }
                            i += 4
                            s += 1
                        }
                    }
                }
            }
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Pattern(name: trimmed.isEmpty ? "Pattern" : trimmed, buffer: cropped)
    }
}
