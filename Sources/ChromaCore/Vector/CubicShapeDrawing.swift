import CoreGraphics

/// Paint geometry in shape space, before the layer transform. Boolean strokes follow the resolved boundary.
struct CubicShapeDrawing {
    let fill: CGPath?
    let stroke: CGPath?

    init(_ outline: CubicOutline, shape: ShapeContent) {
        let domain = shape.initialPathFillBounds
        let path = outline.drawing(initialFill: domain)
        fill = (shape.fill?.a ?? 0) > 0 ? path : nil
        guard (shape.stroke?.a ?? 0) > 0, shape.strokeWidth.isFinite, shape.strokeWidth > 0 else {
            stroke = nil
            return
        }

        func stroked(_ path: CGPath, width: Double) -> CGPath {
            ShapeRenderer.strokeOutline(path, width: width, closed: false)
        }

        if outline.usesBooleanGeometry || domain != nil {
            stroke = outline.cachedStroke(domain: domain, width: shape.strokeWidth, alignment: shape.strokeAlignment) {
                if shape.strokeAlignment == .center { return stroked(path, width: shape.strokeWidth) }
                let wide = stroked(path, width: shape.strokeWidth * 2)
                return shape.strokeAlignment == .inside
                    ? wide.intersection(path, using: .winding)
                    : wide.subtracting(path, using: .winding)
            }
        } else if shape.strokeAlignment == .center {
            stroke = stroked(path, width: shape.strokeWidth)
        } else {
            let closed = CubicOutline.cgPath(for: outline.subpaths.filter(\.isClosed))
            guard !closed.isEmpty else {
                stroke = stroked(path, width: shape.strokeWidth)
                return
            }
            let open = CubicOutline.cgPath(for: outline.subpaths.filter { !$0.isClosed })
            let centered = stroked(open, width: shape.strokeWidth)
            let wide = stroked(closed, width: shape.strokeWidth * 2)
            let aligned = shape.strokeAlignment == .inside
                ? wide.intersection(closed, using: .winding)
                : wide.subtracting(closed, using: .winding)
            stroke = centered.isEmpty ? aligned : aligned.union(centered, using: .winding)
        }
    }

    func bounds(applying transform: CGAffineTransform) -> CGRect {
        var t = transform
        func box(_ path: CGPath?) -> CGRect {
            guard let path, let transformed = path.copy(using: &t) else { return .null }
            return transformed.boundingBoxOfPath
        }
        return box(fill).union(box(stroke))
    }

    func draw(_ shape: ShapeContent, in ctx: CGContext, colorSpace: CGColorSpace) {
        if let fill, let color = shape.fill {
            ctx.setFillColor(color.cgColor(in: colorSpace))
            ctx.fill(fill, using: .winding, antialiased: shape.antialiased)
        }
        if let stroke, let color = shape.stroke {
            ctx.setFillColor(color.cgColor(in: colorSpace))
            ctx.fill(stroke, using: .winding, antialiased: shape.antialiased)
        }
    }
}
