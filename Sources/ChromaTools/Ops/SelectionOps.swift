// Selection construction and Select-menu operations.
import Accelerate
import ChromaCore
import CoreGraphics

public enum SelectionOps {
    /// Rasterizes a rectangle to canvas-sized coverage.
    public static func rectangle(_ rect: CGRect, canvas: IntSize, antiAlias: Bool = true, feather: Double = 0) -> Selection {
        rasterize(CGPath(rect: rect.standardized, transform: nil), canvas: canvas, antiAlias: antiAlias, feather: feather)
    }

    /// Rasterizes an ellipse inscribed in the given rectangle.
    public static func ellipse(_ rect: CGRect, canvas: IntSize, antiAlias: Bool = true, feather: Double = 0) -> Selection {
        rasterize(CGPath(ellipseIn: rect.standardized, transform: nil), canvas: canvas, antiAlias: antiAlias, feather: feather)
    }

    /// Closed polygon (lasso, polygonal lasso), even-odd fill.
    public static func polygon(_ points: [CGPoint], canvas: IntSize, antiAlias: Bool = true, feather: Double = 0) -> Selection {
        guard points.count >= 3 else { return Selection(size: canvas) }
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        return rasterize(path, canvas: canvas, antiAlias: antiAlias, feather: feather)
    }

    static func rasterize(_ path: CGPath, canvas: IntSize, antiAlias: Bool, feather radius: Double,
                          rule: CGPathFillRule = .evenOdd) -> Selection {
        let bounds = path.boundingBoxOfPath.intersection(CGRect(origin: .zero, size: canvas.cgSize))
        guard !bounds.isNull, !bounds.isEmpty else { return Selection(size: canvas) }
        let rect = IntRect(enclosing: bounds)
        let coverage = rasterizeCoverage(path, in: rect, antiAlias: antiAlias, rule: rule)
        var mask = GrayBuffer(size: canvas)
        mask.placeCoverage(coverage, at: rect.origin)
        return feather(Selection(mask: mask, nonZeroWithin: rect), radius: radius)
    }

