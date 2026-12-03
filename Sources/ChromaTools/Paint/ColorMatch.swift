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

    @inline(__always)
    static func distance(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float {
        let d = a - b
        return max(abs(d.x), abs(d.y), abs(d.z), abs(d.w))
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
        return Float(Double(max(abs(d.x), abs(d.y), abs(d.z), abs(d.w))) / 4_294_836_225)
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

    func matchingDistance(from seed: IntPoint) -> (Int, Int) -> Float {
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
