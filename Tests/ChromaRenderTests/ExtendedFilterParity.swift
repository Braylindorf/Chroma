import ChromaCore
import Foundation
import Testing
import simd
@testable import ChromaRender

extension ExtendedFilterTests {
    static let filters: [Filter] = [
        .gaussianBlur(radius: 1.25), .boxBlur(radius: 2), .motionBlur(angle: 25, distance: 7),
        .radialBlur(amount: 47, zoom: true, center: CGPoint(x: 0.1, y: 0.7)),
        .radialBlur(amount: 37, zoom: false, center: CGPoint(x: 0.35, y: 0.55)),
        .surfaceBlur(radius: 3, threshold: 90), .unsharpMask(amount: 160, radius: 1.25, threshold: 0),
        .highPass(radius: 1.25), .addNoise(amount: 43, gaussian: false, monochromatic: true, seed: 42),
        .median(radius: 2), .offset(dx: 11, dy: -2, wrap: true),
        .twirl(angle: 110), .pinch(amount: 70), .spherize(amount: 65),
        .ripple(amount: 100, size: 2), .wave(wavelength: 17, amplitude: 6),
        .sharpen, .reduceNoise(strength: 6, preserveDetails: 35), .mosaic(cellSize: 4),
        .vignette(amount: -60, midpoint: 15, feather: 45), .minimum(radius: 2), .maximum(radius: 2)
    ]

