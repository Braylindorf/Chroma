import Foundation
import simd

/// How a scaled or turned pattern lands on whole document pixels.
///
/// A scale of 50% or less starts from a repeat that is halved until the rest of the scale is above 50%.
/// An upright repeat is then read between its texels from the pixel's top left corner. A turned repeat is resized once,
/// turned a row and then a column at a time, and placed on whole pixels.
/// Aligned 100% repeats, enlarged repeats off the quarter turns and skewed ones keep the smooth sampler.
struct PatternFillGrid {
    enum Method: Equatable {
        case upright
        /// Quarter turns counterclockwise and the rest of the angle in radians, within an eighth of a turn.
        case turned(quarters: Int, rest: Double)
    }

    let method: Method
    /// Times the pattern's repeat is halved, and the scale that is left.
    let halvings: Int
    let scale: Double
    /// Document pixels to the frame the pattern was authored in. Canvas flips and quarter turns only change this.
    let frame: simd_double2x2
    let offset: SIMD2<Double>

    init?(_ fill: PatternFill) {
        guard fill.placement.usesPixelGrid == true, simd_reduce_max(simd_abs(fill.offset)) < 1e8,
              let (frame, authored, degrees) = Self.similarity(fill) else { return nil }
        var halvings = 0, scale = authored
        while scale <= 0.5 + 1e-9 { scale *= 2; halvings += 1 }
        if abs(scale - 1) < 1e-9 { scale = 1 }
        let quarters = (degrees / 90).rounded(.down)
        let rest = degrees - quarters * 90
        let turn = Int(quarters.truncatingRemainder(dividingBy: 4) + 4) % 4
        if rest == 0, turn == 0 {
            guard halvings > 0 || scale != 1 else { return nil }
            method = .upright
        } else {
            guard rest == 0 || scale <= 1 else { return nil }
            method = rest < 45 ? .turned(quarters: turn, rest: rest * .pi / 180)
                : .turned(quarters: (turn + 1) % 4, rest: (rest - 90) * .pi / 180)
        }
        self.halvings = halvings
        self.scale = scale
        self.frame = frame
        // Copies are placed on whole pixels, and so is a repeat that needs no resizing.
        offset = method == .upright && scale != 1 ? fill.offset : fill.offset.rounded(.toNearestOrAwayFromZero)
    }

    /// Splits the placement into whole-pixel flips and turns, one scale and one angle.
    private static func similarity(_ fill: PatternFill) -> (frame: simd_double2x2, scale: Double, degrees: Double)? {
        func snapped(_ degrees: Double) -> Double {
            let quarter = (degrees / 90).rounded() * 90
            return abs(degrees - quarter) < 1e-7 ? quarter : degrees
        }
        let b = fill.placement.basis
        let basis = simd_double2x2(SIMD2(b.x, b.y), SIMD2(b.z, b.w))
        let grow = simd_length(basis.columns.0)
        let unit = basis * (1 / grow)
        let whole = simd_double2x2(unit.columns.0.rounded(.toNearestOrEven), unit.columns.1.rounded(.toNearestOrEven))
        if simd_equal(whole * whole.transpose, matrix_identity_double2x2), simd_almost_equal_elements(unit, whole, 1e-9) {
            return (whole.transpose, fill.scale * grow, snapped(fill.angle.truncatingRemainder(dividingBy: 360)))
        }
        let forward = fill.inverse.inverse
        for frame in [matrix_identity_double2x2, simd_double2x2(diagonal: SIMD2(-1, 1))] {
            let map = frame * forward
            let x = map.columns.0, y = map.columns.1, scale = simd_length(x)
            if simd_length(y - SIMD2(-x.y, x.x)) < 1e-8 * scale {
                return (frame, scale, snapped(atan2(-x.y, x.x) * 180 / .pi))
            }
        }
        return nil
    }
}

/// The pixel buffer a pattern is read from. Renderers cache their copies under it.
package enum PatternFillSource: Hashable, Sendable {
    /// Smoothly reduced levels.
    case pyramid(Int)
    /// The repeat after a number of whole-code halvings.
    case halved(Int)
    /// That repeat resized and turned by quarter turns.
    case turned(halvings: Int, scale: Double, quarters: Int)
    /// Six weights for every column and then every row of an enlarged repeat.
    case taps(scale: Double)
}

