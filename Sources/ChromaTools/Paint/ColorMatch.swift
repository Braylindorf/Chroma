import ChromaCore

/// Max-channel distance with optional soft coverage just beyond the tolerance boundary.
struct ColorMatch {
    let tolerance: Float
    let antialias: Bool

    @inline(__always)
    func weight(distance: Float) -> Float {
        if distance <= tolerance { return 1 }
        guard antialias else { return 0 }
        let feather = max(4 / Float(255), tolerance / 4)
        return clamp(1 - (distance - tolerance) / feather, 0, 1)
    }

    /// `max` with four arguments allocates an array, which costs more than the comparison in a flood.
    @inline(__always)
    static func distance(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float {
        let d = a - b
        return max(max(max(abs(d.x), abs(d.y)), abs(d.z)), abs(d.w))
    }

    @inline(__always)
    static func straightRGB(_ pixel: SIMD4<Float>) -> SIMD4<Float> {
        guard pixel.w > 0 else { return .zero }
        return SIMD4(pixel.x / pixel.w, pixel.y / pixel.w, pixel.z / pixel.w, 1)
    }

    /// Exact associated numerators with a common denominator of 65535 squared.
    @inline(__always)
    static func associatedCodes(_ words: SIMD4<UInt16>) -> SIMD4<UInt32> {
        let alpha = UInt32(words.w)
        return SIMD4(UInt32(words.x), UInt32(words.y), UInt32(words.z), 65535) &* alpha
    }

    @inline(__always)
    static func distance(_ a: SIMD4<UInt32>, _ b: SIMD4<UInt32>) -> Float {
        let d = SIMD4<Int64>(clamping: a) &- SIMD4<Int64>(clamping: b)
        return Float(Double(max(max(max(abs(d.x), abs(d.y)), abs(d.z)), abs(d.w))) / 4_294_836_225)
    }
}

extension PaintImage {
    @inline(__always)
    func matchingWords(_ x: Int, _ y: Int) -> SIMD4<UInt16>? {
        let point = IntPoint(x: x, y: y)
        switch self {
        case .raster(let raster): return raster.exact16Pixel(at: point)
        case .mask(let mask) where mask.is16Bit:
            let coverage = mask.code(atDocument: point)
            return SIMD4(coverage, coverage, coverage, .max)
        default: return nil
        }
    }

    func matchingStraightRGB(_ x: Int, _ y: Int) -> SIMD4<Float> {
        if let words = matchingWords(x, y) {
            guard words.w > 0 else { return .zero }
            return SIMD4(Float(words.x) / 65535, Float(words.y) / 65535, Float(words.z) / 65535, 1)
        }
        return ColorMatch.straightRGB(pixel(x, y))
    }

    /// For one worker at a time. The closure remembers the last tile it read.
    func matchingDistance(from seed: IntPoint) -> (Int, Int) -> Float {
        if case .raster(let raster) = self {
            let tiles = PaintTileReader(raster)
            if raster.surface.format == .rgba16u {
                let reference = ColorMatch.associatedCodes(tiles.words(seed.x, seed.y))
                return { x, y in ColorMatch.distance(ColorMatch.associatedCodes(tiles.words(x, y)), reference) }
            }
            let reference = tiles.pixel(seed.x, seed.y)
            return { x, y in ColorMatch.distance(tiles.pixel(x, y), reference) }
        }
        // Choosing the kind of image again for every pixel takes longer than reading the pixel.
        if case .composite(let composite) = self {
            let reference = composite.pixel(seed.x, seed.y)
            return { x, y in ColorMatch.distance(composite.pixel(x, y), reference) }
        }
        if let words = matchingWords(seed.x, seed.y) {
            let reference = ColorMatch.associatedCodes(words)
            return { x, y in
                ColorMatch.distance(ColorMatch.associatedCodes(matchingWords(x, y) ?? .zero), reference)
            }
        }
        let reference = pixel(seed.x, seed.y)
        return { x, y in ColorMatch.distance(pixel(x, y), reference) }
    }
}

/// Reads single pixels of an unchanging raster in document coordinates. A flood stays in one tile for many pixels,
/// so this looks up the tile only when it changes. Not for concurrent use.
final class PaintTileReader {
    private let tiles: [TileCoord: Tile]
    private let format: PixelFormat
    private let offsetX: Int, offsetY: Int
    /// Origin of the current tile in the surface, and its samples unless the tile is missing. `tiles` keeps them alive.
    private var originX = 0, originY = 0
    private var samples: UnsafeRawPointer?

    init(_ raster: RasterContent) {
        tiles = raster.surface.tiles
        format = raster.surface.format
        offsetX = raster.offset.x
        offsetY = raster.offset.y
        samples = tiles[TileCoord(x: 0, y: 0)].map { UnsafeRawPointer($0.storage.baseAddress) }
    }

    @inline(__always)
    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        let index = locate(x, y)
        guard let samples else { return .zero }
        return PixelConversion.read(samples, at: index, format: format)
    }

    /// Exact codes of an `rgba16u` raster.
    @inline(__always)
    func words(_ x: Int, _ y: Int) -> SIMD4<UInt16> {
        let index = locate(x, y)
        return samples?.load(fromByteOffset: index * 8, as: SIMD4<UInt16>.self) ?? .zero
    }

    @inline(__always)
    private func locate(_ x: Int, _ y: Int) -> Int {
        var column = x - offsetX - originX, row = y - offsetY - originY
        if column < 0 || row < 0 || column >= Tile.size || row >= Tile.size {
            load(x - offsetX, y - offsetY)
            column = x - offsetX - originX
            row = y - offsetY - originY
        }
        return row * Tile.size + column
    }

    @inline(never)
    private func load(_ x: Int, _ y: Int) {
        let coord = TileCoord(x: floorDiv(x, Tile.size), y: floorDiv(y, Tile.size))
        originX = coord.x * Tile.size
        originY = coord.y * Tile.size
        samples = tiles[coord].map { UnsafeRawPointer($0.storage.baseAddress) }
    }
}
