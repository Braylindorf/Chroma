import ChromaCore
import CoreGraphics
import Foundation
import simd

/// A region reader with the same document-coordinate contract as foreground analysis.
public typealias SelectionEdgeGuide = (IntRect) throws -> (image: CGImage, region: IntRect)

public enum SelectionEdgeError: LocalizedError {
    case missingGuide, unreadableGuide, unsupportedColorOutput

    public var errorDescription: String? {
        switch self {
        case .missingGuide: "Edge detection needs an analysis image."
        case .unreadableGuide: "Could not read the edge detection image."
        case .unsupportedColorOutput: "Decontaminate Colors needs a new pixel layer."
        }
    }
}

extension SelectionOps {
    /// Refine with a picture guide. The optional band shows exactly the area considered by the solve.
    public static func refine(_ selection: Selection, _ refinement: SelectionRefinement, guide: SelectionEdgeGuide?,
                              showEdge: Bool = false) throws -> (selection: Selection, band: GrayBuffer?) {
        let radius = refinement.edgeRadius
        guard radius > 0 else {
            return (refine(selection, refinement), showEdge ? GrayBuffer(size: selection.size) : nil)
        }
        guard let guide else { throw SelectionEdgeError.missingGuide }
        var mask = selection.mask
        var band = showEdge ? GrayBuffer(size: selection.size) : nil
        guard let bounds = selection.bounds else { return (selection, band) }
        let canvas = mask.bounds
        let update = bounds.insetBy(dx: -radius, dy: -radius).intersection(canvas)
        try forEachEdgeTile(in: update) { tile in
            try Task.checkCancellation()
            // An anchor on the opposite side of the band can be two radii away.
            let halo = 2 * radius + 3
            let region = tile.insetBy(dx: -halo, dy: -halo).intersection(canvas)
            let labels = EdgeLabels(selection.mask, region: region)
            guard labels.hasBoundary else { return }
            let distance = try labels.nearest { labels.isBoundary($0) }
            guard labels.indices(in: tile).contains(where: { distance.steps(at: $0) <= radius * 3 }) else { return }
            try autoreleasepool {
                let sample = try guide(region)
                let image = try EdgeGuidePixels(sample.image, region: sample.region, target: region)
                let foreground = try labels.nearest {
                    labels[$0] == 255 && distance.steps(at: $0) > radius * 3 && image.isVisible($0)
                }
                let background = try labels.nearest {
                    labels[$0] == 0 && distance.steps(at: $0) > radius * 3 && image.isVisible($0)
                }
                for y in tile.minY..<tile.maxY {
                    try Task.checkCancellation()
                    for x in tile.minX..<tile.maxX {
                        let index = labels.index(x, y)
                        let steps = distance.steps(at: index)
                        guard steps <= radius * 3 else { continue }
                        let destination = y * canvas.width + x
                        guard let f = foreground.seed(at: index), let b = background.seed(at: index) else {
                            band?.data[destination] = 255
                            continue
                        }
                        let line = ColorLine(foreground: image.color(f), background: image.color(b))
                        if refinement.smartRadius,
                           steps > max(1, radius / 4) * 3,
                           let edge = distance.seed(at: index),
                           !labels.hasSoftTransition(near: edge, in: image, line: line) {
                            continue
                        }
                        band?.data[destination] = 255
                        if image.isVisible(index), let alpha = line.coverage(image.color(index)) {
                            let byte = coverageByte(alpha)
                            if mask.data[destination] != byte { mask.data[destination] = byte }
                        }
                    }
                }
            }
        }
        try Task.checkCancellation()
        return (refine(Selection(mask: mask, nonZeroWithin: update), refinement), band)
    }

