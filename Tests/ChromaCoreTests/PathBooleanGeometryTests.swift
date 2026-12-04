import ChromaCore
import CoreGraphics
import Testing

@Suite struct PathBooleanGeometryTests {
    private let canvas = CGRect(x: 0, y: 0, width: 64, height: 64)

    private func rectangle(_ r: CGRect, operation: PathOperation? = nil, reversed: Bool = false) -> Subpath {
        let points = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                      CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        return Subpath(anchors: (reversed ? Array(points.reversed()) : points).map { PathAnchor($0) },
                       isClosed: true, operation: operation)
    }

    @Test(arguments: [PathOperation.combine, .subtract, .intersect, .exclude])
    func rectanglesMatchOrderedMembershipAndAnalyticArea(operation: PathOperation) {
        let a = CGRect(x: 5, y: 6, width: 20, height: 20)
        let b = CGRect(x: 17, y: 10, width: 20, height: 20)
        let path = VectorPath(name: "Rectangles", subpaths: [rectangle(a), rectangle(b, operation: operation, reversed: true)])
        let result = path.filledPath(in: canvas)
        var covered = 0
        var mismatches = 0
        for y in 0..<64 {
            for x in 0..<64 {
                let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let inA = a.contains(p), inB = b.contains(p)
                let expected: Bool = switch operation {
                case .combine: inA || inB
                case .subtract: inA && !inB
                case .intersect: inA && inB
                case .exclude: inA != inB
                }
                let actual = result.contains(p)
                if actual { covered += 1 }
                if actual != expected { mismatches += 1 }
            }
        }
        #expect(mismatches == 0)
        let expectedArea: Int = switch operation {
        case .combine: 672
        case .subtract: 272
        case .intersect: 128
        case .exclude: 544
        }
        #expect(covered == expectedArea)
    }

