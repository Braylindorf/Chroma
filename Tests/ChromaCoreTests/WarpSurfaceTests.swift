@testable import ChromaCore
import CoreGraphics
import simd
import Testing

@Suite struct WarpSurfaceTests {
    private let box = CGRect(x: 40, y: -20, width: 320, height: 210)

    /// A patch with every point somewhere else.
    private func bent(_ amount: Double = 0.12, seed: UInt64 = 7) -> WarpPatch {
        var state = seed, patch = WarpPatch.identity
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 40) / Double(1 << 24) * 2 - 1
        }
        for index in patch.points.indices { patch.points[index] += SIMD2(next(), next()) * amount }
        return patch
    }

    private let placings: [simd_double3x3] = [
        matrix_identity_double3x3,
        simd_double3x3(rows: [SIMD3(0.8, -0.5, 31), SIMD3(0.4, 1.1, -12), SIMD3(0, 0, 1)]),
        simd_double3x3(rows: [SIMD3(0.9, 0.2, 14), SIMD3(-0.1, 1.2, 9), SIMD3(0.0011, 0.0007, 1)])
    ]
    /// The right side is ten times as far away as the left.
    private let steep = simd_double3x3(rows: [SIMD3(4, 0, 0), SIMD3(0, 4, 0), SIMD3(0.032, 0, 1)])

    /// Four points by halving between them, with nothing of the surface's own arithmetic.
    private func cubic(_ p: [SIMD2<Double>], _ t: Double) -> SIMD2<Double> {
        var p = p
        while p.count > 1 { p = zip(p, p.dropFirst()).map { $0 + ($1 - $0) * t } }
        return p[0]
    }

    private func place(_ patch: WarpPatch, _ uv: SIMD2<Double>, _ mapping: simd_double3x3) -> SIMD2<Double> {
        let rows = (0..<4).map { cubic(Array(patch.points[($0 * 4)..<($0 * 4 + 4)]), uv.x) }
        let p = cubic(rows, uv.y), q = mapping * SIMD3(box.minX + p.x * box.width, box.minY + p.y * box.height, 1)
        return SIMD2(q.x, q.y) / q.z
    }

    private func grid(_ count: Int) -> [SIMD2<Double>] {
        (0...count).flatMap { v in (0...count).map { SIMD2(Double($0), Double(v)) / Double(count) } }
    }

    @Test func pointsAreThoseOfThePatchThroughTheMapping() throws {
        for mapping in placings {
            for patch in [.identity, bent(), bent(0.4, seed: 3)] {
                let surface = try #require(WarpSurface(patch, over: box, through: mapping))
                for uv in grid(9) {
                    let expected = place(patch, uv, mapping), (p, du, dv) = surface.jet(uv)
                    #expect(simd_distance(surface.point(uv), expected) < 1e-9)
                    #expect(simd_distance(p, expected) < 1e-9)
                    let step = 1e-6
                    #expect(simd_distance(du, (place(patch, uv + SIMD2(step, 0), mapping) - place(patch, uv - SIMD2(step, 0), mapping)) / (2 * step)) < 1e-3)
                    #expect(simd_distance(dv, (place(patch, uv + SIMD2(0, step), mapping) - place(patch, uv - SIMD2(0, step), mapping)) / (2 * step)) < 1e-3)
                }
            }
        }
    }

    @Test func aPartIsTheSameSurface() throws {
        for mapping in placings {
            let patch = bent(), surface = try #require(WarpSurface(patch, over: box, through: mapping))
            for rect in [CGRect(x: 100, y: 10, width: 90, height: 41), surface.reachable] {
                let part = surface.restricted(to: rect)
                for uv in grid(5) {
                    let p = part.sourcePoint(uv), whole = SIMD2((p.x - box.minX) / box.width, (p.y - box.minY) / box.height)
                    #expect(simd_distance(part.point(uv), surface.point(whole)) < 1e-8)
                }
            }
        }
        let surface = try #require(WarpSurface(bent(), over: box, through: placings[0]))
        #expect(surface.part(of: IntRect(x: -100, y: 0, width: 200, height: 30)) == IntRect(x: 30, y: 0, width: 70, height: 30))
        #expect(surface.part(of: IntRect(x: 900, y: 0, width: 20, height: 30)).isEmpty)
    }

    @Test func aPlaceIsFoundFromWhereItCameOut() throws {
        for mapping in placings {
            let surface = try #require(WarpSurface(bent(0.07), over: box, through: mapping)), mesh = WarpMesh(surface)
            for uv in grid(8) {
                let target = surface.point(uv)
                #expect(simd_distance(surface.solve(target, from: uv + SIMD2(0.3, -0.4) / SIMD2(Double(mesh.columns), Double(mesh.rows)), reach: mesh.reach), uv) < 1e-9)
                guard uv.x > 0, uv.y > 0, uv.x < 1, uv.y < 1 else { continue }
                let found = try #require(surface.locate(CGPoint(x: target.x, y: target.y)))
                #expect(simd_distance(found, uv) < 1e-9)
            }
            #expect(surface.locate(CGPoint(x: 5000, y: 0)) == nil)
        }
    }

    /// Where the surface lies over itself, a press takes the part that shows.
    @Test func thePartOnTopIsFound() throws {
        for down in [true, false] {
            var patch = WarpPatch.identity
            // The last third is folded back over the middle.
            for index in patch.points.indices where (down ? index / 4 : index % 4) == 3 {
                if down { patch.points[index].y = 0 } else { patch.points[index].x = 0 }
            }
            let surface = try #require(WarpSurface(patch, over: box, through: placings[0]))
            let top = SIMD2(0.4, 0.4), place = down ? SIMD2(top.x, 0.85) : SIMD2(0.85, top.y), target = surface.point(place)
            let found = try #require(surface.locate(CGPoint(x: target.x, y: target.y)))
            #expect(simd_distance(found, place) < 1e-6)
        }
    }

    @Test func draggingTheSurfaceMovesThatPlace() throws {
        for uv in grid(4) {
            var patch = bent()
            let before = place(patch, uv, placings[0])
            patch.moveSurface(at: uv, by: SIMD2(0.21, -0.34))
            #expect(simd_distance(place(patch, uv, placings[0]), before + SIMD2(0.21 * box.width, -0.34 * box.height)) < 1e-9)
        }
    }

    @Test func theHorizonIsRefused() {
        // w = 1 − x / 300, so it is zero inside the box.
        let mapping = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(-1.0 / 300, 0, 1)])
        #expect(WarpSurface(.identity, over: box, through: mapping) == nil)
        // Behind one corner only once that is pulled there.
        let near = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(-1.0 / 500, 0, 1)])
        #expect(WarpSurface(.identity, over: box, through: near) != nil)
        var pulled = WarpPatch.identity
        pulled.points[3].x = 1.6
        #expect(WarpSurface(pulled, over: box, through: near) == nil)
        // Outside the box, but where a mask's edge can be.
        let beside = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(-1.0 / 365, 0, 1)])
        #expect(WarpSurface(.identity, over: box, through: beside) == nil)
    }

    /// Triangles that share a side leave nothing between them and nothing twice, also exactly on the side.
    @Test func theNetCoversEachPointOnce() throws {
        for mapping in placings {
            let mesh = WarpMesh(try #require(WarpSurface(bent(0.06), over: box, through: mapping)), pixel: 8)
            let stride = mesh.columns + 1
            let triangles = (0..<(mesh.columns * mesh.rows)).flatMap { index in
                [false, true].compactMap { WarpTriangle(mesh.points, corner: index / mesh.columns * stride + index % mesh.columns, stride: stride, second: $0) }
            }
            #expect(triangles.count == mesh.columns * mesh.rows * 2)
            var probes: [SIMD2<Double>] = []
            for row in 1..<mesh.rows {
                for column in 1..<mesh.columns {
                    let i = row * stride + column, p = mesh.points[i]
                    probes += [p, (p + mesh.points[i + 1]) / 2, (p + mesh.points[i + stride]) / 2, (p + mesh.points[i + stride + 1]) / 2]
                }
            }
            for p in probes { #expect(triangles.count { $0.covers(p) } == 1) }
        }
    }

    @Test func theNetStaysCloseToTheSurface() throws {
        // Straight along both directions, and still not flat.
        var twisted = WarpPatch.identity
        for j in 0..<4 { for i in 0..<4 { twisted.points[j * 4 + i].x += 0.5 * Double(i * j) / 9 } }
        for (mapping, patch) in (placings + [steep]).map({ ($0, bent()) }) + [(placings[0], twisted)] {
            for pixel in [1.0, 4] {
                let surface = try #require(WarpSurface(patch, over: box, through: mapping)), mesh = WarpMesh(surface, pixel: pixel)
                var worst = 0.0
                for row in 0..<mesh.rows {
                    for column in 0..<mesh.columns {
                        let i = row * (mesh.columns + 1) + column, a = mesh.points[i], c = mesh.points[i + mesh.columns + 2]
                        let middle = SIMD2(Double(column) + 0.5, Double(row) + 0.5) / SIMD2(Double(mesh.columns), Double(mesh.rows))
                        worst = max(worst, simd_distance((a + c) / 2, surface.point(middle)))
                        let top = SIMD2(Double(column) + 0.5, Double(row)) / SIMD2(Double(mesh.columns), Double(mesh.rows))
                        worst = max(worst, simd_distance((a + mesh.points[i + 1]) / 2, surface.point(top)))
                    }
                }
                #expect(worst <= pixel / 32)
            }
        }
    }

    @Test func outlinesAreMarkedAtTheEdgeAndAtFolds() throws {
        let flat = WarpMesh(try #require(WarpSurface(bent(0.05), over: box, through: placings[0])))
        for row in 0..<flat.rows {
            for column in 0..<flat.columns {
                var sides: UInt8 = 0
                if row == 0 { sides |= WarpMesh.top }
                if row == flat.rows - 1 { sides |= WarpMesh.bottom }
                if column == 0 { sides |= WarpMesh.left }
                if column == flat.columns - 1 { sides |= WarpMesh.right }
                #expect(flat.outlines[row * flat.columns + column] == sides)
            }
        }
        var patch = WarpPatch.identity
        for row in 0..<4 { patch.points[row * 4 + 2].x = -0.6 }
        let folded = WarpMesh(try #require(WarpSurface(patch, over: box, through: placings[0])))
        #expect(folded.outlines.enumerated().contains { index, sides in
            let column = index % folded.columns
            return column > 0 && column < folded.columns - 1 && sides & (WarpMesh.left | WarpMesh.right | WarpMesh.diagonal) != 0
        })
    }

    @Test func boundsHoldEverything() throws {
        for mapping in placings {
            for patch in [.identity, bent(0.5, seed: 11)] {
                let surface = try #require(WarpSurface(patch, over: box, through: mapping)), bounds = surface.bounds.cgRect
                let points = grid(40).map(surface.point)
                #expect(points.allSatisfy { bounds.insetBy(dx: -1e-6, dy: -1e-6).contains(CGPoint(x: $0.x, y: $0.y)) })
                #expect(bounds.maxX - (points.map(\.x).max() ?? 0) < 8 && bounds.maxY - (points.map(\.y).max() ?? 0) < 8)
            }
        }
        #expect(WarpSurface(.identity, over: box, through: placings[0])?.bounds.cgRect == box)
    }

    /// A feather goes with the size of what it softens, as it does in the other transforms.
    @Test func feathersGrowWithTheSurface() throws {
        for mapping in placings {
            let rest = try #require(WarpSurface(.identity, over: box, through: mapping)), bounds = IntRect(x: 70, y: 10, width: 120, height: 90)
            #expect(abs(rest.featherScale(at: bounds) - VectorMask.featherScale(of: mapping, at: bounds)) < 1e-9)
        }
        var patch = WarpPatch.identity
        for index in patch.points.indices { patch.points[index].x *= 1 + patch.points[index].x }
        let surface = try #require(WarpSurface(patch, over: box, through: placings[0]))
        let left = surface.featherScale(at: IntRect(x: 50, y: 0, width: 20, height: 20))
        let right = surface.featherScale(at: IntRect(x: 320, y: 0, width: 20, height: 20))
        #expect(left > 1 && left < 1.2 && right > 1.5, "\(left), \(right)")
        // A mask past the box goes by the part in it, and one beside it keeps its feather.
        #expect(surface.featherScale(at: IntRect(x: -300, y: -400, width: 370, height: 800)) < left)
        #expect(surface.featherScale(at: IntRect(x: 900, y: 0, width: 5, height: 5)) == 1)

        let corners = [CGPoint(x: 300, y: 10), CGPoint(x: 350, y: 10), CGPoint(x: 350, y: 120), CGPoint(x: 300, y: 120)]
        var mask = try #require(VectorMask(path: VectorPath(name: "", subpaths: [Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)])))
        mask.adjustments = MaskAdjustments(density: 0.4, feather: 20)
        let bent = try surface.bend(mask).adjustments
        #expect(bent.density == 0.4 && abs(bent.feather - 20 * surface.featherScale(at: mask.bounds)) < 1e-9 && bent.feather > 25)
    }

    // MARK: Outlines

    /// The distance from a point to a curve given as many points.
    private func distance(_ p: SIMD2<Double>, _ line: [SIMD2<Double>]) -> Double {
        zip(line, line.dropFirst()).map { a, b in
            let d = b - a, length = simd_length_squared(d)
            return simd_distance(p, a + d * (length > 0 ? min(max(simd_dot(p - a, d) / length, 0), 1) : 0))
        }.min() ?? .infinity
    }

    private func points(_ subpath: Subpath, steps: Int) -> [SIMD2<Double>] {
        let anchors = subpath.anchors + (subpath.isClosed ? [subpath.anchors[0]] : [])
        return zip(anchors, anchors.dropFirst()).flatMap { from, to in
            (0...steps).map { step in
                cubic([from.point, from.outHandle, to.inHandle, to.point].map { SIMD2($0.x, $0.y) }, Double(step) / Double(steps))
            }
        }
    }

    @Test func curvesBendWithinTheFit() throws {
        let curve = Subpath(anchors: [
            PathAnchor(CGPoint(x: 60, y: 10), out: CGPoint(x: 120, y: -15)),
            PathAnchor(CGPoint(x: 200, y: 60), in: CGPoint(x: 170, y: 20), out: CGPoint(x: 230, y: 100), kind: .smooth),
            PathAnchor(CGPoint(x: 330, y: 150)), PathAnchor(CGPoint(x: 90, y: 170))
        ], isClosed: true, operation: .subtract, fillRule: .evenOdd)
        for mapping in placings {
            for patch in [bent(), bent(0.35, seed: 5)] {
                let surface = try #require(WarpSurface(patch, over: box, through: mapping))
                for open in [false, true] {
                    var source = curve
                    source.isClosed = !open
                    let result = try #require(try surface.bend([source]).first)
                    #expect(result.isClosed == source.isClosed && result.operation == .subtract && result.fillRule == .evenOdd)
                    let exact = points(source, steps: 300).map { p in
                        surface.point(SIMD2((p.x - box.minX) / box.width, (p.y - box.minY) / box.height))
                    }
                    let fitted = points(result, steps: 12)
                    #expect(fitted.allSatisfy { distance($0, exact) < 0.02 })
                    let dense = points(result, steps: 60)
                    #expect(stride(from: 0, to: exact.count, by: 37).allSatisfy { distance(exact[$0], dense) < 0.02 })
                    #expect(result.anchors.count < 400)
                }
            }
        }
    }

    @Test func straightSidesStayStraightAndWhatIsOutsideIsRefused() throws {
        let corners = [CGPoint(x: 60, y: 10), CGPoint(x: 200, y: 10), CGPoint(x: 200, y: 120), CGPoint(x: 60, y: 120)]
        let contour = Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)
        var slid = WarpPatch.identity
        // Wider and slanted: every line stays one.
        for index in slid.points.indices { slid.points[index] = SIMD2(slid.points[index].x * 1.3 + slid.points[index].y * 0.2, slid.points[index].y) }
        let straight = try #require(try WarpSurface(slid, over: box, through: placings[0])?.bend([contour]).first)
        #expect(straight.anchors.count == 4 && straight.anchors.allSatisfy { !$0.hasInHandle && !$0.hasOutHandle })
        let surface = try #require(WarpSurface(bent(), over: box, through: placings[0]))
        var outside = contour
        outside.anchors[1].point.x = 900
        #expect(throws: WarpSurface.Failure.outside) { try surface.bend([outside]) }
        var shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 60, y: 10, width: 50, height: 40), fill: .black)
        #expect(try surface.bend(shape).kind.isCubicPath)
        shape.initialPathFillBounds = box
        #expect(throws: WarpSurface.Failure.initialFill) { try surface.bend(shape) }
    }
}