    /// Replaces only the color of partially covered pixels on a raster copy. Color interpolation
    /// occurs in each layer's own codes or float channels, keeping source alpha unmodified.
    public static func decontaminate(_ layer: inout Layer, selection: Selection, refinement: SelectionRefinement,
                                     amount: Double) throws {
        guard amount.isFinite, amount > 0, let bounds = selection.bounds else { return }
        guard layer.kind == .pixels else { throw SelectionEdgeError.unsupportedColorOutput }
        let strength = Float(min(amount, 1))
        if let source = layer.raster {
            try layer.withPixels { raster in
                try colorTiles(selection, refinement: refinement, bounds: bounds, offset: raster.offset) { coord, labels, seeds, tile in
                    let visible = raster.surface.tiles[coord] != nil
                    guard visible else { return }
                    let format = source.surface.format
                    let origin = TiledSurface.tileRect(coord).offset(by: source.offset).origin
                    _ = raster.surface.editTileBytes(at: coord) { bytes in
                        var changed = false
                        for y in tile.minY..<tile.maxY {
                            for x in tile.minX..<tile.maxX {
                                let i = labels.index(x, y)
                                guard labels[i] > 0, labels[i] < 255, let seed = seeds.seed(at: i) else { continue }
                                let p = labels.point(seed)
                                let index = (y - origin.y) * Tile.size + x - origin.x
                                if format == .rgba16u {
                                    let words = bytes.assumingMemoryBound(to: SIMD4<UInt16>.self)
                                    let old = words[index]
                                    guard old.w > 0, let foreground = source.exact16Pixel(at: p), foreground.w > 0 else { continue }
                                    let next = mixCodes(old, foreground, strength: strength)
                                    if next != old { words[index] = next; changed = true }
                                } else if format == .rgba8 {
                                    let pixels = bytes.assumingMemoryBound(to: SIMD4<UInt8>.self)
                                    let old = pixels[index]
                                    let anchor = source.pixel(atDocument: p)
                                    guard old.w > 0, anchor.w > 0 else { continue }
                                    let foreground = SIMD4<UInt16>((simd_clamp(anchor / anchor.w, .zero, SIMD4(repeating: 1)) * 255).rounded(.toNearestOrAwayFromZero))
                                    let next = SIMD4<UInt8>(clamping: mixCodes(SIMD4<UInt16>(clamping: old), foreground, strength: strength))
                                    if next != old { pixels[index] = next; changed = true }
                                } else {
                                    let old = PixelConversion.read(bytes, at: index, format: format)
                                    let foreground = source.pixel(atDocument: p)
                                    guard old.w > 0, foreground.w > 0 else { continue }
                                    var next = old + (foreground * (old.w / foreground.w) - old) * strength
                                    next.w = old.w
                                    if next != old {
                                        PixelConversion.write(next, to: bytes, at: index, format: format)
                                        changed = true
                                    }
                                }
                            }
                        }
                        return changed
                    }
                }
            }
        } else if let source = layer.inkRaster {
            try layer.withInks { raster in
                try colorTiles(selection, refinement: refinement, bounds: bounds, offset: raster.offset) { coord, labels, seeds, tile in
                    guard raster.tiles[coord] != nil else { return }
                    raster.edit(tile) { p, old in
                        let i = labels.index(p.x, p.y)
                        guard old.alpha > 0, labels[i] > 0, labels[i] < 255,
                              let seed = seeds.seed(at: i) else { return old }
                        let foreground = source.sample(at: labels.point(seed))
                        guard foreground.alpha > 0 else { return old }
                        return CMYKSample(ink: interpolate(old.ink, foreground.ink, strength: strength), alpha: old.alpha)
                    }
                }
            }
        } else {
            throw SelectionEdgeError.unsupportedColorOutput
        }
    }

    /// Applies the color replacement to the downsampled analysis image for the dialog.
    public static func decontaminatedPreview(_ image: CGImage, region: IntRect, selection: Selection,
                                             refinement: SelectionRefinement, amount: Double) throws -> CGImage {
        let canvas = selection.mask.bounds
        if !(amount > 0), region == canvas, image.width == canvas.width, image.height == canvas.height { return image }
        var pixels = try EdgeGuidePixels(image, region: region, target: canvas)
        guard amount.isFinite, amount > 0, let bounds = selection.bounds else { return try pixels.makeImage() }
        let original = pixels
        try colorTiles(selection, refinement: refinement, bounds: bounds, offset: .zero) { _, labels, seeds, tile in
            for y in tile.minY..<tile.maxY {
                for x in tile.minX..<tile.maxX {
                    let i = labels.index(x, y)
                    guard labels[i] > 0, labels[i] < 255, let seed = seeds.seed(at: i) else { continue }
                    let p = labels.point(seed), anchor = p.y * canvas.width + p.x
                    let index = y * canvas.width + x
                    guard original.isVisible(index), original.isVisible(anchor) else { continue }
                    let color = original.color(index)
                    pixels.setColor(color + (original.color(anchor) - color) * Float(min(amount, 1)), at: index)
                }
            }
        }
        return try pixels.makeImage()
    }