    @Test func circlesKeepTheirCurvesAndAnalyticIntersection() throws {
        func circle(centerX x: Double, operation: PathOperation?) -> Subpath {
            let y = 25.0, r = 16.0, k = r * 4 * (sqrt(2.0) - 1) / 3
            return Subpath(anchors: [
                PathAnchor(CGPoint(x: x + r, y: y), in: CGPoint(x: x + r, y: y - k), out: CGPoint(x: x + r, y: y + k)),
                PathAnchor(CGPoint(x: x, y: y + r), in: CGPoint(x: x + k, y: y + r), out: CGPoint(x: x - k, y: y + r)),
                PathAnchor(CGPoint(x: x - r, y: y), in: CGPoint(x: x - r, y: y + k), out: CGPoint(x: x - r, y: y - k)),
                PathAnchor(CGPoint(x: x, y: y - r), in: CGPoint(x: x - k, y: y - r), out: CGPoint(x: x + k, y: y - r))
            ], isClosed: true, operation: operation)
        }
        let outline = try #require(CubicOutline(subpaths: [circle(centerX: 23, operation: nil),
                                                          circle(centerX: 39, operation: .intersect)]))
        var curves = 0
        outline.cgPath.applyWithBlock { if $0.pointee.type == .addCurveToPoint { curves += 1 } }
        #expect(curves > 0)
        let shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: .white)
        let pixels = ShapeRenderer.render(shape, colorSpace: CGColorSpaceCreateDeviceRGB(), format: .rgba32f)
        var area = 0.0
        for y in 0..<64 {
            for x in 0..<64 { area += Double(pixels.pixel(atDocument: IntPoint(x: x, y: y)).w) }
        }
        let expected = 2 * 16.0 * 16.0 * acos(0.5) - 8 * sqrt(3.0 * 16.0 * 16.0)
        #expect(abs(area - expected) < 2)
    }

    @Test func holesEmptyComponentsAndSelfIntersections() {
        let outside = CGRect(x: 4, y: 5, width: 38, height: 32)
        let hole = CGRect(x: 10, y: 9, width: 21, height: 18)
        for rule in [PathComponentFillRule.winding, .evenOdd] {
            var outer = rectangle(outside, operation: .combine)
            outer.fillRule = rule
            let ring = VectorPath(name: "Ring", subpaths: [outer, rectangle(hole, reversed: rule == .winding)])
            #expect(ring.filledPath(in: canvas).contains(CGPoint(x: 6, y: 8)))
            #expect(!ring.filledPath(in: canvas).contains(CGPoint(x: 15, y: 15)))
        }

        let bow = Subpath(anchors: [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10),
                                    CGPoint(x: 0, y: 10), CGPoint(x: 10, y: 0)].map { PathAnchor($0) },
                          operation: .combine)
        var path = VectorPath(name: "Bow", subpaths: [bow])
        #expect(path.filledPath(in: canvas).contains(CGPoint(x: 4, y: 2)))
        #expect(path.filledPath(in: canvas).contains(CGPoint(x: 4, y: 8)))
        path.subpaths.append(Subpath(anchors: [PathAnchor(CGPoint(x: 3, y: 2))], operation: .intersect))
        #expect(path.filledPath(in: canvas).isEmpty)

        path.subpaths = [rectangle(outside), rectangle(outside, operation: .exclude, reversed: true)]
        #expect(path.filledPath(in: canvas).isEmpty)
        path.subpaths = [rectangle(outside), rectangle(outside.offsetBy(dx: outside.width, dy: 0), operation: .intersect)]
        #expect(path.filledPath(in: canvas).isEmpty)
    }

    @Test func validatesBooleanGeometryAtTheAnchorAndCoordinateLimits() {
        let anchors = [PathAnchor](repeating: PathAnchor(.zero), count: CubicOutline.elementLimit)
        let contour = Subpath(anchors: anchors, isClosed: true, operation: .combine)
        #expect(CubicOutline(subpaths: [contour])?.cgPath.isEmpty == true)
        #expect(CubicOutline(subpaths: [contour, Subpath(anchors: [PathAnchor(.zero)])]) == nil)
        let huge = rectangle(CGRect(x: 1e300, y: 1e300, width: 1e299, height: 1e299), operation: .combine)
        let path = VectorPath(name: "Huge", subpaths: [huge])
        #expect(path.filledPath(in: canvas).isEmpty)
        let far = rectangle(CGRect(x: 900_000_000, y: 900_000_000, width: 100, height: 100), operation: .combine)
        let farPath = VectorPath(name: "Far", subpaths: [far])
        #expect(farPath.filledPath(in: canvas).contains(CGPoint(x: 900_000_050, y: 900_000_050)))
    }

    @Test func combineRemovesACoincidentStrokeSeam() throws {
        let left = rectangle(CGRect(x: 2, y: 2, width: 14, height: 22))
        let right = rectangle(CGRect(x: 16, y: 2, width: 14, height: 22), operation: .combine)
        let outline = try #require(CubicOutline(subpaths: [left, right]))
        let shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: nil, stroke: .white, strokeWidth: 4)
        let pixels = ShapeRenderer.render(shape, colorSpace: CGColorSpaceCreateDeviceRGB(), format: .rgba8)
        #expect(pixels.pixel(atDocument: IntPoint(x: 16, y: 10)).w == 0)
        #expect(pixels.pixel(atDocument: IntPoint(x: 2, y: 10)).w == 1)
    }

    /// Each of several subtractions in a row takes its whole area, where they overlap too.
    @Test(arguments: [false, true]) func consecutiveSubtractionsEachTakeTheirArea(startsFilled: Bool) {
        let base = CGRect(x: 2, y: 2, width: 60, height: 60)
        let holes = [CGRect(x: 10, y: 10, width: 20, height: 20), CGRect(x: 20, y: 20, width: 20, height: 20), CGRect(x: 44, y: 8, width: 10, height: 10)]
        let path = VectorPath(name: "Holes", subpaths: (startsFilled ? [] : [rectangle(base)]) + holes.map { rectangle($0, operation: .subtract) })
        let area = path.filledPath(in: canvas)
        var misses = 0
        for y in 0..<64 {
            for x in 0..<64 {
                let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let expected = (startsFilled || base.contains(p)) && !holes.contains { $0.contains(p) }
                if area.contains(p) != expected { misses += 1 }
            }
        }
        #expect(misses == 0)
    }

    @Test func leadingSubtractAndMixedOperationsRespectOrder() {
        let a = CGRect(x: 6, y: 6, width: 30, height: 22)
        let b = CGRect(x: 11, y: 8, width: 20, height: 11)
        let c = CGRect(x: 3, y: 3, width: 38, height: 26)
        let d = CGRect(x: 23, y: 7, width: 19, height: 11)
        var source = VectorPath(name: "Ordered", subpaths: [
            rectangle(a, operation: .subtract), rectangle(b, operation: .combine),
            rectangle(c, operation: .intersect), rectangle(d, operation: .exclude)
        ])
        for initiallyCovered in [true, false] {
            source.initialFill = initiallyCovered
            let area = source.filledPath(in: canvas)
            var misses = 0
            for y in 0..<64 {
                for x in 0..<64 {
                    let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                    let expected = (((initiallyCovered && !a.contains(p)) || b.contains(p)) && c.contains(p)) != d.contains(p)
                    if area.contains(p) != expected { misses += 1 }
                }
            }
            #expect(misses == 0)
        }
    }

    @Test(arguments: StrokeAlignment.allCases)
    func strokeTracksOnlyTheResolvedEdges(alignment: StrokeAlignment) throws {
        let outer = CGRect(x: 8, y: 8, width: 36, height: 36)
        let inner = CGRect(x: 18, y: 18, width: 16, height: 16)
        let outline = try #require(CubicOutline(subpaths: [rectangle(outer), rectangle(inner, operation: .subtract)]))
        var shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: nil, stroke: .white, strokeWidth: 4)
        shape.strokeAlignment = alignment
        shape.antialiased = false
        let pixels = ShapeRenderer.render(shape, colorSpace: CGColorSpaceCreateDeviceRGB(), format: .rgba8)
        #expect((pixels.pixel(atDocument: IntPoint(x: 17, y: 26)).w > 0) == (alignment != .outside))
        #expect((pixels.pixel(atDocument: IntPoint(x: 18, y: 26)).w > 0) == (alignment != .inside))
        #expect(pixels.pixel(atDocument: IntPoint(x: 24, y: 26)).w == 0)
    }
}