    static func rasterizeCoverage(_ path: CGPath, in rect: IntRect, antiAlias: Bool, rule: CGPathFillRule) -> GrayBuffer {
        var coverage = GrayBuffer(size: rect.size)
        coverage.data.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: rect.width, height: rect.height,
                                          bitsPerComponent: 8, bytesPerRow: rect.width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.translateBy(x: -CGFloat(rect.x), y: CGFloat(rect.maxY))
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(path, using: rule, antialiased: antiAlias)
        }
        return coverage
    }

    /// Flood/global color match on `image` from `seed` (Magic Wand). Tolerance 0…255.
    public static func magicWand(image: PixelBuffer, seed: IntPoint, tolerance: Double, contiguous: Bool, antiAlias: Bool) -> Selection {
        guard image.bounds.contains(seed) else { return Selection(size: image.size) }
        return magicWand(colors: SelectionColors(image), seed: seed, tolerance: tolerance, contiguous: contiguous, antiAlias: antiAlias)
    }

    static func magicWand(colors: SelectionColors, seed: IntPoint, tolerance: Double, contiguous: Bool, antiAlias: Bool) -> Selection {
        guard IntRect(size: colors.size).contains(seed) else { return Selection(size: colors.size) }
        let seedIndex = seed.y * colors.size.width + seed.x
        let target = colors[seedIndex]
        let limit = colors.tolerance(tolerance)
        var mask = GrayBuffer(size: colors.size)
        // Where coverage can be: a contiguous fill stays inside its flood bounds, plus one pixel of antialiasing.
        var region = mask.bounds
        if contiguous {
            mask.data[seedIndex] = 255
            let flooded = colors.flood(from: [seedIndex], into: &mask.data) { _, next in
                SelectionColors.distance(colors[next], target) <= limit
            }
            region = (flooded ?? IntRect(x: seed.x, y: seed.y, width: 1, height: 1)).insetBy(dx: -1, dy: -1).intersection(mask.bounds)
        } else {
            for i in mask.data.indices where SelectionColors.distance(colors[i], target) <= limit {
                mask.data[i] = 255
            }
        }
        if antiAlias { mask = colors.antialias(mask, target: target, limit: limit, in: region) }
        return Selection(mask: mask, nonZeroWithin: region)
    }

    /// Selection from a layer's alpha (⌘-click layer thumbnail).
    public static func fromAlpha(of raster: RasterContent, canvas: IntSize) -> Selection {
        var mask = GrayBuffer(size: canvas)
        for (coord, tile) in raster.surface.tiles {
            writeAlpha(of: tile, at: TiledSurface.tileRect(coord).offset(by: raster.offset), to: &mask)
        }
        return Selection(mask: mask)
    }

    /// Selection from a native ink layer's alpha plane. Ink under zero alpha selects nothing.
    public static func fromAlpha(of raster: CMYKRaster, canvas: IntSize) -> Selection {
        var mask = GrayBuffer(size: canvas)
        for (coord, tile) in raster.tiles {
            writeAlpha(of: tile, at: TiledSurface.tileRect(coord).offset(by: raster.offset), to: &mask)
        }
        return Selection(mask: mask)
    }

    /// Selection from the alpha of the layer's own pixels or inks, or nil when it stores none (groups, adjustments, fills).
    package static func fromAlpha(of layer: Layer, canvas: IntSize) -> Selection? {
        layer.inkRaster.map { fromAlpha(of: $0, canvas: canvas) } ?? layer.raster.map { fromAlpha(of: $0, canvas: canvas) }
    }

    /// Whether `fromAlpha(of:canvas:)` would select anything. Reads the stored alpha in place and stops at the first
    /// covered sample on the canvas, so it can run whenever a menu's state is refreshed.
    package static func hasCoverage(_ layer: Layer, canvas: IntSize) -> Bool {
        let bounds = IntRect(size: canvas)
        if let raster = layer.inkRaster {
            return raster.tiles.contains { coord, tile in
                let rect = TiledSurface.tileRect(coord).offset(by: raster.offset)
                let visible = rect.intersection(bounds)
                return !visible.isEmpty && hasAlpha(tile) && hasCoverage(tile, at: rect, in: visible)
            }
        }
        guard let raster = layer.raster else { return false }
        return raster.surface.tiles.contains { coord, tile in
            let rect = TiledSurface.tileRect(coord).offset(by: raster.offset)
            let visible = rect.intersection(bounds)
            return !visible.isEmpty && !tile.isFullyTransparent && hasCoverage(tile, at: rect, in: visible)
        }
    }

    private static func hasCoverage(_ tile: Tile, at tileRect: IntRect, in visible: IntRect) -> Bool {
        tile.withUnsafeBytes { raw in
            switch tile.format {
            case .rgba8:
                return contains(at: tileRect, in: visible) { raw[$0 * 4 + 3] != 0 }
            case .rgba16u:
                let words = raw.bindMemory(to: UInt16.self)
                return contains(at: tileRect, in: visible) { coverageByte(words[$0 * 4 + 3]) != 0 }
            case .rgba16f:
                let halves = raw.bindMemory(to: Float16.self)
                return contains(at: tileRect, in: visible) { coverageByte(Float(halves[$0 * 4 + 3])) != 0 }
            case .rgba32f:
                let floats = raw.bindMemory(to: Float.self)
                return contains(at: tileRect, in: visible) { coverageByte(floats[$0 * 4 + 3]) != 0 }
            }
        }
    }

    private static func hasCoverage(_ tile: CMYKTile, at tileRect: IntRect, in visible: IntRect) -> Bool {
        tile.storage.withBytes { raw in
            let plane = UnsafeRawBufferPointer(rebasing: raw[tile.format.alphaOffset...])
            switch tile.format {
            case .cmyk8:
                return contains(at: tileRect, in: visible) { plane[$0] != 0 }
            case .cmyk16:
                let words = plane.bindMemory(to: UInt16.self)
                return contains(at: tileRect, in: visible) { coverageByte(words[$0]) != 0 }
            }
        }
    }

    /// `covered` takes the index of a pixel in the tile.
    @inline(__always)
    private static func contains(at tileRect: IntRect, in visible: IntRect, _ covered: (Int) -> Bool) -> Bool {
        for y in visible.minY..<visible.maxY {
            let source = (y - tileRect.y) * Tile.size - tileRect.x
            for x in visible.minX..<visible.maxX where covered(source + x) { return true }
        }
        return false
    }

    /// Reads the alpha plane eight bytes at a time, so a large erased layer is dismissed quickly.
    private static func hasAlpha(_ tile: CMYKTile) -> Bool {
        tile.storage.withBytes { raw in
            let words = UnsafeRawBufferPointer(rebasing: raw[tile.format.alphaOffset...]).bindMemory(to: UInt64.self)
            for word in words where word != 0 { return true }
            return false
        }
    }

    /// Writes a tile's alpha as selection coverage.
    private static func writeAlpha(of tile: Tile, at tileRect: IntRect, to mask: inout GrayBuffer) {
        if tile.format == .rgba16u {
            tile.withUnsafeBytes { raw in
                let words = raw.bindMemory(to: UInt16.self)
                writeAlpha(at: tileRect, to: &mask) { coverageByte(words[$0 * 4 + 3]) }
            }
        } else if tile.format == .rgba32f {
            tile.withUnsafeBytes { raw in
                let floats = raw.bindMemory(to: Float.self)
                writeAlpha(at: tileRect, to: &mask) { coverageByte(floats[$0 * 4 + 3]) }
            }
        } else {
            tile.pixels.withUnsafeBufferPointer { input in
                writeAlpha(at: tileRect, to: &mask) { coverageByte(Float(input[$0 * 4 + 3])) }
            }
        }
    }

    private static func writeAlpha(of tile: CMYKTile, at tileRect: IntRect, to mask: inout GrayBuffer) {
        tile.storage.withBytes { raw in
            let plane = UnsafeRawBufferPointer(rebasing: raw[tile.format.alphaOffset...])
            switch tile.format {
            case .cmyk8:
                writeAlpha(at: tileRect, to: &mask) { plane[$0] }
            case .cmyk16:
                let words = plane.bindMemory(to: UInt16.self)
                writeAlpha(at: tileRect, to: &mask) { coverageByte(words[$0]) }
            }
        }
    }

    /// `sample` takes the index of a pixel in the tile.
    @inline(__always)
    private static func writeAlpha(at tileRect: IntRect, to mask: inout GrayBuffer, _ sample: (Int) -> UInt8) {
        let width = mask.width
        let rect = tileRect.intersection(mask.bounds)
        mask.data.withUnsafeMutableBufferPointer { output in
            for y in rect.minY..<rect.maxY {
                let row = y * width
                let source = (y - tileRect.y) * Tile.size - tileRect.x
                for x in rect.minX..<rect.maxX { output[row + x] = sample(source + x) }
            }
        }
    }

    /// Selection from a layer mask, including its origin and outside coverage.
    public static func fromMask(_ mask: LayerMask, canvas: IntSize) -> Selection {
        if mask.adjustments != .standard {
            return fromCoverage(LayerCoverage(pixel: mask, vector: nil), canvas: canvas)
        }
        var coverage = GrayBuffer(size: canvas, value: mask.defaultValue)
        if mask.is16Bit {
            let stored = mask.bounds.offset(by: mask.origin).intersection(coverage.bounds)
            for y in stored.minY..<stored.maxY {
                for x in stored.minX..<stored.maxX { coverage[x, y] = mask.value(atDocument: IntPoint(x: x, y: y)) }
            }
        } else {
            coverage.placeCoverage(mask.buffer, at: mask.origin)
        }
        return Selection(mask: coverage)
    }

    /// The shape of a vector mask, on or off, as a selection. An empty path selects everything, as it reveals everything.
    /// Drawn in bands, so the canvas has no size limit of its own.
    package static func fromVectorMask(_ mask: VectorMask, canvas: IntSize) throws -> Selection {
        guard !mask.path.isEmpty else { return .all(canvas) }
        var layer = Layer(name: "", content: .solidColor(.black))
        layer.vectorMask = mask
        layer.vectorMask?.isEnabled = true
        let shape = LayerCoverage(layer)
        return try selection(from: shape, canvas: canvas)
    }

    private static func fromCoverage(_ coverage: LayerCoverage, canvas: IntSize) -> Selection {
        (try? selection(from: coverage, canvas: canvas)) ?? Selection(mask: GrayBuffer(size: canvas))
    }

    private static func selection(from shape: LayerCoverage, canvas: IntSize) throws -> Selection {
        let covered = shape.vectorCrop.intersection(IntRect(size: canvas))
        var coverage = GrayBuffer(size: canvas, value: shape.vectorOutside)
        var top = covered.minY
        while top < covered.maxY {
            let rows = min(max(16_777_216 / covered.width, 1), covered.maxY - top)
            let band = try shape.rasterizedVector(in: IntRect(x: covered.x, y: top, width: covered.width, height: rows), factor: 1, word: false)
            coverage.placeCoverage(band.buffer, at: band.origin)
            top += rows
        }
        return Selection(mask: coverage)
    }

    /// Gaussian feather with sigma equal to half the feather radius. Three sliding box filters
    /// approximate the separable Gaussian in time independent of the kernel radius.
    public static func feather(_ s: Selection, radius: Double) -> Selection {
        let widths = featherBoxWidths(radius: radius, canvas: s.size)
        guard let bounds = s.bounds, !widths.isEmpty else { return s }
        let padding = widths.reduce(0) { $0 + $1 / 2 }

        // Keep a halo outside the canvas for intermediate passes. A feather can spread beyond
        // the canvas edge and back in on subsequent passes.
        let halo = min(padding, max(s.size.width, s.size.height))
        let rect = bounds.insetBy(dx: -halo, dy: -halo)
        var blurred = s.mask.coverage(in: rect)
        for width in widths { blurred = boxFilter(blurred, width: width) }
        var output = GrayBuffer(size: s.size)
        output.placeCoverage(blurred, at: rect.origin)
        return Selection(mask: output, nonZeroWithin: rect)
    }

    static func featherBoxWidths(radius: Double, canvas: IntSize) -> [Int] {
        guard radius.isFinite else { return [] }
        return FeatherBlur.widths(radius: min(radius, Double(max(canvas.width, canvas.height))))
    }

    /// Expand by a Euclidean radius, including around corners.
    public static func expand(_ s: Selection, by px: Int) -> Selection {
        morphology(s, radius: px, expanding: true)
    }

    /// Contract by a Euclidean radius. Outside the canvas counts as unselected.
    public static func contract(_ s: Selection, by px: Int) -> Selection {
        morphology(s, radius: px, expanding: false)
    }

    /// A band of the requested width centered on the selection edge.
    public static func border(_ s: Selection, width px: Int) -> Selection {
        guard px > 0 else { return s }
        var expanded = expand(s, by: px / 2)
        expanded.combine(contract(s, by: px - px / 2), mode: .subtract)
        return expanded
    }

    /// Smooths the selection using the majority coverage in a square neighborhood.
    public static func smooth(_ s: Selection, radius px: Int) -> Selection {
        guard px > 0, !s.isEmpty else { return s }
        let radius = min(px, max(s.size.width, s.size.height))
        var mask = boxFilter(s.mask, width: 2 * radius + 1)
        mask.data = mask.data.map { $0 >= 128 ? 255 : 0 }
        return Selection(mask: mask)
    }

    /// Grow: adds contiguous pixels similar to those already selected (uses wand tolerance).
    public static func grow(_ s: Selection, image: PixelBuffer, tolerance: Double) -> Selection {
        match(s, image: image, tolerance: tolerance, contiguous: true)
    }

    /// Similar: adds all pixels in the image similar to those already selected.
    public static func similar(_ s: Selection, image: PixelBuffer, tolerance: Double) -> Selection {
        match(s, image: image, tolerance: tolerance, contiguous: false)
    }

    /// Color Range with one color: selects pixels near `color` with `fuzziness` 0…200.
    public static func colorRange(image: PixelBuffer, color: RGBA, fuzziness: Double) -> Selection {
        ColorRangeImage(image).selection(ColorRangeSamples(color), fuzziness: fuzziness)
    }

    /// Outline of the selection edge at 50% coverage as a document-space path.
    public static func outline(_ s: Selection) -> CGPath { SelectionContour.path(of: s) }

    private static func match(_ s: Selection, image: PixelBuffer, tolerance: Double, contiguous: Bool) -> Selection {
        match(s, colors: SelectionColors(image), tolerance: tolerance, contiguous: contiguous)
    }

    package static func match(_ s: Selection, raster: RasterContent, canvas: IntSize,
                              tolerance: Double, contiguous: Bool) -> Selection {
        match(s, colors: SelectionColors(raster: raster, canvas: canvas), tolerance: tolerance, contiguous: contiguous)
    }

    private static func match(_ s: Selection, colors: SelectionColors, tolerance: Double, contiguous: Bool) -> Selection {
        guard !s.isEmpty, colors.size == s.size else { return s }
        let model = SelectionColorModel(colors: colors, mask: s.mask, tolerance: colors.tolerance(tolerance))
        var mask = s.mask
        if contiguous {
            let seeds = s.mask.data.indices.filter { i in
                guard s.mask.data[i] > 0 else { return false }
                let (left, right, up, down) = colors.neighbors(of: i)
                return (left >= 0 && s.mask.data[left] == 0) || (right >= 0 && s.mask.data[right] == 0)
                    || (up >= 0 && s.mask.data[up] == 0) || (down >= 0 && s.mask.data[down] == 0)
            }
            // Every selected pixel's color is in the model, so a soft edge fills in like any other match.
            for i in mask.data.indices where mask.data[i] > 0 { mask.data[i] = 255 }
            colors.flood(from: seeds, into: &mask.data) { _, next in model.contains(colors[next]) }
        } else {
            for i in mask.data.indices where model.contains(colors[i]) { mask.data[i] = 255 }
        }
        return Selection(mask: mask)
    }

    static func boxFilter(_ input: GrayBuffer, width: Int) -> GrayBuffer {
        var output = GrayBuffer(size: input.size)
        let flags = vImage_Flags(kvImageBackgroundColorFill)
        let result = input.data.withUnsafeBytes { src in
            output.data.withUnsafeMutableBytes { dst in
                var a = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress),
                                      height: vImagePixelCount(input.height), width: vImagePixelCount(input.width),
                                      rowBytes: input.width)
                var b = vImage_Buffer(data: dst.baseAddress, height: a.height, width: a.width, rowBytes: a.rowBytes)
                return vImageBoxConvolve_Planar8(&a, &b, nil, 0, 0, UInt32(width), UInt32(width), 0, flags)
            }
        }
        return result == kvImageNoError ? output : input
    }

    private static func morphology(_ s: Selection, radius px: Int, expanding: Bool) -> Selection {
        guard let bounds = s.bounds, px > 0 else { return s }
        if !expanding && px >= min(s.size.width, s.size.height) { return Selection(size: s.size) }
        let radius = min(px, 2 * max(s.size.width, s.size.height))
        let rect = (expanding ? bounds.insetBy(dx: -radius, dy: -radius) : bounds)
            .intersection(s.mask.bounds)
        let source = s.mask.coverage(in: expanding ? rect : rect.insetBy(dx: -1, dy: -1))
        let distance = SelectionDistance.squared(from: source, inside: expanding)
        var output = GrayBuffer(size: s.size)
        for y in 0..<rect.height {
            for x in 0..<rect.width {
                let i = expanding ? y * source.width + x : (y + 1) * source.width + x + 1
                let covered = distance[i].isFinite && distance[i] <= Float(radius) * Float(radius)
                if covered == expanding { output[x + rect.x, y + rect.y] = 255 }
            }
        }
        return Selection(mask: output)
    }
}

@inline(__always)
func coverageByte(_ code: UInt16) -> UInt8 { UInt8((UInt32(code) + 128) / 257) }

@inline(__always)
func coverageByte(_ value: Float) -> UInt8 {
    value.isFinite ? UInt8(clamp(value, 0, 1) * 255 + 0.5) : 0
}