    /// Applies the matte directly to a native raster copy, with no canvas-sized pixel buffer.
    public static func copyRefinedRaster(_ source: RasterContent, selection: Selection) throws -> RasterContent? {
        guard let bounds = selection.bounds else { return nil }
        let format = source.surface.format
        var result = RasterContent(format: format, at: source.offset)
        for (coord, input) in source.surface.tiles {
            try Task.checkCancellation()
            let tile = TiledSurface.tileRect(coord).offset(by: source.offset)
            let hit = tile.intersection(bounds)
            guard !hit.isEmpty, format == .rgba16u || !input.isFullyTransparent else { continue }
            if hit == tile, labelsAreFull(selection.mask, in: hit) {
                result.surface.setTile(input, at: coord)
                continue
            }
            _ = result.surface.editTileBytes(at: coord) { destination in
                input.withUnsafeBytes { sourceBytes in
                    guard let sourceAddress = sourceBytes.baseAddress else { return false }
                    var written = false
                    for y in hit.minY..<hit.maxY {
                        for x in hit.minX..<hit.maxX {
                            let coverage = selection.mask[x, y]
                            guard coverage > 0 else { continue }
                            let index = (y - tile.y) * Tile.size + x - tile.x
                            if coverage == 255 {
                                let offset = index * format.bytesPerPixel
                                destination.advanced(by: offset).copyMemory(from: sourceAddress.advanced(by: offset),
                                                                            byteCount: format.bytesPerPixel)
                            } else {
                                switch format {
                                case .rgba8:
                                    var value = sourceAddress.load(fromByteOffset: index * 4, as: SIMD4<UInt8>.self)
                                    value.w = UInt8(weightedAlpha(UInt16(value.w), coverage))
                                    destination.assumingMemoryBound(to: SIMD4<UInt8>.self)[index] = value.w == 0 ? .zero : value
                                case .rgba16u:
                                    var value = sourceAddress.load(fromByteOffset: index * 8, as: SIMD4<UInt16>.self)
                                    value.w = weightedAlpha(value.w, coverage)
                                    destination.assumingMemoryBound(to: SIMD4<UInt16>.self)[index] = value
                                case .rgba16f, .rgba32f:
                                    let value = PixelConversion.read(sourceAddress, at: index, format: format)
                                    PixelConversion.write(value * (Float(coverage) / 255), to: destination, at: index, format: format)
                                }
                            }
                            written = true
                        }
                    }
                    return written
                }
            }
        }
        result.surface.prune()
        return result
    }

    private static func labelsAreFull(_ mask: GrayBuffer, in tile: IntRect) -> Bool {
        (tile.minY..<tile.maxY).allSatisfy { y in
            let start = y * mask.width + tile.x
            return mask.data[start..<(start + tile.width)].allSatisfy { $0 == 255 }
        }
    }

    private static func weightedAlpha(_ alpha: UInt16, _ coverage: UInt8) -> UInt16 {
        UInt16((UInt32(alpha) * UInt32(coverage) + 127) / 255)
    }

    private static func forEachEdgeTile(in rect: IntRect, _ body: (IntRect) throws -> Void) rethrows {
        let side = 512
        for y in stride(from: rect.minY, to: rect.maxY, by: side) {
            for x in stride(from: rect.minX, to: rect.maxX, by: side) {
                try body(IntRect(x: x, y: y, width: min(side, rect.maxX - x), height: min(side, rect.maxY - y)))
            }
        }
    }