    @Test(arguments: filters)
    func float32MatchesScalarReference(_ filter: Filter) throws {
        let size = IntSize(width: 23, height: 21)
        let rect = IntRect(size: size)
        let pixels = (0..<size.area).map { i -> SIMD4<Float> in
            let x = i % size.width, y = i / size.width
            let a = Float((x + y) % 4 + 4) / 8
            return SIMD4((2.234567 + Float((x + y * 3) % 11) / 20) * a,
                         (-0.834563 - Float((x * 3 + y) % 7) / 30) * a,
                         (0.127327 + Float((x * 2 + y) % 9) / 100) * a, a)
        }
        var raster = RasterContent(format: .rgba32f)
        raster.writeFloatPixels(pixels, in: rect, selection: nil)
        try FilterEngine().apply(filter, to: &raster, canvas: size, selection: nil)
        let reference = ScalarFilterReference(size: size, pixels: pixels)
        let result = raster.readFloatPixels(in: rect)
        for point in [IntPoint(x: 1, y: 2), IntPoint(x: 7, y: 5), IntPoint(x: 14, y: 9)] {
            let expected = reference.pixel(filter, at: point)
            let actual = SIMD4<Double>(result[point.y * size.width + point.x])
            #expect(simd_reduce_max(simd_abs(actual - expected)) < 0.000009,
                    "\(filter.kind) at \(point) expected \(expected), got \(actual)")
        }
    }

    @Test func nonFiniteSamplesDoNotReachTheirNeighbors() throws {
        let size = IntSize(width: 3, height: 1)
        let rect = IntRect(size: size)
        var raster = RasterContent(format: .rgba32f)
        raster.writeFloatPixels([SIMD4(3, -1, 0.125, 1), SIMD4(.nan, .infinity, 0.25, 1), SIMD4(3, -1, 0.125, 1)],
                                in: rect, selection: nil)
        var mask = GrayBuffer(size: size, value: 127)
        mask[2, 0] = 255
        try FilterEngine().apply(.boxBlur(radius: 1), to: &raster, canvas: size, selection: Selection(mask: mask))
        let result = raster.readFloatPixels(in: rect)
        #expect(result.allSatisfy { pixel in (0..<4).allSatisfy { pixel[$0].isFinite } })
        #expect(abs(result[2].x - 2) < 0.000001)
        #expect(abs(result[2].y + 2 / 3) < 0.000001)
    }

    @Test(arguments: [false, true])
    func twoDimensionalMaskTilesBlendFromTheSameBaseline(_ word: Bool) throws {
        let size = IntSize(width: 137, height: 123)
        var baseline = LayerMask(size: size, fill: 173, origin: IntPoint(x: -3, y: 5))
        var codes = GrayMask16(size: size, value: 0)
        for y in 0..<size.height {
            for x in 0..<size.width {
                baseline.buffer[x, y] = UInt8((x * 3 + y * 5) % 255)
                codes.data[y * size.width + x] = UInt16((x * 123 + y * 357) % 65535)
            }
        }
        if word { baseline.setWordBuffer(codes) }
        var coverage = GrayBuffer(size: size)
        for y in 8..<119 {
            for x in 9..<133 { coverage[x, y] = UInt8((x + y) % 255) }
        }
        let selection = Selection(mask: coverage)
        let whole = FilterEngine(), tiled = FilterEngine(tileLimit: 112)
        let filters: [Filter] = [.gaussianBlur(radius: 13), .wave(wavelength: 18, amplitude: 7),
                                 .offset(dx: 70, dy: -63, wrap: true)]
        for filter in filters {
            var a = baseline, b = baseline
            #expect(try whole.apply(filter, to: &a, canvas: size, selection: selection))
            #expect(try tiled.apply(filter, to: &b, canvas: size, selection: selection))
            #expect(a.origin == b.origin && a.size == b.size)
            let tolerance = word ? 1 : 257
            var difference = 0
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let p = IntPoint(x: x, y: y)
                    difference = max(difference, abs(Int(a.code(atDocument: p)) - Int(b.code(atDocument: p))))
                }
            }
            #expect(difference <= tolerance, "\(filter.kind) max mask code difference \(difference)")
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func forcedTwoDimensionalTilesMatchWholeSource(_ format: PixelFormat) throws {
        let size = IntSize(width: 137, height: 123)
        let rect = IntRect(size: size)
        var source = PixelBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let alpha: Float = 0.5
                let red = Float((x + 2 * y) % 17) / 40
                let green = Float((2 * x + y) % 13) / 40
                source.setPixel(x, y, SIMD4(red, green, 0.125, alpha))
            }
        }
        let baseline = RasterContent(buffer: source, format: format)
        let filters: [Filter] = [
            .gaussianBlur(radius: 13), .unsharpMask(amount: 130, radius: 13, threshold: 0),
            .boxBlur(radius: 7), .median(radius: 2), .mosaic(cellSize: 11),
            .ripple(amount: 90, size: 2), .wave(wavelength: 18, amplitude: 7),
            .twirl(angle: 90), .pinch(amount: -32), .spherize(amount: 57),
            .offset(dx: 70, dy: -63, wrap: true), .offset(dx: -67, dy: 71, wrap: false),
            .radialBlur(amount: 22, zoom: true, center: CGPoint(x: 0.2, y: 0.7)),
            .clouds(foreground: .white, background: .black, seed: 219)
        ]
        let whole = FilterEngine()
        let tiled = FilterEngine(tileLimit: 112)
        for filter in filters {
            var expected = baseline, actual = baseline
            try whole.apply(filter, to: &expected, canvas: size, selection: nil)
            try tiled.apply(filter, to: &actual, canvas: size, selection: nil)
            let coord = TileCoord(x: 0, y: 0)
            let expectedTile = try #require(expected.surface.tiles[coord])
            let actualTile = try #require(actual.surface.tiles[coord])
            switch format {
            case .rgba8:
                let difference = expectedTile.withUnsafeBytes { a in
                    actualTile.withUnsafeBytes { b in
                        zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
                    }
                }
                let gathered = [.twirl, .pinch, .spherize, .radialBlur].contains(filter.kind)
                #expect(difference <= (gathered ? 1 : 0), "\(filter.kind) max byte difference \(difference)")
            case .rgba16u:
                let difference = expectedTile.withUnsafeBytes { a in
                    actualTile.withUnsafeBytes { b in
                        zip(a.bindMemory(to: UInt16.self), b.bindMemory(to: UInt16.self)).reduce(0) {
                            max($0, abs(Int($1.0) - Int($1.1)))
                        }
                    }
                }
                #expect(difference <= 1, "\(filter.kind) max word difference \(difference)")
            default:
                let exp = expected.readFloatPixels(in: rect)
                let got = actual.readFloatPixels(in: rect)
                let difference = zip(exp, got).reduce(Float(0)) { max($0, simd_reduce_max(simd_abs($1.0 - $1.1))) }
                #expect(difference <= 0.00008, "\(filter.kind) max premultiplied difference \(difference)")
            }
        }
    }
}

