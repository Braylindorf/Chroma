import CoreGraphics
import simd

/// Where a patch and the mapping after it put each point of a rectangle, in document pixels. (0, 0) and (1, 1) are the
/// corners of `source`. After perspective the patch is rational, so its points carry a weight.
package struct WarpSurface: Equatable, Sendable {
    package let source: CGRect
    /// The points by coordinate. Columns run along u and rows along v.
    package let x, y, w: simd_double4x4

    private init(source: CGRect, x: simd_double4x4, y: simd_double4x4, w: simd_double4x4) {
        self.source = source
        self.x = x
        self.y = y
        self.w = w
    }

    /// Bends `source` by `patch` and takes the result through `mapping`. Nil when a point of the patch is on or behind the
    /// horizon of that mapping.
    package init?(_ patch: WarpPatch, over source: CGRect, through mapping: simd_double3x3) {
        guard !source.isEmpty, patch.points.count == 16 else { return nil }
        var (x, y, w) = (simd_double4x4(), simd_double4x4(), simd_double4x4())
        for (index, point) in patch.points.enumerated() {
            let p = mapping * SIMD3(source.minX + point.x * source.width, source.minY + point.y * source.height, 1)
            x[index % 4][index / 4] = p.x
            y[index % 4][index / 4] = p.y
            w[index % 4][index / 4] = p.z
        }
        let weights = (0..<16).map { w[$0 % 4][$0 / 4] }, largest = weights.map(abs).max() ?? 0
        guard largest.isFinite, weights.allSatisfy({ $0 > largest * 1e-6 }) || weights.allSatisfy({ $0 < -largest * 1e-6 })
        else { return nil }
        let scale = 1 / weights[0]
        self.init(source: source, x: x * scale, y: y * scale, w: w * scale)
        // Masks are taken a little past the box, and the horizon mustn't be there either.
        let edge = restricted(to: reachable).w
        guard controls.allSatisfy({ abs($0.x) < 1e9 && abs($0.y) < 1e9 }),
              (0..<4).allSatisfy({ edge[$0].min() > 0 }) else { return nil }
    }

    /// The sixteen points in document pixels, in the order of `WarpPatch.points`.
    package var controls: [SIMD2<Double>] {
        (0..<16).map { SIMD2(x[$0 % 4][$0 / 4], y[$0 % 4][$0 / 4]) / w[$0 % 4][$0 / 4] }
    }

    /// The corners, then the points along the edges, both clockwise from the top left.
    package var handles: [CGPoint] {
        let controls = controls
        return (WarpPatch.corners + WarpPatch.edges).map { CGPoint(x: controls[$0].x, y: controls[$0].y) }
    }

    /// The grid as drawn: lines a third of the box apart, and one from each corner to the points beside it.
    package var lines: [[CGPoint]] {
        func point(_ u: Double, _ v: Double) -> CGPoint {
            let p = self.point(SIMD2(u, v))
            return CGPoint(x: p.x, y: p.y)
        }
        let steps = (0...24).map { Double($0) / 24 }, thirds = (0...3).map { Double($0) / 3 }, handles = handles
        var lines: [[CGPoint]] = thirds.map { v in steps.map { point($0, v) } }
        lines += thirds.map { u in steps.map { point(u, $0) } }
        for corner in 0..<4 {
            lines.append([handles[corner], handles[4 + corner * 2]])
            lines.append([handles[corner], handles[4 + (corner * 2 + 7) % 8]])
        }
        return lines
    }

    /// The part of the surface that belongs to `rect`, which may reach a little past `source`.
    package func restricted(to rect: CGRect) -> Self {
        guard rect != source else { return self }
        let u = Self.section((rect.minX - source.minX) / source.width, (rect.maxX - source.minX) / source.width)
        let v = Self.section((rect.minY - source.minY) / source.height, (rect.maxY - source.minY) / source.height)
        return Self(source: rect, x: v.transpose * x * u, y: v.transpose * y * u, w: v.transpose * w * u)
    }

    /// How far past `source` the surface is taken: enough for a mask's soft edge, and little enough to stay smooth.
    package var reachable: CGRect { Self.reachable(around: source) }

    package static func reachable(around box: CGRect) -> CGRect {
        box.insetBy(dx: -max(2, box.width / 32), dy: -max(2, box.height / 32))
    }

    /// The pixels of `rect` that the surface takes along.
    package func part(of rect: IntRect) -> IntRect {
        let x = max(rect.minX, Int(reachable.minX.rounded(.up))), y = max(rect.minY, Int(reachable.minY.rounded(.up)))
        let maxX = min(rect.maxX, Int(reachable.maxX.rounded(.down))), maxY = min(rect.maxY, Int(reachable.maxY.rounded(.down)))
        return maxX > x && maxY > y ? IntRect(x: x, y: y, width: maxX - x, height: maxY - y) : .zero
    }

    /// Takes the points of a cubic to those of its part from `a` to `b`.
    private static func section(_ a: Double, _ b: Double) -> simd_double4x4 {
        func blossom(_ r: Double, _ s: Double, _ t: Double) -> SIMD4<Double> {
            let (p, q, o) = (1 - r, 1 - s, 1 - t)
            return SIMD4(p * q * o, r * q * o + p * s * o + p * q * t, r * s * o + r * q * t + p * s * t, r * s * t)
        }
        return simd_double4x4(blossom(a, a, a), blossom(a, a, b), blossom(a, b, b), blossom(b, b, b))
    }

    // MARK: Points

    package func point(_ uv: SIMD2<Double>) -> SIMD2<Double> {
        let u = WarpPatch.weights(uv.x), v = WarpPatch.weights(uv.y)
        return SIMD2(simd_dot(v, x * u), simd_dot(v, y * u)) / simd_dot(v, w * u)
    }

    /// A point and how it moves along u and v.
    package func jet(_ uv: SIMD2<Double>) -> (point: SIMD2<Double>, du: SIMD2<Double>, dv: SIMD2<Double>) {
        let u = WarpPatch.weights(uv.x), v = WarpPatch.weights(uv.y)
        let su = WarpPatch.slopes(uv.x), sv = WarpPatch.slopes(uv.y)
        let xu = x * u, yu = y * u, wu = w * u
        let weight = simd_dot(v, wu)
        let p = SIMD2(simd_dot(v, xu), simd_dot(v, yu)) / weight
        return (p, (SIMD2(simd_dot(v, x * su), simd_dot(v, y * su)) - p * simd_dot(v, w * su)) / weight,
                (SIMD2(simd_dot(sv, xu), simd_dot(sv, yu)) - p * simd_dot(sv, wu)) / weight)
    }

    /// The place on the surface that comes out at `target`, found from one near it. Where the surface turns over there may
    /// be none within `reach`, and the starting place stands for it.
    package func solve(_ target: SIMD2<Double>, from start: SIMD2<Double>, reach: SIMD2<Double>) -> SIMD2<Double> {
        var uv = start
        for _ in 0..<6 {
            let (p, du, dv) = jet(uv)
            let miss = target - p, area = du.x * dv.y - du.y * dv.x
            guard abs(area) > 1e-12 * (simd_length(du) * simd_length(dv) + 1e-300) else { return start }
            let step = SIMD2(miss.x * dv.y - miss.y * dv.x, du.x * miss.y - du.y * miss.x) / area
            uv += step
            guard abs(uv.x - start.x) <= reach.x, abs(uv.y - start.y) <= reach.y else { return start }
            if max(abs(step.x) * source.width, abs(step.y) * source.height) < 1e-7 { return uv }
        }
        return uv
    }

    /// How much a feather grows with the surface: by its area scale at the middle of what is bent.
    package func featherScale(at bounds: IntRect) -> Double {
        let middle = bounds.cgRect.intersection(source)
        guard !middle.isEmpty else { return 1 }
        let (_, du, dv) = jet(SIMD2((middle.midX - source.minX) / source.width, (middle.midY - source.minY) / source.height))
        return (abs(WarpMesh.cross(du, dv)) / (source.width * source.height)).squareRoot()
    }

    /// Where a place on the surface is taken from.
    package func sourcePoint(_ uv: SIMD2<Double>) -> SIMD2<Double> {
        SIMD2(source.minX + uv.x * source.width, source.minY + uv.y * source.height)
    }

    /// Around everything the surface covers, and a little more.
    package var bounds: IntRect {
        var low = SIMD2(repeating: Double.infinity), high = -low
        let parts = (0..<8).map { Self.section(Double($0) / 8, Double($0 + 1) / 8) }
        for v in parts {
            let rows = (v.transpose * x, v.transpose * y, v.transpose * w)
            for u in parts {
                let (x, y, w) = (rows.0 * u, rows.1 * u, rows.2 * u)
                for column in 0..<4 {
                    for row in 0..<4 {
                        let p = SIMD2(x[column][row], y[column][row]) / w[column][row]
                        low = simd_min(low, p)
                        high = simd_max(high, p)
                    }
                }
            }
        }
        func snap(_ value: Double) -> Double { abs(value - value.rounded()) < 1e-6 ? value.rounded() : value }
        let origin = CGPoint(x: snap(low.x), y: snap(low.y))
        return IntRect(enclosing: CGRect(x: origin.x, y: origin.y, width: snap(high.x) - origin.x, height: snap(high.y) - origin.y))
    }

    /// The topmost place on the surface at a point of the document.
    package func locate(_ point: CGPoint) -> SIMD2<Double>? {
        WarpMesh(self).locate(SIMD2(point.x, point.y))
    }
}