    private static func colorTiles(_ selection: Selection, refinement: SelectionRefinement, bounds: IntRect, offset: IntPoint,
                                   edit: (TileCoord, EdgeLabels, EdgeDistances, IntRect) -> Void) throws {
        let feather = refinement.feather.isFinite ? clamp(refinement.feather, 0, 250) : 0
        let radius = max(4, refinement.edgeRadius * 2, Int(ceil(feather * 3)))
        for coord in TiledSurface.tileCoords(covering: bounds.offsetBy(dx: -offset.x, dy: -offset.y)) {
            try Task.checkCancellation()
            let tile = TiledSurface.tileRect(coord).offset(by: offset).intersection(bounds)
            guard !tile.isEmpty,
                  (tile.minY..<tile.maxY).contains(where: { y in
                      let start = y * selection.size.width + tile.minX
                      return selection.mask.data[start..<(start + tile.width)].contains { $0 > 0 && $0 < 255 }
                  }) else { continue }
            let labels = EdgeLabels(selection.mask, region: tile.insetBy(dx: -radius, dy: -radius).intersection(selection.mask.bounds))
            let seeds = try labels.nearest { labels[$0] == 255 }
            edit(coord, labels, seeds, tile)
        }
    }
}

private func interpolate(_ a: SIMD4<UInt16>, _ b: SIMD4<UInt16>, strength: Float) -> SIMD4<UInt16> {
    let start = SIMD4<Float>(a)
    return SIMD4<UInt16>((start + (SIMD4<Float>(b) - start) * strength).rounded(.toNearestOrAwayFromZero))
}

private func mixCodes(_ a: SIMD4<UInt16>, _ b: SIMD4<UInt16>, strength: Float) -> SIMD4<UInt16> {
    var result = interpolate(a, b, strength: strength)
    result.w = a.w
    return result
}

private struct ColorLine {
    let background: SIMD3<Float>
    let axis: SIMD3<Float>
    let energy: Float

    init(foreground: SIMD3<Float>, background: SIMD3<Float>) {
        self.background = background
        axis = foreground - background
        energy = simd_length_squared(axis)
    }

    // With one foreground F and one background B, the least-squares answer to C = αF + (1−α)B
    // is the projection of C onto the line between them.
    func coverage(_ color: SIMD3<Float>) -> Float? {
        guard energy > 0.001 else { return nil }
        let delta = color - background
        let alpha = clamp(simd_dot(delta, axis) / energy, 0, 1)
        // A poor fit usually indicates another surface or a change in the old background.
        guard simd_length_squared(delta - alpha * axis) < max(0.0025, energy * 0.08) else { return nil }
        // Small endpoint excursions are commonly texture or quantization noise.
        if alpha <= 0.025 { return 0 }
        if alpha >= 0.975 { return 1 }
        return alpha
    }
}

private struct EdgeLabels {
    let region: IntRect
    private let samples: [UInt8]
    let hasBoundary: Bool

    init(_ mask: GrayBuffer, region: IntRect) {
        self.region = region
        var samples = [UInt8]()
        samples.reserveCapacity(region.area)
        for y in region.minY..<region.maxY {
            let start = y * mask.width + region.minX
            samples.append(contentsOf: mask.data[start..<(start + region.width)])
        }
        self.samples = samples
        let first = samples[0]
        hasBoundary = (first > 0 && first < 255) || samples.contains { $0 != first }
    }

    subscript(_ index: Int) -> UInt8 { samples[index] }
    func index(_ x: Int, _ y: Int) -> Int { (y - region.y) * region.width + x - region.x }
    func point(_ index: Int) -> IntPoint {
        IntPoint(x: region.x + index % region.width, y: region.y + index / region.width)
    }
    func indices(in tile: IntRect) -> some Sequence<Int> {
        (tile.minY..<tile.maxY).lazy.flatMap { y in self.index(tile.minX, y)..<(self.index(tile.minX, y) + tile.width) }
    }
    func hasSoftTransition(near index: Int, in image: EdgeGuidePixels, line: ColorLine) -> Bool {
        let p = point(index)
        for y in max(p.y - 1, region.minY)...min(p.y + 1, region.maxY - 1) {
            for x in max(p.x - 1, region.minX)...min(p.x + 1, region.maxX - 1) {
                let i = self.index(x, y)
                if image.isVisible(i), let alpha = line.coverage(image.color(i)), alpha > 0.08, alpha < 0.92 {
                    return true
                }
            }
        }
        return false
    }

    func isBoundary(_ i: Int) -> Bool {
        let value = samples[i], width = region.width
        if value != 0 && value != 255 { return true }
        let x = i % width
        return (x > 0 && samples[i - 1] != value)
            || (x + 1 < width && samples[i + 1] != value)
            || (i >= width && samples[i - width] != value)
            || (i + width < samples.count && samples[i + width] != value)
    }

