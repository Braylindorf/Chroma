import CoreGraphics
import simd

/// Bends editable outlines. The curves are fitted as closely as perspective's (`ShapeProjection`).
extension WarpSurface {
    package enum Failure: Error { case initialFill, outside, outlineLimit }

    /// The shape with its outline bent, in document pixels.
    package func bend(_ shape: ShapeContent) throws(Failure) -> ShapeContent {
        guard shape.initialPathFillBounds == nil else { throw .initialFill }
        let contours: [Subpath]
        if case .cubicPath(let outline) = shape.kind {
            contours = outline.subpaths
        } else {
            contours = CubicOutline.contours(of: ShapeRenderer.geometry(of: shape))
        }
        let placed = VectorPath(name: "", subpaths: contours).applying(shape.transform).subpaths
        guard let outline = CubicOutline(subpaths: try bend(placed)) else { throw .outlineLimit }
        return shape.replacingOutline(with: outline)
    }

    /// The mask with its outline bent, in document pixels.
    package func bend(_ mask: VectorMask) throws(Failure) -> VectorMask {
        guard !mask.path.isEmpty else { return mask }
        guard var outline = mask.outline else { throw .outlineLimit }
        outline.subpaths = try bend(outline.subpaths)
        guard var bent = mask.replacingOutline(with: outline) else { throw .outlineLimit }
        bent.adjustments = mask.adjustments.scaled(by: featherScale(at: mask.bounds))
        return bent
    }

    package func bend(_ contours: [Subpath]) throws(Failure) -> [Subpath] {
        let around = VectorPath.cgPath(for: contours).boundingBoxOfPath
        guard around.isNull || reachable.insetBy(dx: -1e-6, dy: -1e-6).contains(around) else { throw .outside }
        var remaining = CubicOutline.elementLimit
        return try contours.map { contour throws(Failure) in try bend(contour, &remaining) }
    }

    private func bend(_ contour: Subpath, _ remaining: inout Int) throws(Failure) -> Subpath {
        guard let first = contour.anchors.first else { return contour }
        func place(_ point: CGPoint) -> SIMD2<Double> {
            SIMD2((point.x - source.minX) / source.width, (point.y - source.minY) / source.height)
        }
        /// A point with nothing beside it still has handles, which turn and stretch with the surface.
        func carried(_ anchor: PathAnchor) -> PathAnchor {
            let uv = place(anchor.point), (p, du, dv) = jet(uv)
            func handle(_ point: CGPoint) -> CGPoint {
                let d = place(point) - uv
                return Self.point(p + du * d.x + dv * d.y)
            }
            return PathAnchor(Self.point(p), in: handle(anchor.inHandle), out: handle(anchor.outHandle), kind: anchor.kind)
        }
        var anchors = [carried(first)]
        let closes = contour.isClosed && contour.anchors.count > 1
        let limit = remaining + (closes ? 1 : 0)
        guard anchors.count <= limit else { throw .outlineLimit }
        for index in 0..<(closes ? contour.anchors.count : contour.anchors.count - 1) {
            let from = contour.anchors[index], to = contour.anchors[(index + 1) % contour.anchors.count]
            var controls = [place(from.point), place(from.outHandle), place(to.inHandle), place(to.point)]
            let isStraight = !from.hasOutHandle && !to.hasInHandle
            if isStraight {
                // It may have to bend, so it is taken at an even pace.
                controls[1] = controls[0] + (controls[3] - controls[0]) / 3
                controls[2] = controls[3] - (controls[3] - controls[0]) / 3
            }
            let count = anchors.count
            try append(Segment(controls[0], controls[1], controls[2], controls[3]), endingAt: carried(to), to: &anchors, limit: limit)
            if isStraight, anchors.count == count + 1, Self.isStraight(anchors[count - 1], anchors[count]) {
                anchors[count - 1].outHandle = anchors[count - 1].point
                anchors[count].inHandle = anchors[count].point
            }
        }
        if closes, let closure = anchors.popLast() { anchors[0].inHandle = closure.inHandle }
        for index in anchors.indices where anchors[index].kind == .smooth && !CubicOutline.isSmooth(anchors[index]) {
            anchors[index].kind = .corner
        }
        remaining -= anchors.count
        return Subpath(anchors: anchors, isClosed: contour.isClosed, operation: contour.operation, fillRule: contour.fillRule)
    }

    private static func isStraight(_ from: PathAnchor, _ to: PathAnchor) -> Bool {
        let side = to.point - from.point
        return [from.outHandle - from.point, to.inHandle - from.point].allSatisfy {
            abs(side.x * $0.y - side.y * $0.x) <= 1e-8 * side.length
        }
    }

    private static func point(_ p: SIMD2<Double>) -> CGPoint { CGPoint(x: p.x, y: p.y) }

    /// A cubic in places on the surface.
    private struct Segment {
        let a, b, c, d: SIMD2<Double>

        init(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>) {
            (self.a, self.b, self.c, self.d) = (a, b, c, d)
        }

        func callAsFunction(_ t: Double) -> SIMD2<Double> {
            let w = WarpPatch.weights(t)
            return a * w.x + b * w.y + c * w.z + d * w.w
        }

        var halves: (Self, Self) {
            let ab = (a + b) / 2, bc = (b + c) / 2, cd = (c + d) / 2
            let abc = (ab + bc) / 2, bcd = (bc + cd) / 2, middle = (abc + bcd) / 2
            return (Self(a, ab, abc, middle), Self(middle, bcd, cd, d))
        }
    }

    /// The bent curve has degree 18, and what is left after a fit to its ends and their directions is fixed by these 15
    /// points between them. The error elsewhere is little more than at the worst of them, which half the tolerance covers.
    private static let samples = (0..<15).map { (1 - cos((Double($0) + 0.5) / 15 * .pi)) / 2 }
    private static let tolerance = 0.01

    private func append(_ segment: Segment, endingAt end: PathAnchor, to anchors: inout [PathAnchor], limit: Int,
                        depth: Int = 0) throws(Failure) {
        guard anchors.count < limit else { throw .outlineLimit }
        let start = jet(segment.a), stop = jet(segment.d)
        let out = segment.b - segment.a, back = segment.c - segment.d
        let p = start.point, s = stop.point
        // Where a handle is on its anchor, the curve leaves toward the other one, and a fit keeps that too.
        let q = p + start.du * out.x + start.dv * out.y, r = s + stop.du * back.x + stop.dv * back.y
        let fits = Self.samples.allSatisfy { t in
            let w = WarpPatch.weights(t)
            return simd_distance(p * w.x + q * w.y + r * w.z + s * w.w, point(segment(t))) <= Self.tolerance
        }
        if fits {
            anchors[anchors.count - 1].outHandle = Self.point(q)
            var end = end
            end.point = Self.point(s)
            end.inHandle = Self.point(r)
            anchors.append(end)
            return
        }
        guard depth < 24 else { throw .outlineLimit }
        let (first, second) = segment.halves
        try append(first, endingAt: PathAnchor(Self.point(point(first.d)), kind: .smooth), to: &anchors, limit: limit, depth: depth + 1)
        try append(second, endingAt: end, to: &anchors, limit: limit, depth: depth + 1)
    }
}

extension ShapeContent {
    /// The shape drawing `outline`, which is in document pixels.
    func replacingOutline(with outline: CubicOutline) -> Self {
        var result = self
        result.kind = .cubicPath(outline)
        result.rect = .zero
        result.transform = .identity
        if case .line = kind {
            // The line tool paints the shaft and arrowheads as one filled silhouette.
            result.fill = stroke ?? fill
            result.stroke = nil
        }
        return result
    }
}