private struct ScalarFilterReference {
    let size: IntSize
    let pixels: [SIMD4<Float>]

    private func read(_ x: Int, _ y: Int) -> SIMD4<Double> {
        SIMD4<Double>(pixels[clamp(y, 0, size.height - 1) * size.width + clamp(x, 0, size.width - 1)])
    }

    private func interpolate(_ point: SIMD2<Double>) -> SIMD4<Double> {
        let q = point - 0.5
        let x = Int(floor(q.x)), y = Int(floor(q.y))
        let u = q.x - Double(x), v = q.y - Double(y)
        return read(x, y) * ((1 - u) * (1 - v)) + read(x + 1, y) * (u * (1 - v))
            + read(x, y + 1) * ((1 - u) * v) + read(x + 1, y + 1) * (u * v)
    }

    private func rotate(_ p: SIMD2<Double>, by angle: Double) -> SIMD2<Double> {
        SIMD2(p.x * cos(angle) - p.y * sin(angle), p.y * cos(angle) + p.x * sin(angle))
    }

    private func gaussian(_ p: IntPoint, sigma: Double) -> SIMD4<Double> {
        let edge = Int(ceil(sigma * 3))
        var sum = SIMD4<Double>.zero, weight = 0.0
        for y in -edge...edge {
            for x in -edge...edge {
                let w = exp(-Double(x * x + y * y) / (2 * sigma * sigma))
                sum += w * read(p.x + x, p.y + y)
                weight += w
            }
        }
        return sum / weight
    }

    private func bilateral(_ p: IntPoint, radius: Int, threshold: Double, hard: Bool) -> SIMD4<Double> {
        let original = read(p.x, p.y)
        var sum = original, weight = 1.0
        for y in -radius...radius {
            for x in -radius...radius {
                let d2 = Double(x * x + y * y)
                guard d2 > 0, d2 <= Double(radius * radius) else { continue }
                let neighbor = read(p.x + x, p.y + y)
                let delta = simd_abs(neighbor / neighbor.w - original / original.w)
                let diff = max(simd_reduce_max(delta) * min(neighbor.w, original.w), abs(neighbor.w - original.w))
                let range = diff / threshold
                let tone = hard ? max(0, 1 - range) : exp(-0.5 * range * range)
                let w = exp(-2 * d2 / Double(radius * radius)) * tone
                sum += neighbor * w
                weight += w
            }
        }
        return sum / weight
    }