/// Places copies of a turned repeat. Every coordinate is an integer, so the CPU and Metal choose the same texels.
package struct PatternFillTurn: Sendable {
    static let one = Double(1 << 32)

    /// Cosine, sine, 1 / cosine and tangent of the remaining angle in units of 2⁻³².
    package let angle: SIMD4<Int64>
    package let quarters: Int32
    /// The size of the turned repeat.
    package let size: SIMD2<Int32>
    /// Where it starts from its own origin.
    package let start: SIMD2<Int32>
    /// Whether texels come from an unresized repeat through `PatternFillSource.taps`.
    package let enlarges: Bool

    init(size: IntSize, quarters: Int, rest: Double, enlarges: Bool) {
        let c = cos(rest), s = sin(rest)
        angle = SIMD4(Int64((c * Self.one).rounded()), Int64((s * Self.one).rounded()),
                      Int64((Self.one / c).rounded()), Int64((s / c * Self.one).rounded()))
        self.quarters = Int32(quarters)
        let size = quarters % 2 == 0 ? size : IntSize(width: size.height, height: size.width)
        self.size = SIMD2(Int32(size.width), Int32(size.height))
        start = SIMD2(quarters >= 2 ? -Int32(size.width) : 0, quarters == 1 || quarters == 2 ? -Int32(size.height) : 0)
        self.enlarges = enlarges
    }

    /// The pixel's place in the copy that owns its top left corner.
    fileprivate func local(_ pixel: SIMD2<Int64>) -> SIMD2<Int64> {
        let c = angle.x, s = angle.y, up = Int64(1) << 32 - 1
        let width = Int64(size.x), height = Int64(size.y)
        /// The origin of the copy that owns a position. Only whole pixels decide it.
        func copy(_ position: Int64, _ length: Int64, _ start: Int32) -> Int64 {
            // A copy that starts before its origin owns its far edge.
            let whole = start < 0 ? (position + up) >> 32 + length - 1 : position >> 32
            let rest = whole % length
            return whole - (rest < 0 ? rest + length : rest)
        }
        let i = copy(pixel.x * c - pixel.y * s, width, start.x)
        let j = copy(pixel.x * s + pixel.y * c, height, start.y)
        return SIMD2(pixel.x - (i * c + j * s + up) >> 32, pixel.y - (j * c - i * s + up) >> 32)
    }

    /// Reads one pixel of the placed copies. `texel` takes a column and a row of the turned repeat.
    func pixel(_ pixel: SIMD2<Int64>, bounded: (SIMD4<Float>) -> SIMD4<Float>, texel: (Int, Int) -> SIMD4<Float>) -> SIMD4<Float> {
        let p = local(pixel)
        func read(_ x: Int64, _ y: Int64) -> SIMD4<Float> {
            texel(Int(clamp(x - Int64(start.x), 0, Int64(size.x) - 1)), Int(clamp(y - Int64(start.y), 0, Int64(size.y) - 1)))
        }
        guard angle.y != 0 else { return read(p.x, p.y) }
        // Positions count 1/128 of a texel.
        let v = ((2 * p.x + 1) * angle.y + 2 * p.y * angle.x) >> 26
        let across = Self.weights(v & 127)
        var result = SIMD4<Float>.zero
        for k in 0..<4 {
            let row = v >> 7 + Int64(k) - 1
            let u = (2 * p.x * angle.z - (2 * row + 1) * angle.w) >> 26
            let along = Self.weights(u & 127), column = u >> 7
            var sum = read(column - 1, row) * along[0]
            for n in 1..<4 { sum += read(column + Int64(n) - 1, row) * along[n] }
            result += bounded(sum) * across[k]
        }
        return bounded(result)
    }

    private static func weights(_ phase: Int64) -> SIMD4<Float> {
        let t = Float(phase) / 128
        let t2 = t * t, t3 = t2 * t
        return SIMD4(-0.75 * t + 1.5 * t2 - 0.75 * t3, 1 - 2.25 * t2 + 1.25 * t3,
                     0.75 * t + 1.5 * t2 - 1.25 * t3, 0.75 * t3 - 0.75 * t2)
    }
}

