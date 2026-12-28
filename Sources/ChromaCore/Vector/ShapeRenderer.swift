// CONTRACT. CoreGraphics rasterization of shape layers.
import CoreGraphics
import Foundation

/// Rasterizes `ShapeContent`.
///
/// Geometry rules:
/// - `transform` maps document points to document points (applied to the geometry built from `rect`).
/// - Rectangles, ellipses and polygons fill `rect`; polygons start with a vertex at the top center.
///   `starInset` is the fraction (0…0.99) by which star valleys move toward the center.
/// - `.line` runs from `rect.origin` to `rect.origin + rect.size` (size may be negative). It is drawn as a
///   solid bar `strokeWidth` wide in `stroke ?? fill`, with arrowheads sized from the width; its
///   `path(of:)` is that outline. Stroke alignment doesn't apply to lines or open paths (always centered).
public enum ShapeRenderer {
    static let miterLimit: CGFloat = 4

    public static func render(_ shape: ShapeContent, colorSpace: CGColorSpace) -> RasterContent {
        render(shape, colorSpace: colorSpace, format: .rgba16f)
    }

    /// Rasterizes into the destination document's tile format.
    public static func render(_ shape: ShapeContent, colorSpace: CGColorSpace, format: PixelFormat) -> RasterContent {
        render(shape, colorSpace: colorSpace, format: format, retaining: nil)
    }

    package static func render(_ shape: ShapeContent, colorSpace: CGColorSpace, format: PixelFormat,
                               retaining baseline: RasterContent?) -> RasterContent {
        checkedRender(shape, colorSpace: colorSpace, format: format, retaining: baseline)
            ?? RasterContent(format: format)
    }

    /// Returns nil when the painted bounds or cache allocation cannot be represented.
    package static func checkedRender(_ shape: ShapeContent, colorSpace: CGColorSpace, format: PixelFormat,
                                      retaining baseline: RasterContent? = nil,
                                      maximumArea: Int = .max) -> RasterContent? {
        let space = format == .rgba32f ? VectorDrawing.float32DrawingSpace(colorSpace) : colorSpace
        guard let drawing = drawing(shape, colorSpace: space) else { return RasterContent(format: format) }
        guard let r = drawing.rasterBounds(padding: 1), r.area <= maximumArea else { return nil }
        if format == .rgba16u {
            return Exact16VectorRasterizer.render(in: r, colorSpace: colorSpace, retaining: baseline, drawing.draw)
                ?? baseline
        }
        if format == .rgba32f {
            return drawing.rasterizingFloat32(in: r, colorSpace: space)
        }
        return drawing.rasterizing(in: r, colorSpace: space, format: format)
    }

    /// Whether `render` leaves the shape empty because what it paints, with the stroke as wide as it is drawn, doesn't fit
    /// a layer.
    package static func isTooLarge(_ shape: ShapeContent, colorSpace: CGColorSpace) -> Bool {
        drawing(shape, colorSpace: colorSpace).map { $0.rasterBounds(padding: 1) == nil } ?? false
    }

    static func drawing(_ shape: ShapeContent, colorSpace: CGColorSpace, previewScale: CGFloat = 1) -> VectorDrawing? {
        var shape = shape
        shape.strokeWidth = drawnStrokeWidth(shape, previewScale: previewScale)
        let cubic: CubicShapeDrawing?
        let bounds: CGRect?
        if case .cubicPath(let outline) = shape.kind {
            let drawing = CubicShapeDrawing(outline, shape: shape)
            cubic = drawing
            bounds = validBounds(drawing.bounds(applying: shape.transform))
        } else {
            cubic = nil
            bounds = inkBounds(of: shape)
        }
        guard let bounds else { return nil }
        return VectorDrawing(bounds: bounds) { [shape] ctx in
            ctx.setAllowsAntialiasing(true)
            ctx.concatenate(shape.transform)
            if let cubic { cubic.draw(shape, in: ctx, colorSpace: colorSpace) }
            else { draw(shape, in: ctx, colorSpace: colorSpace) }
        }
    }

    /// The stroke's width in the shape's own space, as it is drawn.
    private static func drawnStrokeWidth(_ shape: ShapeContent, previewScale: CGFloat = 1) -> Double {
        guard !shape.antialiased, shape.strokeWidth > 0 else { return shape.strokeWidth }
        // Between pixel centers a thinner stroke would leave gaps or disappear.
        let scale = abs(shape.transform.a * shape.transform.d - shape.transform.b * shape.transform.c).squareRoot() * previewScale
        return scale > 0 ? max(shape.strokeWidth, 1 / scale) : shape.strokeWidth
    }

    /// The farthest a curved shape's stroke can paint outside the box around its control points, in document pixels.
    /// It needs only the style, and is never too small.
    package static func strokeReach(of shape: ShapeContent) -> CGSize {
        guard shape.stroke != nil, shape.strokeWidth > 0 else { return .zero }
        // Half of what is stroked, out to the tip of the sharpest corner. An outside stroke is cut from one twice as wide.
        let reach = drawnStrokeWidth(shape) * miterLimit * (shape.strokeAlignment == .outside ? 1 : 0.5)
        let t = shape.transform
        return CGSize(width: reach * hypot(t.a, t.c), height: reach * hypot(t.b, t.d))
    }

