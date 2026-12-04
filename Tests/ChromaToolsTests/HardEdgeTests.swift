@testable import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Testing

/// Without antialiasing a pixel is filled when its center is inside the outline.
@MainActor @Suite struct HardEdgeTests {
    private static let rect = CGRect(x: 20.3, y: 18.7, width: 23.1, height: 17.2)

    nonisolated private static func curve() -> ShapeKind {
        let outer = Subpath(anchors: [
            PathAnchor(CGPoint(x: 12.2, y: 14.1), out: CGPoint(x: 30.3, y: -4.8)),
            PathAnchor(CGPoint(x: 49.6, y: 20.4), in: CGPoint(x: 44.1, y: 3.3), out: CGPoint(x: 53.2, y: 45.7)),
            PathAnchor(CGPoint(x: 17.8, y: 44.9), in: CGPoint(x: 33.4, y: 61.2))
        ])
        let hole = Subpath(anchors: [PathAnchor(CGPoint(x: 26.1, y: 21.3)), PathAnchor(CGPoint(x: 36.9, y: 24.2)),
                                     PathAnchor(CGPoint(x: 28.4, y: 34.7))], operation: .subtract)
        return .cubicPath(CubicOutline(subpaths: [outer, hole])!)
    }

    /// `CGPath.contains` leaves an open contour open, while filling closes it.
    private static func closed(_ path: CGPath) -> CGPath {
        let closed = CGMutablePath()
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                if !closed.isEmpty { closed.closeSubpath() }
                closed.move(to: points[0])
            case .addLineToPoint: closed.addLine(to: points[0])
            case .addQuadCurveToPoint: closed.addQuadCurve(to: points[1], control: points[0])
            case .addCurveToPoint: closed.addCurve(to: points[2], control1: points[0], control2: points[1])
            case .closeSubpath: closed.closeSubpath()
            @unknown default: break
            }
        }
        if !closed.isEmpty { closed.closeSubpath() }
        return closed
    }

    nonisolated private static func openContours() -> ShapeKind {
        .cubicPath(CubicOutline(subpaths: [11.3, 36.2].map { x in
            Subpath(anchors: [CGPoint(x: x, y: 9.4), CGPoint(x: x + 18.7, y: 24.6), CGPoint(x: x + 2.1, y: 47.2)].map { PathAnchor($0) }, isClosed: false)
        })!)
    }

    nonisolated private static let kinds: [ShapeKind] = [
        .ellipse, .rectangle(cornerRadius: 4), .polygon(sides: 5, starInset: 0.5), .line(arrowStart: true, arrowEnd: true), curve(), openContours()
    ]

    @Test(arguments: kinds, [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f])
    func aShapeFillsThePixelsWhoseCentersAreInside(kind: ShapeKind, format: PixelFormat) {
        var shape = ShapeContent(kind: kind, rect: Self.rect, fill: .black)
        shape.antialiased = false
        shape.transform = CGAffineTransform(translationX: 2.1, y: 1.4).rotated(by: 0.11)
        let outline = Self.closed(ShapeRenderer.path(of: shape))
        compare(shape, format: format, ignoring: outline) { outline.contains($0, using: .winding) ? 1 : 0 }
    }

    @Test(arguments: [StrokeAlignment.inside, .center, .outside], [1.0, 0.5])
    func aStrokeFillsItsOwnSideOfTheOutline(alignment: StrokeAlignment, fillAlpha: Double) {
        for kind in [ShapeKind.ellipse, Self.curve()] {
            var shape = ShapeContent(kind: kind, rect: Self.rect, fill: RGBA(r: 1, g: 0, b: 0, a: Float(fillAlpha)))
            shape.stroke = RGBA(r: 0, g: 0, b: 1)
            shape.strokeWidth = 3
            shape.strokeAlignment = alignment
            shape.antialiased = false
            let outline = ShapeRenderer.path(of: shape)
            let stroke = outline.copy(strokingWithWidth: alignment == .center ? 3 : 6, lineCap: .butt, lineJoin: .miter, miterLimit: 4)
            compare(shape, format: .rgba8, ignoring: outline, stroke) { center in
                let inside = outline.contains(center, using: .winding)
                let stroked = stroke.contains(center, using: .winding) && (alignment == .center || inside == (alignment == .inside))
                return stroked ? 1 : inside ? Float(fillAlpha) : 0
            }
        }
    }

    @Test func aStrokeThinnerThanAPixelHasNoGaps() {
        for kind in [ShapeKind.line(arrowStart: false, arrowEnd: false), .path([CGPoint(x: 10.6, y: 5), CGPoint(x: 14.2, y: 45)], closed: false)] {
            var shape = ShapeContent(kind: kind, rect: CGRect(x: 10.6, y: 5, width: 3.6, height: 40), fill: nil, stroke: .black, strokeWidth: 0.2)
            shape.antialiased = false
            for scale in [1.0, 2] {
                shape.transform = CGAffineTransform(scaleX: scale, y: scale)
                let raster = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: .rgba8)
                for y in Int(5 * scale) + 1..<Int(45 * scale) - 1 {
                    let filled = (0..<60).filter { raster.pixel(atDocument: IntPoint(x: $0, y: y)).w > 0 }
                    #expect((1...2).contains(filled.count), "row \(y): \(filled)")
                }
            }
        }
    }

    @Test func selectionsAndFilledPathsFollowTheSameRule() {
        let canvas = IntSize(width: 64, height: 64)
        let ellipse = CGPath(ellipseIn: Self.rect, transform: nil)
        let selection = SelectionOps.ellipse(Self.rect, canvas: canvas, antiAlias: false)
        // A star drawn in one stroke has a hole in the middle for even-odd filling.
        let star = (0..<5).map { i in
            let angle = Double(i) * 4 * .pi / 5 + 0.1
            return CGPoint(x: 31.3 + 20.2 * cos(angle), y: 30.6 + 20.2 * sin(angle))
        }
        let starPath = CGMutablePath()
        starPath.addLines(between: star)
        starPath.closeSubpath()
        let lasso = SelectionOps.polygon(star, canvas: canvas, antiAlias: false)
        for y in 0..<64 {
            for x in 0..<64 {
                let center = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                #expect(selection.mask.value(x, y) == (ellipse.contains(center) ? 1 : 0))
                #expect(lasso.mask.value(x, y) == (starPath.contains(center, using: .evenOdd) ? 1 : 0))
            }
        }
        #expect(lasso.mask.value(31, 30) == 0)

        for format in [PixelFormat.rgba8, .rgba16u] {
            let layer = Layer(name: "Pixels", content: .pixels(RasterContent(format: format)))
            let ctx = SelectionTestContext(Document(size: canvas, pixelFormat: format, layers: [layer]))
            let path = VectorPath(name: "Star", subpaths: [Subpath(anchors: star.map { PathAnchor($0) })])
            PathOps.fill(path, in: ctx, color: .black, opacity: 1, blendMode: .normal, antiAlias: false)
            guard let raster = ctx.document.activeLayer?.raster else { Issue.record("No pixels"); return }
            for y in 0..<64 {
                for x in 0..<64 {
                    let inside = starPath.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5), using: .winding)
                    #expect(raster.pixel(atDocument: IntPoint(x: x, y: y)).w == (inside ? 1 : 0))
                }
            }
        }
    }

    /// Centers this close to an edge can fall on either side of its flattened curve.
    private func compare(_ shape: ShapeContent, format: PixelFormat, ignoring edges: CGPath..., alpha: (CGPoint) -> Float) {
        let edges = edges.map { $0.copy(strokingWithWidth: 0.05, lineCap: .butt, lineJoin: .miter, miterLimit: 4) }
        let raster = ShapeRenderer.render(shape, colorSpace: ColorProfile.sRGB.cgColorSpace, format: format)
        var filled = 0, wrong: [IntPoint] = []
        for y in -10..<80 {
            for x in -10..<80 {
                let center = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                if edges.contains(where: { $0.contains(center) }) { continue }
                let expected = alpha(center)
                if expected > 0 { filled += 1 }
                if abs(raster.pixel(atDocument: IntPoint(x: x, y: y)).w - expected) > 0.005 { wrong.append(IntPoint(x: x, y: y)) }
            }
        }
        #expect(filled > 40)
        #expect(wrong.isEmpty, "\(wrong.map { "\($0.x),\($0.y): \(raster.pixel(atDocument: $0).w)" })")
    }
}
