import Foundation
import simd

/// How a scaled or turned pattern lands on whole document pixels.
///
/// A scale of 50% or less starts from a repeat that is halved until the rest of the scale is above 50%.
/// An upright repeat is then read between its texels from the pixel's top left corner. A turned repeat is resized once,
/// turned a row and then a column at a time, and placed on whole pixels.
/// Aligned 100% repeats and skewed ones keep the smooth sampler.
///
/// Scales count in steps of 2⁻¹⁶ · 5⁻⁶, about a billionth, and angles in 0.00001°, so every choice compares whole numbers.
/// Half a step moves a repeat by less than 0.03 pixels across the largest canvas. Equal grids draw equal pixels.
struct PatternFillGrid: Equatable {
    enum Method: Equatable {
        case upright
        /// Quarter turns counterclockwise and the rest of the angle in radians, within an eighth of a turn.
        case turned(quarters: Int, rest: Double)
    }

    /// Percentages with four decimals and the ratios of image sizes that halve evenly are whole steps. If one fell halfway
    /// between two, the last bit of a resize would decide.
    private static let whole = 1_024_000_000
    private static let quarter = 9_000_000
    /// The most columns and rows a resized repeat can have together. It also bounds the area and the weights of its texels.
    /// The largest pattern at the largest scale has 166,400.
    private static let longest = 262_144.0

    let method: Method
    /// Times the pattern's repeat is halved, and the scale that is left.
    let halvings: Int
    let scale: Double
    /// Document pixels to the frame the pattern was authored in. Canvas flips and quarter turns only change this.
    let frame: simd_double2x2
    let offset: SIMD2<Double>
    /// The size of the halved repeat, and of the resized one that a turn places.
    let halved: IntSize
    let size: IntSize
    /// The lattice spacing can differ from the number of texels in an enlarged, oblique copy.
    let spacing: IntSize

    init?(_ fill: PatternFill) {
        guard fill.placement.usesPixelGrid == true, simd_reduce_max(simd_abs(fill.offset)) < 1e8,
              var (frame, exact, angle) = Self.similarity(fill) else { return nil }
        var units = Int((exact * Double(Self.whole)).rounded()), halvings = 0
        guard units >= Self.whole / 10_000 else { return nil }
        while units <= Self.whole / 2 { units *= 2; exact *= 2; halvings += 1 }
        let scale = Double(units) / Double(Self.whole)
        halved = (0..<halvings).reduce(fill.pattern.size) { size, _ in PatternFillLevel.halved(size) }
        angle = Pattern.wrap(angle, 4 * Self.quarter)
        if angle == 0 {
            guard halvings > 0 || units != Self.whole else { return nil }
            method = .upright
            size = halved
            spacing = size
        } else {
            let quarters = angle / Self.quarter, rest = angle % Self.quarter
            guard Double(halved.width + halved.height) * scale < Self.longest else { return nil }
            let next = 2 * rest >= Self.quarter
            method = .turned(quarters: (quarters + (next ? 1 : 0)) % 4,
                             rest: Double(rest - (next ? Self.quarter : 0)) / Double(Self.quarter) * .pi / 2)
            // Halves round up. The length takes the exact scale, because a rounded one is off by more the longer the side is.
            // Its own step covers the last bits that a hundred edits can lose on the longest side.
            func resized(_ length: Int) -> Double { (Double(length) * exact * 0x1p26).rounded() / 0x1p26 }
            let width = resized(halved.width), height = resized(halved.height)
            spacing = IntSize(width: max(1, Int(width + 0.5)), height: max(1, Int(height + 0.5)))
            if rest != 0 && units > Self.whole {
                // The enlargement includes its last row, but not its last column. Keep that extra row out of
                // the lattice, or the displacement grows with every copy away from the origin.
                size = IntSize(width: Int(width), height: Int(height) + 1)
            } else {
                size = spacing
            }
        }
        self.halvings = halvings
        self.scale = scale
        self.frame = frame
        // Copies are placed on whole pixels, and so is a repeat that needs no resizing. The authored frame settles ties,
        // because canvas edits move its whole pixels to whole pixels.
        let origin = Self.settled(Self.kept(fill.offset), steps: 0x1p20)
        offset = method == .upright && units != Self.whole ? origin : frame.transpose * (frame * origin + 0.5).rounded(.down)
    }

    /// An origin as whole-pixel edits keep it. Its steps are fine enough to be enlarged later, and coarse enough that moves,
    /// flips and quarter turns are exact. Only the choice of texels counts in 2⁻²⁰ pixels.
    static func kept(_ offset: SIMD2<Double>) -> SIMD2<Double> { settled(offset, steps: 0x1p32) }