/// A surface as a net of triangles fine enough that its edges and folds are where the surface's are. The triangles say what
/// covers a point, so a folded surface has no gaps, and `WarpSurface.solve` then finds the exact place. Where the surface
/// covers itself, later rows lie over earlier ones, and later columns within a row.
///
/// Each cell is two triangles, split from its top left to its bottom right corner.
package struct WarpMesh: Sendable {
    package let surface: WarpSurface
    package let columns, rows: Int
    /// `(columns + 1) × (rows + 1)` points in document pixels.
    package let points: [SIMD2<Double>]
    /// For each cell, which of its sides the surface ends or turns over at.
    package let outlines: [UInt8]

    package static let top: UInt8 = 1, right: UInt8 = 2, bottom: UInt8 = 4, left: UInt8 = 8, diagonal: UInt8 = 16
    private static let limit = 256.0

    /// `pixel` is the size of what will be sampled, in document pixels. The net strays at most a 32nd of it.
    package init(_ surface: WarpSurface, pixel: Double = 1) {
        self.surface = surface
        let controls = surface.controls
        func point(_ i: Int, _ j: Int) -> SIMD2<Double> { controls[j * 4 + i] }
        var bend = SIMD3<Double>.zero
        for j in 0..<4 {
            for i in 0..<2 {
                bend.x = max(bend.x, 6 * simd_length(point(i, j) - 2 * point(i + 1, j) + point(i + 2, j)))
                bend.y = max(bend.y, 6 * simd_length(point(j, i) - 2 * point(j, i + 1) + point(j, i + 2)))
            }
        }
        for j in 0..<3 {
            for i in 0..<3 {
                bend.z = max(bend.z, 9 * simd_length(point(i, j) - point(i + 1, j) - point(i, j + 1) + point(i + 1, j + 1)))
            }
        }
        // Weights that differ crowd the surface's bends to one side.
        let weights = (0..<16).map { surface.w[$0 % 4][$0 / 4] }
        let crowding = (weights.max() ?? 1) / (weights.min() ?? 1)
        // A triangle strays from the surface by its sides squared times the bend along them, over 8.
        let allowed = 8 * pixel / 32 / 3
        var u = (bend.x / allowed).squareRoot() * crowding, v = (bend.y / allowed).squareRoot() * crowding
        u = max(u, 1)
        v = max(v, 1)
        let twist = (2 * bend.z / allowed) * crowding * crowding / (u * v)
        if twist > 1 {
            u *= twist.squareRoot()
            v *= twist.squareRoot()
        }
        let columns = Int(min(u, Self.limit).rounded(.up)), rows = Int(min(v, Self.limit).rounded(.up))
        self.columns = columns
        self.rows = rows

        let across = (0...columns).map { WarpPatch.weights(Double($0) / Double(columns)) }
        let points = [SIMD2<Double>](unsafeUninitializedCapacity: (columns + 1) * (rows + 1)) { out, count in
            for row in 0...rows {
                let v = WarpPatch.weights(Double(row) / Double(rows))
                let x = v * surface.x, y = v * surface.y, w = v * surface.w
                for column in 0...columns {
                    let u = across[column]
                    out.initializeElement(at: row * (columns + 1) + column,
                                          to: SIMD2(simd_dot(x, u), simd_dot(y, u)) / simd_dot(w, u))
                }
            }
            count = (columns + 1) * (rows + 1)
        }
        self.points = points

        // Which way up the two triangles of each cell lie.
        let facing = [SIMD2<Int8>](unsafeUninitializedCapacity: columns * rows) { out, count in
            points.withUnsafeBufferPointer { points in
                for row in 0..<rows {
                    for column in 0..<columns {
                        let i = row * (columns + 1) + column
                        let a = points[i], b = points[i + 1], c = points[i + columns + 2], d = points[i + columns + 1]
                        func side(_ value: Double) -> Int8 { value > 0 ? 1 : value < 0 ? -1 : 0 }
                        out.initializeElement(at: row * columns + column,
                                              to: SIMD2(side(Self.cross(b - a, c - a)), side(Self.cross(c - a, d - a))))
                    }
                }
            }
            count = columns * rows
        }
        func turns(_ a: Int8, _ b: Int8) -> Bool { a * b < 0 }
        outlines = [UInt8](unsafeUninitializedCapacity: columns * rows) { out, count in
            facing.withUnsafeBufferPointer { facing in
                for row in 0..<rows {
                    for column in 0..<columns {
                        let i = row * columns + column, own = facing[i]
                        var sides: UInt8 = turns(own.x, own.y) ? Self.diagonal : 0
                        if row == 0 || turns(own.x, facing[i - columns].y) { sides |= Self.top }
                        if row == rows - 1 || turns(own.y, facing[i + columns].x) { sides |= Self.bottom }
                        if column == 0 || turns(own.y, facing[i - 1].x) { sides |= Self.left }
                        if column == columns - 1 || turns(own.x, facing[i + 1].y) { sides |= Self.right }
                        out.initializeElement(at: i, to: sides)
                    }
                }
            }
            count = columns * rows
        }
    }

    @inline(__always)
    package static func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { a.x * b.y - a.y * b.x }

    /// Half a cell is as far as a triangle can be from the place it stands for, with room to spare at a fold.
    package var reach: SIMD2<Double> { SIMD2(2 / Double(columns), 2 / Double(rows)) }

    /// Where a pixel on an outline is sampled, from its center. No two are in the same row or column, so a level or upright
    /// edge is as smooth as a slanted one. They are a little off the simple fractions that edges like to be at.
    package static let parts = (0..<16).map { i in
        let reversed = (i & 1) << 3 | (i & 2) << 1 | (i & 4) >> 1 | (i & 8) >> 3
        return SIMD2((Double(i) - 7.5) / 16 + 0.011, (Double(reversed) - 7.5) / 16 + 0.007)
    }

    /// Whether a side goes through the pixel around `center`. One that only touches its border, as level edges on whole
    /// pixels do, leaves it whole.
    @inline(__always)
    package static func crosses(_ from: SIMD2<Double>, _ to: SIMD2<Double>, _ center: SIMD2<Double>) -> Bool {
        let low = simd_min(from, to) - center, high = simd_max(from, to) - center, along = to - from
        guard low.x <= 0.499, low.y <= 0.499, high.x >= -0.499, high.y >= -0.499 else { return false }
        return abs(cross(along, center - from)) <= 0.499 * (abs(along.x) + abs(along.y))
    }

    func locate(_ target: SIMD2<Double>) -> SIMD2<Double>? {
        for row in (0..<rows).reversed() {
            for column in (0..<columns).reversed() {
                if let start = place(target, row: row, column: column) {
                    return simd_clamp(surface.solve(target, from: start, reach: reach), .zero, .one)
                }
            }
        }
        return nil
    }

    /// The place a cell has at `target`, or nil where the cell doesn't cover it.
    private func place(_ target: SIMD2<Double>, row: Int, column: Int) -> SIMD2<Double>? {
        let i = row * (columns + 1) + column
        for second in [true, false] {
            let triangle = WarpTriangle(points, corner: i, stride: columns + 1, second: second)
            if let triangle, triangle.covers(target) {
                let p = triangle.place(target)
                return SIMD2((Double(column) + p.x) / Double(columns), (Double(row) + p.y) / Double(rows))
            }
        }
        return nil
    }
}