/// Resizes a repeat a row and then a column at a time, holding its edges.
enum PatternFillResize {
    static func size(_ size: IntSize, scale: Double) -> IntSize {
        IntSize(width: max(1, Int((Double(size.width) * scale).rounded())),
                height: max(1, Int((Double(size.height) * scale).rounded())))
    }

    /// The first texel of each output position and its weights, `span` for every position.
    struct Taps {
        var starts: [Int] = []
        var weights: [Float] = []
        let span: Int
    }

    static func taps(from count: Int, to length: Int, scale: Double) -> Taps {
        // Enlarging is softer and reducing is sharper than an interpolating cubic.
        let lobe = scale > 1 ? 0.625 : 2.6 - 1.6 * scale
        let stretch = scale > 1 ? 1.15 : 1.05 / scale
        func cubic(_ distance: Double) -> Double {
            let x = abs(distance) / stretch
            return x < 1 ? ((2 - lobe) * x - (3 - lobe)) * x * x + 1
                : x < 2 ? -lobe * (((x - 5) * x + 8) * x - 4) : 0
        }
        let before = scale > 1 ? 2 : Int(ceil(2 * stretch))
        var taps = Taps(span: 2 * before + 2)
        for i in 0..<length {
            let center = clamp((Double(i) + 0.5) * Double(count) / Double(length) - 0.5, 0, Double(count - 1))
            let position = (center * 128 + 0.5).rounded(.down) / 128
            let first = Int(position) - before
            let raw = (0..<taps.span).map { cubic(Double(first + $0) - position) }
            let total = raw.reduce(0, +)
            taps.starts.append(first)
            taps.weights += raw.map { Float($0 / total) }
        }
        return taps
    }

    static func resized(_ level: PatternFillLevel, scale: Double, bounds: PatternFillBounds) -> PatternFillLevel {
        guard scale != 1 else { return level }
        let source = level.size, size = size(source, scale: scale)
        let columns = taps(from: source.width, to: size.width, scale: scale)
        let rows = taps(from: source.height, to: size.height, scale: scale)
        let narrow = level.pixels.withUnsafeBufferPointer { pixels in
            nonisolated(unsafe) let pixels = pixels
            return filled(size.width * source.height, rows: source.height) { y, output in
                let row = y * source.width
                columns.weights.withUnsafeBufferPointer { weights in
                    for x in 0..<size.width {
                        var sum = SIMD4<Float>.zero
                        let start = columns.starts[x], first = x * columns.span
                        for n in 0..<columns.span {
                            sum += pixels[row + min(max(start + n, 0), source.width - 1)] * weights[first + n]
                        }
                        output[x] = bounds.apply(sum)
                    }
                }
            }
        }
        return PatternFillLevel(size: size, pixels: narrow.withUnsafeBufferPointer { narrow in
            nonisolated(unsafe) let narrow = narrow
            return filled(size.width * size.height, rows: size.height) { y, output in
                for n in 0..<rows.span {
                    let row = clamp(rows.starts[y] + n, 0, source.height - 1) * size.width, weight = rows.weights[y * rows.span + n]
                    for x in 0..<size.width { output[x] += narrow[row + x] * weight }
                }
                for x in 0..<size.width { output[x] = bounds.apply(output[x]) }
            }
        })
    }

    /// Fills a pixel array with rows drawn in parallel.
    static func filled(_ count: Int, rows: Int,
                       _ draw: @Sendable (Int, UnsafeMutableBufferPointer<SIMD4<Float>>) -> Void) -> [SIMD4<Float>] {
        [SIMD4<Float>](unsafeUninitializedCapacity: count) { buffer, initialized in
            buffer.initialize(repeating: .zero)
            let width = count / rows
            nonisolated(unsafe) let base = buffer
            @Sendable func row(_ y: Int) { draw(y, UnsafeMutableBufferPointer(rebasing: base[(y * width)..<((y + 1) * width)])) }
            if count < 16384 { (0..<rows).forEach(row) } else { DispatchQueue.concurrentPerform(iterations: rows, execute: row) }
            initialized = count
        }
    }
}