    func nearest(_ isSeed: (Int) -> Bool) throws -> EdgeDistances {
        try EdgeDistances(size: region.size, isSeed: isSeed)
    }
}

/// Two chamfer sweeps propagate the nearest seed. The upper word is distance in
/// thirds of a pixel and the lower word is a stable tie-breaker and local index.
private struct EdgeDistances {
    private let values: [UInt64]
    private static let infinity = UInt64(1) << 62
    private static let straight = UInt64(3) << 32
    private static let diagonal = UInt64(4) << 32

    init(size: IntSize, isSeed: (Int) -> Bool) throws {
        let width = size.width
        var values = [UInt64](repeating: Self.infinity, count: size.area)
        try values.withUnsafeMutableBufferPointer { result in
            for y in 0..<size.height {
                try Task.checkCancellation()
                for x in 0..<width {
                    let i = y * width + x
                    if isSeed(i) { result[i] = UInt64(i); continue }
                    var best = x > 0 ? result[i - 1] + Self.straight : Self.infinity
                    if y > 0 {
                        let up = i - width
                        best = min(best, result[up] + Self.straight)
                        if x > 0 { best = min(best, result[up - 1] + Self.diagonal) }
                        if x + 1 < width { best = min(best, result[up + 1] + Self.diagonal) }
                    }
                    result[i] = min(best, Self.infinity)
                }
            }
            for y in (0..<size.height).reversed() {
                try Task.checkCancellation()
                for x in (0..<width).reversed() {
                    let i = y * width + x
                    var best = result[i]
                    if best < Self.straight { continue }
                    if x + 1 < width { best = min(best, result[i + 1] + Self.straight) }
                    if y + 1 < size.height {
                        let down = i + width
                        best = min(best, result[down] + Self.straight)
                        if x > 0 { best = min(best, result[down - 1] + Self.diagonal) }
                        if x + 1 < width { best = min(best, result[down + 1] + Self.diagonal) }
                    }
                    result[i] = best
                }
            }
        }
        self.values = values
    }

    func steps(at index: Int) -> Int { Int(values[index] >> 32) }
    func seed(at index: Int) -> Int? {
        values[index] < Self.infinity ? Int(UInt32(truncatingIfNeeded: values[index])) : nil
    }
}

/// The guide in linear light, where covered colors mix in a straight line. Sixteen bits keep the dark end, which
/// eight linear bits would reduce to a few steps.
private struct EdgeGuidePixels {
    private let size: IntSize
    private var values: [SIMD4<UInt16>]
    private static let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue

    init(_ image: CGImage, region: IntRect, target: IntRect) throws {
        size = target.size
        let width = target.width, height = target.height
        let space = CGColorSpace(name: CGColorSpace.linearSRGB)!
        var values = [SIMD4<UInt16>](repeating: .zero, count: target.area)
        let drawn = values.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 16, bytesPerRow: width * 8, space: space,
                                          bitmapInfo: Self.bitmapInfo) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: region.x - target.x, y: target.maxY - region.maxY,
                                           width: region.width, height: region.height))
            return true
        }
        guard drawn else { throw SelectionEdgeError.unreadableGuide }
        self.values = values
    }

    func isVisible(_ index: Int) -> Bool { values[index].w > 0 }
    func color(_ index: Int) -> SIMD3<Float> {
        let pixel = values[index]
        return SIMD3<Float>(Float(pixel.x), Float(pixel.y), Float(pixel.z)) / Float(max(1, pixel.w))
    }
    mutating func setColor(_ color: SIMD3<Float>, at index: Int) {
        let alpha = values[index].w
        let rgb = SIMD3<UInt16>(simd_clamp(color * Float(alpha), .zero, SIMD3(repeating: 65_535)).rounded(.toNearestOrAwayFromZero))
        values[index] = SIMD4(rgb.x, rgb.y, rgb.z, alpha)
    }
    func makeImage() throws -> CGImage {
        let data = values.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: size.width, height: size.height, bitsPerComponent: 16, bitsPerPixel: 64,
                                  bytesPerRow: size.width * 8, space: CGColorSpace(name: CGColorSpace.linearSRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw SelectionEdgeError.unreadableGuide }
        return image
    }
}