    private static func settled(_ offset: SIMD2<Double>, steps: Double) -> SIMD2<Double> {
        (offset * steps).rounded(.toNearestOrEven) / steps
    }

    /// Splits the placement into whole-pixel flips and turns, one scale and one angle.
    ///
    /// The flips and turns are read off the signs and the order of the basis, never off an angle. The rest is then the
    /// same to the last bit however often the canvas was flipped or turned by a quarter.
    private static func similarity(_ fill: PatternFill) -> (frame: simd_double2x2, scale: Double, angle: Int)? {
        let b = fill.placement.basis
        let x = SIMD2(b.x, b.y), y = SIMD2(b.z, b.w)
        let mirror = b.x * b.w < b.y * b.z ? -1.0 : 1
        var rest = SIMD2(x.x * mirror, x.y), quarters = 0
        while !(rest.x > 0 && -rest.x <= rest.y && rest.y < rest.x) {
            guard quarters < 3 else { return nil }
            rest = SIMD2(-rest.y, rest.x)
            quarters += 1
        }
        let grow = simd_length(rest)
        guard simd_length(y - SIMD2(-x.y, x.x) * mirror) < 1e-8 * grow else { return nil }
        let steps = Double(quarter) / 90
        var turned = atan2(-rest.y, rest.x) * 180 / .pi
        // Rounding can leave a turn of 45° on either side.
        if (turned * steps).rounded() == -45 * steps {
            turned += 90
            quarters += 3
        }
        let scale = fill.scale * grow
        guard scale * Double(whole) < 9e18 else { return nil }
        let columns = [SIMD2(1.0, 0), SIMD2(0, -1), SIMD2(-1, 0), SIMD2(0, 1)]
        let right = columns[quarters % 4], down = columns[(quarters + 3) % 4]
        let frame = simd_double2x2(SIMD2(right.x * mirror, right.y), SIMD2(down.x * mirror, down.y)).transpose
        return (frame, scale, Int(((fill.angle.truncatingRemainder(dividingBy: 360) + turned) * steps).rounded()))
    }
}

/// The pixel buffer a pattern is read from. Renderers cache their copies under it.
package enum PatternFillSource: Hashable, Sendable {
    /// Smoothly reduced levels.
    case pyramid(Int)
    /// The repeat after a number of whole-code halvings.
    case halved(Int)
    /// That repeat resized and turned by quarter turns.
    case turned(halvings: Int, size: IntSize, scale: Double, quarters: Int)
    /// Six weights for every column and then every row of an enlarged repeat.
    case taps(size: IntSize, scale: Double)
}