    /// The shape's outline path in document coordinates (transform applied).
    public static func path(of shape: ShapeContent) -> CGPath {
        var t = shape.transform
        return geometry(of: shape).copy(using: &t) ?? geometry(of: shape)
    }

    /// Bounds of everything `render` paints, in document coordinates; nil when nothing paints.
    public static func inkBounds(of shape: ShapeContent) -> CGRect? {
        if case .cubicPath(let outline) = shape.kind {
            return validBounds(CubicShapeDrawing(outline, shape: shape).bounds(applying: shape.transform))
        }
        var t = shape.transform
        func box(_ p: CGPath) -> CGRect { (p.copy(using: &t) ?? p).boundingBoxOfPath }
        var r = CGRect.null
        if case .line = shape.kind {
            guard shape.stroke ?? shape.fill != nil else { return nil }
            let p = lineOutline(shape)
            if !p.isEmpty { r = box(p) }
        } else {
            let base = geometry(of: shape)
            guard !base.isEmpty else { return nil }
            if shape.fill != nil { r = r.union(box(base)) }
            if shape.stroke != nil, shape.strokeWidth > 0 {
                switch effectiveAlignment(shape) {
                case .inside: r = r.union(box(base))
                case .center: r = r.union(box(strokeOutline(base, width: shape.strokeWidth, closed: isClosed(shape))))
                case .outside: r = r.union(box(strokeOutline(base, width: shape.strokeWidth * 2, closed: true)))
                }
            }
        }
        return validBounds(r)
    }

    private static func validBounds(_ r: CGRect) -> CGRect? {
        guard !r.isNull, !r.isEmpty, r.minX.isFinite, r.minY.isFinite, r.maxX.isFinite, r.maxY.isFinite else { return nil }
        return r
    }

    // MARK: Geometry

    /// Untransformed geometry: the fill outline (for lines, the bar + arrowheads outline).
    static func geometry(of shape: ShapeContent) -> CGPath {
        switch shape.kind {
        case .line: return lineOutline(shape)
        default: return basePath(shape)
        }
    }

    static func isClosed(_ shape: ShapeContent) -> Bool {
        switch shape.kind {
        case .line: false
        case .path(_, let closed): closed
        default: true
        }
    }

    static func effectiveAlignment(_ shape: ShapeContent) -> StrokeAlignment {
        isClosed(shape) ? shape.strokeAlignment : .center
    }

    static func basePath(_ shape: ShapeContent) -> CGPath {
        let rect = shape.rect.standardized
        switch shape.kind {
        case .rectangle(let radius):
            guard rect.width > 0, rect.height > 0 else { return CGMutablePath() }
            let rr = clamp(CGFloat(radius), 0, min(rect.width, rect.height) / 2)
            return rr > 0 ? CGPath(roundedRect: rect, cornerWidth: rr, cornerHeight: rr, transform: nil) : CGPath(rect: rect, transform: nil)
        case .ellipse:
            guard rect.width > 0, rect.height > 0 else { return CGMutablePath() }
            return CGPath(ellipseIn: rect, transform: nil)
        case .polygon(let sides, let inset):
            guard rect.width > 0, rect.height > 0 else { return CGMutablePath() }
            return CGPath.polygon(in: rect, sides: sides, starInset: inset)
        case .line:
            let p = CGMutablePath()
            p.move(to: shape.rect.origin)
            p.addLine(to: CGPoint(x: shape.rect.origin.x + shape.rect.size.width, y: shape.rect.origin.y + shape.rect.size.height))
            return p
        case .path(let points, let closed):
            let p = CGMutablePath()
            guard points.count >= 2 else { return p }
            p.addLines(between: points)
            if closed { p.closeSubpath() }
            return p
        case .cubicPath(let outline):
            return outline.drawing(initialFill: shape.initialPathFillBounds)
        }
    }

    static func strokeOutline(_ path: CGPath, width: Double, closed: Bool) -> CGPath {
        path.copy(strokingWithWidth: CGFloat(width), lineCap: .butt, lineJoin: .miter, miterLimit: miterLimit)
    }

    /// Arrowhead width and length for a line of `strokeWidth`.
    public static func arrowSize(strokeWidth: Double) -> (width: CGFloat, length: CGFloat) {
        let w = CGFloat(max(strokeWidth, 1))
        return (max(w * 3, 8), max(w * 3, 8))
    }

