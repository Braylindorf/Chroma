import ChromaCore
import Foundation
import simd

/// A bounded output tile can sample anywhere in the immutable native raster. Only the
/// four words needed for a bilinear tap are gathered, with no dense source rectangle.
struct Exact16FilterSource {
    private var tiles: FilterRasterTiles?
    private let maskWords: UnsafeBufferPointer<UInt16>?
    private let maskBounds: IntRect
    private let maskOutside: UInt16
    let domain: IntRect

    init(raster: RasterContent, domain: IntRect) {
        tiles = FilterRasterTiles(raster)
        maskWords = nil
        maskBounds = .zero
        maskOutside = 0
        self.domain = domain
    }

    init(mask: LayerMask, words: UnsafeBufferPointer<UInt16>, domain: IntRect) {
        tiles = nil
        maskWords = words
        maskBounds = mask.bounds.offset(by: mask.origin)
        maskOutside = UInt16(mask.defaultValue) * 257
        self.domain = domain
    }

    @inline(__always)
    mutating func words(_ x: Int, _ y: Int) -> SIMD4<UInt16> {
        let x = clamp(x, domain.minX, domain.maxX - 1)
        let y = clamp(y, domain.minY, domain.maxY - 1)
        if let maskWords {
            let u = x - maskBounds.x, v = y - maskBounds.y
            let code = u >= 0 && v >= 0 && u < maskBounds.width && v < maskBounds.height
                ? maskWords[v * maskBounds.width + u] : maskOutside
            return SIMD4(code, code, code, .max)
        }
        return tiles?.word(x, y) ?? .zero
    }

    @inline(__always)
    mutating func sample(_ p: SIMD2<Double>) -> SIMD4<Float> {
        // Texture coordinates refer to pixel centers at (x+0.5, y+0.5).
        let x = clamp(p.x - 0.5, Double(domain.minX), Double(domain.maxX - 1))
        let y = clamp(p.y - 0.5, Double(domain.minY), Double(domain.maxY - 1))
        let ix = Int(floor(x)), iy = Int(floor(y))
        let fx = Float(x - Double(ix)), fy = Float(y - Double(iy))
        let a = PixelConversion.unpackRGBA16(words(ix, iy))
        let b = PixelConversion.unpackRGBA16(words(ix + 1, iy))
        let c = PixelConversion.unpackRGBA16(words(ix, iy + 1))
        let d = PixelConversion.unpackRGBA16(words(ix + 1, iy + 1))
        let top = a + (b - a) * fx
        let bottom = c + (d - c) * fx
        return top + (bottom - top) * fy
    }
}

struct GatheredFilter: Sendable {
    enum Effect: Sendable {
        case radial(center: SIMD2<Double>, taps: [Rotation])
        case twirl(angle: Double)
        case pinch(amount: Double)
        case spherize(amount: Double)
        case halftone(radius: Double)
        case displacement(wavelength: Double, amplitude: Double, bothAxes: Bool)
    }

    struct Rotation: Sendable {
        let c: Double
        let s: Double

        init(_ angle: Double) { c = cos(angle); s = sin(angle) }
        init(scale: Double) { c = scale; s = 0 }

        func apply(_ p: SIMD2<Double>) -> SIMD2<Double> {
            SIMD2(p.x * c - p.y * s, p.x * s + p.y * c)
        }

        func inverse(_ p: SIMD2<Double>) -> SIMD2<Double> {
            SIMD2(p.x * c + p.y * s, p.y * c - p.x * s)
        }
    }

    private static let screenAngles = [108.0, 162.0, 90.0].map { Rotation($0 * .pi / 180) }
    let effect: Effect
    let halfSize: SIMD2<Double>