    func pixel(_ filter: Filter, at p: IntPoint) -> SIMD4<Double> {
        let original = read(p.x, p.y)
        let point = SIMD2(Double(p.x) + 0.5, Double(p.y) + 0.5)
        let canvas = SIMD2(Double(size.width), Double(size.height))
        switch filter {
        case .gaussianBlur(let radius):
            return gaussian(p, sigma: Double(radius))
        case .unsharpMask(let amount, let radius, _):
            let low = gaussian(p, sigma: Double(radius))
            return original + (original - low * (original.w / low.w)) * (Double(amount) / 100)
        case .highPass(let radius):
            let low = gaussian(p, sigma: Double(radius))
            let detail = original - low * (original.w / low.w)
            return SIMD4(detail.x + original.w / 2, detail.y + original.w / 2,
                         detail.z + original.w / 2, original.w)
        case .boxBlur(let radius):
            let r = Int(radius)
            var sum = SIMD4<Double>.zero
            for y in -r...r { for x in -r...r { sum += read(p.x + x, p.y + y) } }
            return sum / Double((2 * r + 1) * (2 * r + 1))
        case .surfaceBlur(let radius, let threshold):
            return bilateral(p, radius: Int(radius), threshold: Double(threshold) / 255, hard: true)
        case .reduceNoise(let strength, let preserve):
            let mix = Double(strength) / 10
            let threshold = (0.25 + (0.025 - 0.25) * Double(preserve) / 100) * (0.25 + 0.75 * mix)
            let low = bilateral(p, radius: 4, threshold: threshold, hard: false)
            return original * (1 - mix) + low * (original.w / low.w) * mix
        case .sharpen:
            let average = (read(p.x - 1, p.y) + read(p.x + 1, p.y) + read(p.x, p.y - 1) + read(p.x, p.y + 1)) / 4
            return original + original * average.w - average * original.w
        case .mosaic(let cell):
            let x0 = p.x / cell * cell, y0 = p.y / cell * cell
            let x1 = min(size.width, x0 + cell), y1 = min(size.height, y0 + cell)
            var sum = SIMD4<Double>.zero
            for y in y0..<y1 { for x in x0..<x1 { sum += read(x, y) } }
            return sum / Double((x1 - x0) * (y1 - y0))
        case .minimum(let radius), .maximum(let radius):
            let r = Int(radius)
            var sample = original
            for y in -r...r {
                for x in -r...r {
                    let neighbor = read(p.x + x, p.y + y)
                    sample = filter.kind == .minimum ? simd_min(sample, neighbor) : simd_max(sample, neighbor)
                }
            }
            return sample
        case .vignette(let amount, let midpoint, let feather):
            let distance = simd_length((point / canvas - 0.5) * 2)
            let t = clamp((distance - Double(midpoint) / 100) / (Double(feather) / 100 * 0.9), 0, 1)
            let factor = 1 + t * t * (3 - 2 * t) * Double(amount) / 100
            return SIMD4(original.x * factor, original.y * factor, original.z * factor, original.w)
        case .motionBlur(let angle, let distance):
            let radians = Double(angle) * .pi / 180
            let delta = SIMD2(cos(radians), sin(radians)) * Double(distance)
            let count = Int(ceil(distance)) + 1
            return (0..<count).reduce(.zero) { sum, i in
                sum + interpolate(point + delta * ((Double(i) + 0.5) / Double(count) - 0.5))
            } / Double(count)
        case .radialBlur(let amount, let zoom, let center):
            let a = Double(amount) / 100
            let c = SIMD2(Double(center.x), Double(center.y)) * canvas
            let count = Int(ceil(abs(a) * 48)) + 8
            return (0..<count).reduce(.zero) { sum, i in
                let t = (Double(i) + 0.5) / Double(count)
                let delta = zoom ? (point - c) * (1 - a * t * 0.75) : rotate(point - c, by: a * (t - 0.5) * .pi)
                return sum + interpolate(c + delta)
            } / Double(count)
        case .median(let radius):
            let r = Int(radius)
            var samples = [SIMD4<Double>]()
            for y in -r...r { for x in -r...r { samples.append(read(p.x + x, p.y + y)) } }
            let luma = SIMD4<Double>(0.299, 0.587, 0.114, 0)
            return samples.sorted { simd_dot($0, luma) < simd_dot($1, luma) }[samples.count / 2]
        case .offset(let dx, let dy, _):
            return read((p.x - dx + size.width) % size.width, (p.y - dy + size.height) % size.height)
        case .twirl, .pinch, .spherize:
            let half = canvas / 2
            var n = (point - half) / half
            let r = simd_length(n)
            guard r > 0, r < 1 else { return original }
            switch filter {
            case .twirl(let a): n = rotate(n, by: -Double(a) * .pi / 180 * pow(1 - r, 2))
            case .pinch(let a): n *= pow(r, -0.65 * Double(a) / 100)
            case .spherize(let a): n *= 1 + (asin(r) * 2 / .pi / r - 1) * (Double(a) / 100)
            default: break
            }
            return interpolate(half + n * half)
        case .wave(let wavelength, let amplitude):
            return interpolate(point + SIMD2(0, sin(point.x * 2 * .pi / Double(wavelength)) * Double(amplitude)))
        case .ripple(let amount, let size):
            let phase = 2 * Double.pi / (Double(size) * 8)
            return interpolate(point + SIMD2(sin(point.y * phase), sin(point.x * phase)) * (Double(amount) * 0.03))
        case .addNoise(let amount, _, _, let seed):
            var bits = (UInt32(p.x) &* 0x9e3779b9) ^ (UInt32(p.y) &* 0x85ebca6b) ^ seed
            bits = (bits ^ (bits >> 16)) &* 0x7feb352d
            bits = (bits ^ (bits >> 15)) &* 0x846ca68b
            bits ^= bits >> 16
            let offset = (Double(bits >> 8) / 8388608 - 1) * Double(amount) / 100 * original.w
            return original + SIMD4(offset, offset, offset, 0)
        default:
            preconditionFailure("No reference for \(filter.kind)")
        }
    }
}