    /// Bar + arrowheads as one consistently wound outline (so nonzero filling never cancels overlaps).
    static func lineOutline(_ shape: ShapeContent) -> CGPath {
        guard case .line(let arrowStart, let arrowEnd) = shape.kind else { return CGMutablePath() }
        let a = shape.rect.origin
        let b = CGPoint(x: a.x + shape.rect.size.width, y: a.y + shape.rect.size.height)
        let len = (b - a).length
        let p = CGMutablePath()
        guard len > 1e-6 else { return p }
        let d = CGPoint(x: (b.x - a.x) / len, y: (b.y - a.y) / len)
        let n = CGPoint(x: -d.y, y: d.x)
        let hw = CGFloat(max(shape.strokeWidth, 0.5)) / 2
        let (aw, al) = arrowSize(strokeWidth: shape.strokeWidth)
        // Shorten the bar into each arrowhead (not past its tip) so it doesn't poke out.
        let startInset = arrowStart ? min(al * 0.5, len / 2) : 0
        let endInset = arrowEnd ? min(al * 0.5, len / 2) : 0
        let s = a + d * startInset, e = b - d * endInset
        // Each subpath runs: left side forward, right side back (same winding for all).
        p.addLines(between: [s + n * hw, e + n * hw, e - n * hw, s - n * hw])
        p.closeSubpath()
        if arrowEnd {
            let base = b - d * min(al, len)
            p.addLines(between: [base + n * (aw / 2), b, base - n * (aw / 2)])
            p.closeSubpath()
        }
        if arrowStart {
            let base = a + d * min(al, len)
            p.addLines(between: [a, base + n * (aw / 2), base - n * (aw / 2)])
            p.closeSubpath()
        }
        return p
    }

    // MARK: Drawing

    static func draw(_ shape: ShapeContent, in ctx: CGContext, colorSpace: CGColorSpace) {
        if case .line = shape.kind {
            guard let color = shape.stroke ?? shape.fill else { return }
            ctx.setFillColor(color.cgColor(in: colorSpace))
            ctx.fill(lineOutline(shape), using: .winding, antialiased: shape.antialiased)
            return
        }
        let base = basePath(shape)
        guard !base.isEmpty else { return }
        let width = CGFloat(shape.strokeWidth)
        let stroke = width > 0 ? shape.stroke : nil
        let alignment = effectiveAlignment(shape)
        ctx.setLineJoin(.miter)
        ctx.setMiterLimit(miterLimit)
        ctx.setLineCap(.butt)

        func fill() {
            guard let f = shape.fill, isClosed(shape) || pointsCount(shape) > 2 else { return }
            ctx.setFillColor(f.cgColor(in: colorSpace))
            ctx.fill(base, using: .winding, antialiased: shape.antialiased)
        }
        func strokePath(_ lineWidth: CGFloat, color: RGBA) {
            ctx.addPath(base)
            ctx.setLineWidth(lineWidth)
            ctx.setStrokeColor(color.cgColor(in: colorSpace))
            ctx.strokePath()
        }

        guard let s = stroke else { fill(); return }
        if !shape.antialiased {
            fill()
            let outline = strokeOutline(base, width: alignment == .center ? width : width * 2, closed: isClosed(shape))
            ctx.setFillColor(s.cgColor(in: colorSpace))
            HardEdges.fill([outline, base], in: ctx) {
                $0[0] != 0 && (alignment == .center || ($0[1] != 0) == (alignment == .inside))
            }
            return
        }
        switch alignment {
        case .center:
            fill()
            strokePath(width, color: s)
        case .inside:
            fill()
            ctx.saveGState()
            ctx.addPath(base)
            ctx.clip(using: .winding)
            strokePath(width * 2, color: s)
            ctx.restoreGState()
        case .outside:
            if let f = shape.fill, f.a >= 1 {
                // Opaque fill hides the inner half of a doubled stroke: no clip seam at the edge.
                strokePath(width * 2, color: s)
                fill()
            } else {
                fill()
                ctx.saveGState()
                let outer = base.boundingBoxOfPath.insetBy(dx: -width * 2 - 4, dy: -width * 2 - 4)
                ctx.addRect(outer)
                ctx.addPath(base)
                ctx.clip(using: .evenOdd)
                strokePath(width * 2, color: s)
                ctx.restoreGState()
            }
        }
    }

    private static func pointsCount(_ shape: ShapeContent) -> Int {
        if case .path(let pts, _) = shape.kind { return pts.count }
        return 0
    }
}

extension CGPath {
    /// A regular polygon (or star when `starInset > 0`) inscribed in `rect`, first vertex at top center.
    static func polygon(in rect: CGRect, sides: Int, starInset: Double) -> CGPath {
        let n = clamp(sides, 3, 100)
        let inset = CGFloat(clamp(starInset, 0, 0.99))
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let rx = rect.width / 2, ry = rect.height / 2
        let p = CGMutablePath()
        let steps = inset > 0 ? n * 2 : n
        for i in 0..<steps {
            let angle = -CGFloat.pi / 2 + CGFloat(i) * 2 * .pi / CGFloat(steps)
            let k: CGFloat = (inset > 0 && i % 2 == 1) ? 1 - inset : 1
            let pt = CGPoint(x: c.x + cos(angle) * rx * k, y: c.y + sin(angle) * ry * k)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}