/// Places copies of a turned repeat. Every coordinate is an integer, so the CPU and Metal choose the same texels.
package struct PatternFillTurn: Sendable {
    static let one = Double(1 << 32)

    /// Cosine, sine, 1 / cosine and tangent of the remaining angle in units of 2⁻³².
    package let angle: SIMD4<Int64>
    package let quarters: Int32
    /// The size of the turned repeat.
    package let size: SIMD2<Int32>
    package let spacing: SIMD2<Int32>
    /// Phase corrections for the row and column passes, in the same doubled fixed-point units as u and v.
    package let phase: SIMD2<Int64>
    /// Where it starts from its own origin.
    package let start: SIMD2<Int32>
    /// Whether texels come from an unresized repeat through `PatternFillSource.taps`.
    package let enlarges: Bool

    init(_ grid: PatternFillGrid, quarters: Int, rest: Double, enlarges: Bool) {
        let c = cos(rest), s = sin(rest)
        angle = SIMD4(Int64((c * Self.one).rounded()), Int64((s * Self.one).rounded()),
                      Int64((Self.one / c).rounded()), Int64((s / c * Self.one).rounded()))
        self.quarters = Int32(quarters)
        self.enlarges = enlarges
        let size = quarters % 2 == 0 ? grid.size : IntSize(width: grid.size.height, height: grid.size.width)
        self.size = SIMD2(Int32(size.width), Int32(size.height))
        let pitch = SIMD2(Int32(grid.spacing.width), Int32(grid.spacing.height))
        spacing = quarters % 2 == 0 ? pitch : SIMD2(pitch.y, pitch.x)
        if rest != 0, grid.scale > 1 {
            // The turned edge spans height × |sin| horizontally. Count through its last whole column,
            // even when the edge lands exactly on a pixel. A step along a row has vertical rise sin.
            let run = Int64(self.size.y) * abs(angle.y)
            let dx = 1 - Double(run & 0xFFFF_FFFF) / Self.one
            phase = SIMD2(Int64((2 * Self.one * dx / c).rounded()), Int64((2 * Self.one * (dx * s + s * c)).rounded()))
        } else {
            phase = .zero
        }
        guard rest == 0 else {
            start = SIMD2(quarters >= 2 ? -self.size.x : 0, quarters == 1 || quarters == 2 ? -self.size.y : 0)
            return
        }
        // On a quarter turn a copy keeps its own first texel. Stored pictures differ on one axis of each turn, if a resize
        // changed the length of that side: its far row, or far column when turned clockwise, also covers the first one.
        // The shortest side they show is 16 pixels.
        func far(_ length: Int, of source: Int) -> Int32 { length != source && length >= 16 ? -Int32(length) : 0 }
        start = SIMD2(quarters == 3 ? far(grid.size.height, of: grid.halved.height) : 0,
                      quarters == 1 ? far(grid.size.width, of: grid.halved.width)
                          : quarters == 2 ? far(grid.size.height, of: grid.halved.height) : 0)
    }

    /// The pixel's place in the copy that owns its top left corner.
    fileprivate func local(_ pixel: SIMD2<Int64>) -> SIMD2<Int64> {
        let c = angle.x, s = angle.y, up = Int64(1) << 32 - 1
        let width = Int64(spacing.x), height = Int64(spacing.y)
        /// The origin of the copy that owns a position. Only whole pixels decide it.
        func copy(_ position: Int64, _ length: Int64, _ start: Int32) -> Int64 {
            // A copy that starts before its origin owns its far edge.
            let whole = start < 0 ? (position + up) >> 32 + length - 1 : position >> 32
            let rest = whole % length
            return whole - (rest < 0 ? rest + length : rest)
        }
        let i = copy(pixel.x * c - pixel.y * s, width, start.x)
        let j = copy(pixel.x * s + pixel.y * c, height, start.y)
        // Enlarged oblique copies round their row origin down.
        let rowBias = phase.x == 0 ? up : 0
        return SIMD2(pixel.x - (i * c + j * s + up) >> 32, pixel.y - (j * c - i * s + rowBias) >> 32)
    }

    /// Reads one pixel of the placed copies. `texel` takes a column and a row of the turned repeat.
    func pixel(_ pixel: SIMD2<Int64>, bounded: (SIMD4<Float>) -> SIMD4<Float>, texel: (Int, Int) -> SIMD4<Float>) -> SIMD4<Float> {
        let p = local(pixel)
        func read(_ x: Int64, _ y: Int64) -> SIMD4<Float> {
            texel(Int(clamp(x - Int64(start.x), 0, Int64(size.x) - 1)), Int(clamp(y - Int64(start.y), 0, Int64(size.y) - 1)))
        }
        guard angle.y != 0 else { return read(p.x, p.y) }
        // Positions count 1/128 of a texel.
        let v = ((2 * p.x + 1) * angle.y + 2 * p.y * angle.x + phase.y) >> 26
        let across = Self.weights(v & 127)
        var result = SIMD4<Float>.zero
        for k in 0..<4 {
            let row = v >> 7 + Int64(k) - 1
            // An enlarged repeat holds the finished edge row, including its horizontal phase.
            let first = Int64(start.y)
            let projected = phase.x == 0 ? row : clamp(row, first, first + Int64(size.y) - 1)
            let u = (2 * p.x * angle.z - (2 * projected + 1) * angle.w + phase.x) >> 26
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
    /// The first texel of each output position and its weights, `span` for every position.
    struct Taps {
        var starts: [Int] = []
        var weights: [Float] = []
        let span: Int
    }

    static func taps(from count: Int, to length: Int, scale: Double) -> Taps {
        // Enlarging is softer than an interpolating cubic. Reducing to 75% and 80% is sharper. The kernel runs from there to
        // the plain average at 50% and to the unchanged texel at 100%.
        let (lobe, stretch) = switch scale {
        case ..<0.75: (5.6 * (scale - 0.5), 1.7 - 0.4 * scale)
        case ...0.8: (2.6 - 1.6 * scale, 1.05 / scale)
        case ...1: (2.6 - 1.6 * scale, 2.5625 - 1.5625 * scale)
        default: (0.625, 1.15)
        }
        func cubic(_ distance: Double) -> Double {
            let x = abs(distance) / stretch
            return x < 1 ? ((2 - lobe) * x - (3 - lobe)) * x * x + 1
                : x < 2 ? -lobe * (((x - 5) * x + 8) * x - 4) : 0
        }
        // The table of an enlarged repeat holds six.
        var taps = Taps(span: scale > 1 ? 6 : Int(ceil(4 * stretch)))
        for i in 0..<length {
            let center = clamp((Double(i) + 0.5) * Double(count) / Double(length) - 0.5, 0, Double(count - 1))
            let position = (center * 128 + 0.5).rounded(.down) / 128
            let first = scale > 1 ? Int(position) - 2 : Int((position - 2 * stretch).rounded(.down)) + 1
            let raw = (0..<taps.span).map { cubic(Double(first + $0) - position) }
            let total = raw.reduce(0, +)
            taps.starts.append(first)
            taps.weights += raw.map { Float($0 / total) }
        }
        return taps
    }

    static func resized(_ level: PatternFillLevel, to size: IntSize, scale: Double, bounds: PatternFillBounds) -> PatternFillLevel {
        guard scale != 1 else { return level }
        let source = level.size
        let columns = taps(from: source.width, to: size.width, scale: scale)
        let rows = taps(from: source.height, to: size.height, scale: scale)
        // Bands of rows keep the narrowed rows they still need in a small ring instead of storing all of them.
        let band = max(64, (size.height + 15) / 16), width = size.width
        return PatternFillLevel(size: size, pixels: [SIMD4<Float>](unsafeUninitializedCapacity: width * size.height) { output, initialized in
            nonisolated(unsafe) let output = output
            level.pixels.withUnsafeBufferPointer { pixels in
                nonisolated(unsafe) let pixels = pixels
                @Sendable func draw(_ index: Int) {
                    withUnsafeTemporaryAllocation(of: SIMD4<Float>.self, capacity: width * rows.span) { ring in
                        var held = [Int](repeating: -1, count: rows.span)
                        for y in (index * band)..<min((index + 1) * band, size.height) {
                            let target = UnsafeMutableBufferPointer(rebasing: output[(y * width)..<((y + 1) * width)])
                            for n in 0..<rows.span {
                                let row = clamp(rows.starts[y] + n, 0, source.height - 1), slot = row % rows.span
                                let narrow = UnsafeMutableBufferPointer(rebasing: ring[(slot * width)..<((slot + 1) * width)])
                                if held[slot] != row {
                                    held[slot] = row
                                    narrowed(UnsafeBufferPointer(rebasing: pixels[(row * source.width)..<((row + 1) * source.width)]),
                                             columns, bounds, into: narrow)
                                }
                                let weight = rows.weights[y * rows.span + n]
                                if n == 0 {
                                    for x in 0..<width { target[x] = narrow[x] * weight }
                                } else {
                                    for x in 0..<width { target[x] += narrow[x] * weight }
                                }
                            }
                            for x in 0..<width { target[x] = bounds.apply(target[x]) }
                        }
                    }
                }
                let bands = (size.height + band - 1) / band
                if width * size.height < 16384 { (0..<bands).forEach(draw) } else { DispatchQueue.concurrentPerform(iterations: bands, execute: draw) }
            }
            initialized = width * size.height
        })
    }

    private static func narrowed(_ row: UnsafeBufferPointer<SIMD4<Float>>, _ columns: Taps, _ bounds: PatternFillBounds,
                                 into output: UnsafeMutableBufferPointer<SIMD4<Float>>) {
        let span = columns.span, last = row.count - 1
        columns.weights.withUnsafeBufferPointer { weights in
            columns.starts.withUnsafeBufferPointer { starts in
                for x in output.indices {
                    var sum = SIMD4<Float>.zero
                    let start = starts[x], first = x * span
                    if start >= 0, start + span <= row.count {
                        for n in 0..<span { sum += row[start + n] * weights[first + n] }
                    } else {
                        for n in 0..<span { sum += row[min(max(start + n, 0), last)] * weights[first + n] }
                    }
                    output[x] = bounds.apply(sum)
                }
            }
        }
    }

    /// Fills a pixel array with rows drawn in parallel. `draw` sets every pixel of its row.
    static func filled(_ count: Int, rows: Int,
                       _ draw: @Sendable (Int, UnsafeMutableBufferPointer<SIMD4<Float>>) -> Void) -> [SIMD4<Float>] {
        [SIMD4<Float>](unsafeUninitializedCapacity: count) { buffer, initialized in
            let width = count / rows
            nonisolated(unsafe) let base = buffer
            @Sendable func row(_ y: Int) { draw(y, UnsafeMutableBufferPointer(rebasing: base[(y * width)..<((y + 1) * width)])) }
            if count < 16384 { (0..<rows).forEach(row) } else { DispatchQueue.concurrentPerform(iterations: rows, execute: row) }
            initialized = count
        }
    }
}
