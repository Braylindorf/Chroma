import CoreGraphics
import simd

/// Bakes a projective map into editable, document-space cubic geometry.
package enum ShapeProjection {
    package enum Failure: Error {
        case initialFill, horizon, outlineLimit
    }

    package static func project(_ shape: ShapeContent, through matrix: simd_double3x3) throws(Failure) -> ShapeContent {
        guard shape.initialPathFillBounds == nil else { throw .initialFill }
        guard matrix.determinant.isFinite, matrix.determinant != 0 else { throw .outlineLimit }
        let source: [Subpath]
        if case .cubicPath(let outline) = shape.kind {
            source = outline.subpaths
        } else {
            source = CubicOutline.contours(of: ShapeRenderer.geometry(of: shape))
        }

        let contours = try project(source, transform: shape.transform, through: matrix)
        guard let outline = CubicOutline(subpaths: contours) else { throw .outlineLimit }
        var result = shape
        result.kind = .cubicPath(outline)
        result.rect = .zero
        result.transform = .identity
        if case .line = shape.kind {
            // The line tool paints the shaft and arrowheads as one filled silhouette.
            result.fill = shape.stroke ?? shape.fill
            result.stroke = nil
        }
        return result
    }

    /// Contours that follow the mapped ones within `tolerance`.
    package static func project(_ contours: [Subpath], transform: CGAffineTransform = .identity,
                                through matrix: simd_double3x3) throws(Failure) -> [Subpath] {
        var remaining = CubicOutline.elementLimit
        var side: FloatingPointSign?
        return try contours.map { contour throws(Failure) in
            try project(contour, transform: transform, matrix: matrix, side: &side, remaining: &remaining)
        }
    }

    private struct Control {
        let point: SIMD3<Double>
        let incoming: SIMD3<Double>
        let outgoing: SIMD3<Double>
    }

    private static func project(_ contour: Subpath, transform: CGAffineTransform, matrix: simd_double3x3,
                                side: inout FloatingPointSign?, remaining: inout Int) throws(Failure) -> Subpath {
        guard contour.anchors.count <= remaining else { throw .outlineLimit }
        guard !contour.anchors.isEmpty else { return contour }
        func map(_ point: CGPoint) throws(Failure) -> SIMD3<Double> {
            let p = point.applying(transform)
            let h = matrix * SIMD3(p.x, p.y, 1)
            let (x, y, w) = matrix.columns
            let scale = abs(x.z * p.x) + abs(y.z * p.y) + abs(w.z)
            guard abs(h.z) > scale * 1e-12, side == nil || h.z.sign == side else { throw .horizon }
            side = h.z.sign
            guard h.x.isFinite, h.y.isFinite, dehomogenize(h).x.isFinite, dehomogenize(h).y.isFinite else {
                throw .outlineLimit
            }
            return h
        }
        let controls = try contour.anchors.map { anchor throws(Failure) in
            Control(point: try map(anchor.point), incoming: try map(anchor.inHandle), outgoing: try map(anchor.outHandle))
        }
        func anchor(_ index: Int) -> PathAnchor {
            let h = controls[index]
            return PathAnchor(point(h.point), in: point(h.incoming), out: point(h.outgoing),
                              kind: contour.anchors[index].kind)
        }

        var anchors = [anchor(0)]
        let closes = contour.isClosed && controls.count > 1
        let segmentCount = closes ? controls.count : controls.count - 1
        let capacity = remaining + (closes ? 1 : 0)
        for index in 0..<segmentCount {
            let end = (index + 1) % controls.count
            let a = controls[index], b = controls[end]
            if contour.anchors[index].hasOutHandle || contour.anchors[end].hasInHandle {
                try append(a.point, a.outgoing, b.incoming, b.point, endingAt: anchor(end),
                           to: &anchors, limit: capacity)
            } else {
                guard anchors.count < capacity else { throw .outlineLimit }
                anchors[anchors.count - 1].outHandle = anchors[anchors.count - 1].point
                anchors.append(anchor(end))
            }
        }
        if closes, let closure = anchors.popLast() { anchors[0].inHandle = closure.inHandle }
        for index in anchors.indices where anchors[index].kind == .smooth && !CubicOutline.isSmooth(anchors[index]) {
            anchors[index].kind = .corner
        }
        remaining -= anchors.count
        return Subpath(anchors: anchors, isClosed: contour.isClosed, operation: contour.operation, fillRule: contour.fillRule)
    }

    private static func dehomogenize(_ h: SIMD3<Double>) -> SIMD2<Double> { SIMD2(h.x, h.y) / h.z }

    private static func point(_ h: SIMD3<Double>) -> CGPoint {
        let p = dehomogenize(h)
        return CGPoint(x: p.x, y: p.y)
    }

    private static let tolerance = 0.019999
    private static let choose3: [Double] = [1, 3, 3, 1]
    private static let choose6: [Double] = [1, 6, 15, 20, 15, 6, 1]

    private static func append(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>, _ d: SIMD3<Double>,
                               endingAt end: PathAnchor, to anchors: inout [PathAnchor], limit: Int,
                               depth: Int = 0) throws(Failure) {
        guard anchors.count < limit else { throw .outlineLimit }
        let origin = dehomogenize(a)
        let projected = [SIMD2<Double>.zero, dehomogenize(b) - origin, dehomogenize(c) - origin,
                         dehomogenize(d) - origin]
        let weights = [abs(a.z), abs(b.z), abs(c.z), abs(d.z)]
        let chord = projected[3]
        let length = simd_length(chord)
        let straight = length > 0 && projected[1...2].allSatisfy { control in
            let unit = chord / length
            let distance = simd_dot(unit, control)
            return distance >= 0 && distance <= length && abs(unit.x * control.y - unit.y * control.x) < 1e-8
        }
        // A Hermite cubic shares both endpoints and the rational curve's endpoint tangents.
        let candidate = straight ? projected : [SIMD2<Double>.zero, projected[1] * (weights[1] / weights[0]),
            chord + (projected[2] - chord) * (weights[2] / weights[3]), chord]

        if straight || fits(projected, weights: weights, candidate: candidate) {
            let out = origin + candidate[1], incoming = origin + candidate[2]
            anchors[anchors.count - 1].outHandle = CGPoint(x: out.x, y: out.y)
            var end = end
            end.inHandle = CGPoint(x: incoming.x, y: incoming.y)
            anchors.append(end)
            return
        }
        guard depth < 24 else { throw .outlineLimit }
        let ab = (a + b) * 0.5, bc = (b + c) * 0.5, cd = (c + d) * 0.5
        let abc = (ab + bc) * 0.5, bcd = (bc + cd) * 0.5
        let middle = (abc + bcd) * 0.5
        try append(a, ab, abc, middle, endingAt: PathAnchor(point(middle), kind: .smooth),
                   to: &anchors, limit: limit, depth: depth + 1)
        try append(middle, bcd, cd, d, endingAt: end, to: &anchors, limit: limit, depth: depth + 1)
    }

    private static func fits(_ projected: [SIMD2<Double>], weights: [Double], candidate: [SIMD2<Double>]) -> Bool {
        // Bound the pointwise error in both directions. Multiply the cubic by the
        // rational denominator, then compare with the numerator in degree-six Bernstein
        // form. Their difference stays inside its control hull, and the denominator
        // is at least the smallest weight.
        let minimum = min(weights[0], weights[1], weights[2], weights[3])
        for k in 0...6 {
            var coefficient = SIMD2<Double>.zero
            for i in max(0, k - 3)...min(3, k) {
                let j = k - i
                coefficient += (projected[i] - candidate[j]) * (weights[i] * choose3[i] * choose3[j] / choose6[k])
            }
            let error = coefficient / minimum
            guard hypot(error.x, error.y) <= tolerance else { return false }
        }
        return true
    }
}