    init?(_ filter: Filter, canvas: IntSize) {
        halfSize = SIMD2(Double(canvas.width), Double(canvas.height)) * 0.5
        switch filter {
        case .radialBlur(let amount, let zoom, let center):
            guard amount.isFinite, amount != 0, Float(center.x).isFinite, Float(center.y).isFinite else { return nil }
            let amount = Double(clamp(amount, -100, 100)) / 100
            let c = SIMD2(Double(center.x), Double(center.y)) * halfSize * 2
            guard c.x.isFinite, c.y.isFinite else { return nil }
            let count = Int(ceil(abs(amount) * 48)) + 8
            let taps = (0..<count).map { i in
                let t = (Double(i) + 0.5) / Double(count)
                return zoom ? Rotation(scale: 1 - amount * t * 0.75) : Rotation(amount * (t - 0.5) * .pi)
            }
            effect = .radial(center: c, taps: taps)
        case .twirl(let angle):
            guard angle.isFinite, angle != 0 else { return nil }
            effect = .twirl(angle: -Double(angle) * .pi / 180)
        case .pinch(let amount):
            guard amount.isFinite, amount != 0 else { return nil }
            effect = .pinch(amount: Double(clamp(amount, -100, 100)) / 100)
        case .spherize(let amount):
            guard amount.isFinite, amount != 0 else { return nil }
            effect = .spherize(amount: Double(clamp(amount, -100, 100)) / 100)
        case .ripple(let amount, let size):
            guard amount.isFinite, size.isFinite else { return nil }
            effect = .displacement(wavelength: Double(clamp(size, 1, 3)) * 8,
                                   amplitude: Double(amount) * 0.03, bothAxes: true)
        case .wave(let wavelength, let amplitude):
            guard wavelength.isFinite, amplitude.isFinite else { return nil }
            effect = .displacement(wavelength: max(Double(wavelength), 1),
                                   amplitude: Double(amplitude), bothAxes: false)
        case .colorHalftone(let radius):
            guard radius > 0 else { return nil }
            effect = .halftone(radius: Double(max(1, radius)))
        default:
            return nil
        }
    }

    @inline(__always)
    func pixel(_ p: SIMD2<Double>, _ original: SIMD4<Float>, in source: inout Exact16FilterSource) -> SIMD4<Float> {
        pixel(p, original, sample: { source.sample($0) })
    }

    @inline(__always)
    func pixel(_ p: SIMD2<Double>, _ original: SIMD4<Float>,
               sample: (SIMD2<Double>) -> SIMD4<Float>) -> SIMD4<Float> {
        switch effect {
        case .displacement(let wavelength, let amplitude, let bothAxes):
            func shift(_ position: Double) -> Double {
                sin(position.truncatingRemainder(dividingBy: wavelength) * (2 * .pi / wavelength)) * amplitude
            }
            return sample(p + SIMD2(bothAxes ? shift(p.y) : 0, shift(p.x)))
        case .radial(let center, let taps):
            var sum = SIMD4<Double>.zero
            let delta = p - center
            for tap in taps { sum += SIMD4<Double>(sample(center + tap.apply(delta))) }
            return SIMD4<Float>(sum / Double(taps.count))
        case .halftone(let radius):
            guard original.w > 0 else { return original }
            var output = original
            for channel in 0..<3 {
                let rotation = Self.screenAngles[channel]
                let point = rotation.apply(p)
                let size = radius * 2
                let cell = (SIMD2(floor(point.x / size), floor(point.y / size)) + 0.5) * size
                let center = sample(rotation.inverse(cell))
                let ink = clamp(Double(center.w - center[channel]), 0, 1)
                let r = radius * sqrt(ink)
                let dot = 1 - smoothStep(max(0, r - 0.5), r + 0.5, simd_length(point - cell))
                let blend = smoothStep(0.7, 1, ink)
                output[channel] = Float((1 - (dot * min(1, r * 2) * (1 - blend) + blend)) * Double(original.w))
            }
            return output
        case .twirl, .pinch, .spherize:
            var n = (p - halfSize) / halfSize
            let r = simd_length(n)
            guard r > 0, r < 1 else { return original }
            switch effect {
            case .twirl(let angle):
                n = Rotation(angle * (1 - r) * (1 - r)).apply(n)
            case .pinch(let amount):
                n *= pow(r, -0.65 * amount)
            case .spherize(let amount):
                let mapped = amount > 0 ? asin(r) * (2 / .pi) : sin(r * .pi / 2)
                n *= (r + (mapped - r) * abs(amount)) / r
            default:
                break
            }
            return sample(halfSize + n * halfSize)
        }
    }

    private func smoothStep(_ low: Double, _ high: Double, _ x: Double) -> Double {
        let t = clamp((x - low) / (high - low), 0, 1)
        return t * t * (3 - 2 * t)
    }
}