/// One triangle of a `WarpMesh`. A side that two triangles share gives both the same number at any point, whichever way each
/// goes around, so a point on or near it belongs to exactly one of them.
package struct WarpTriangle {
    private let a, b, c: SIMD2<Double>
    private let ab, bc, ca: Side
    private let area: Double
    private let second: Bool

    private struct Side {
        let from: SIMD2<Double>
        let along: SIMD2<Double>
        /// Multiplies to positive inside.
        let sign: Double
        let takesEdge: Bool

        /// `forward` says whether the triangle goes from the first point to the second. The second has the higher index.
        init(_ from: SIMD2<Double>, _ to: SIMD2<Double>, forward: Bool, facing: Double) {
            self.from = from
            along = to - from
            sign = forward ? facing : -facing
            takesEdge = sign > 0
        }

        @inline(__always) func covers(_ p: SIMD2<Double>) -> Bool {
            let side = WarpMesh.cross(along, p - from) * sign
            return side > 0 || (side == 0 && takesEdge)
        }
    }

    /// Nil for a triangle without any area. The first one of a cell has the top right corner and the second the bottom left.
    package init?(_ points: [SIMD2<Double>], corner i: Int, stride: Int, second: Bool) {
        let topLeft = points[i], bottomRight = points[i + stride + 1]
        self.second = second
        a = topLeft
        b = second ? bottomRight : points[i + 1]
        c = second ? points[i + stride] : bottomRight
        area = WarpMesh.cross(b - a, c - a)
        guard area != 0, area.isFinite else { return nil }
        let facing: Double = area > 0 ? 1 : -1
        ab = Side(a, b, forward: true, facing: facing)
        // Points are numbered along rows, so the bottom left comes before the bottom right.
        bc = second ? Side(c, b, forward: false, facing: facing) : Side(b, c, forward: true, facing: facing)
        ca = Side(a, c, forward: false, facing: facing)
    }

    package var low: SIMD2<Double> { simd_min(a, simd_min(b, c)) }
    package var high: SIMD2<Double> { simd_max(a, simd_max(b, c)) }

    @inline(__always) package func covers(_ p: SIMD2<Double>) -> Bool { ab.covers(p) && bc.covers(p) && ca.covers(p) }

    /// Where `p` is in the cell, from 0 to 1 across and down.
    @inline(__always) package func place(_ p: SIMD2<Double>) -> SIMD2<Double> {
        let toB = WarpMesh.cross(p - a, c - a) / area, toC = WarpMesh.cross(b - a, p - a) / area
        return second ? SIMD2(toB, toB + toC) : SIMD2(toB + toC, toC)
    }
}
