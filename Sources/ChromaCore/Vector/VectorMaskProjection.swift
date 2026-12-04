import CoreGraphics
import simd

/// A projective map keeps the original Bézier controls. Its image is a rational cubic,
/// so projecting the ordinary controls and connecting them with another cubic is inexact.
struct VectorMaskProjection: Codable, Sendable, Equatable {
    let x: SIMD3<Double>
    let y: SIMD3<Double>
    let w: SIMD3<Double>

    init(_ matrix: simd_double3x3) { (x, y, w) = matrix.columns }

    init(_ affine: CGAffineTransform) {
        x = SIMD3(affine.a, affine.b, 0)
        y = SIMD3(affine.c, affine.d, 0)
        w = SIMD3(affine.tx, affine.ty, 1)
    }

    var matrix: simd_double3x3 { simd_double3x3(x, y, w) }

    func drawing(_ outline: CubicOutline) -> CGPath? {
        let matrix = matrix
        guard isValid else { return nil }
        let path = CGMutablePath()
        var remaining = 262_144
        for contour in outline.subpaths where contour.anchors.count > 1 {
            let controls = contour.anchors.map { anchor in
                [anchor.point, anchor.inHandle, anchor.outHandle].map { matrix * SIMD3($0.x, $0.y, 1) }
            }
            let first = controls[0][0]
            guard controls.allSatisfy({ $0.allSatisfy { control in
                control.z != 0 && control.z.sign == first.z.sign
                    && abs(control.x / control.z) <= 1e9 && abs(control.y / control.z) <= 1e9
            } }) else { return nil }
            path.move(to: Self.project(first))
            for index in 1..<controls.count {
                let a = controls[index - 1], b = controls[index]
                guard Self.append(a[0], a[2], b[1], b[0], to: path, remaining: &remaining) else { return nil }
            }
            if contour.isClosed, let a = controls.last {
                guard Self.append(a[0], a[2], controls[0][1], first, to: path, remaining: &remaining) else { return nil }
                path.closeSubpath()
            }
        }
        return path.copy()
    }

    private var isValid: Bool {
        [x, y, w].allSatisfy { abs($0.x) <= 1e15 && abs($0.y) <= 1e15 && abs($0.z) <= 1e15 }
            && matrix.determinant.isFinite && matrix.determinant != 0
    }

    /// Projects an already resolved area. Exact projective lines and adaptively subdivided
    /// rational curves preserve the Boolean edges across the entire mask.
    func drawing(_ source: CGPath) -> CGPath? {
        guard isValid else { return nil }
        let matrix = matrix
        let path = CGMutablePath()
        var remaining = 262_144
        var current = SIMD3<Double>.zero
        var start = current
        var valid = true
        func mapped(_ point: CGPoint) -> SIMD3<Double> { matrix * SIMD3(point.x, point.y, 1) }
        func usable(_ h: SIMD3<Double>, from origin: SIMD3<Double>) -> Bool {
            h.z != 0 && h.z.sign == origin.z.sign && abs(h.x / h.z) <= 1e9 && abs(h.y / h.z) <= 1e9
        }
        source.applyWithBlock { element in
            guard valid, remaining > 0 else { valid = false; return }
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                let next = mapped(points[0])
                guard usable(next, from: next) else { valid = false; return }
                path.move(to: Self.project(next))
                current = next
                start = next
            case .addLineToPoint:
                let next = mapped(points[0])
                guard usable(next, from: start) else { valid = false; return }
                path.addLine(to: Self.project(next))
                current = next
                remaining -= 1
            case .addQuadCurveToPoint:
                let control = mapped(points[0]), end = mapped(points[1])
                guard usable(control, from: start), usable(end, from: start) else { valid = false; return }
                valid = Self.append(current, (current + 2 * control) / 3, (end + 2 * control) / 3, end,
                                    to: path, remaining: &remaining)
                current = end
            case .addCurveToPoint:
                let b = mapped(points[0]), c = mapped(points[1]), end = mapped(points[2])
                guard usable(b, from: start), usable(c, from: start), usable(end, from: start) else {
                    valid = false; return
                }
                valid = Self.append(current, b, c, end, to: path, remaining: &remaining)
                current = end
            case .closeSubpath:
                path.closeSubpath()
                current = start
            @unknown default:
                valid = false
            }
        }
        return valid ? path.copy() : nil
    }

    private static func project(_ p: SIMD3<Double>) -> CGPoint {
        CGPoint(x: p.x / p.z, y: p.y / p.z)
    }

    private static func append(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>, _ d: SIMD3<Double>,
                               to path: CGMutablePath, remaining: inout Int, depth: Int = 0) -> Bool {
        let p = project(a), q = project(d)
        let delta = SIMD2(q.x - p.x, q.y - p.y)
        func flat(_ h: SIMD3<Double>) -> Bool {
            let r = project(h)
            let offset = SIMD2(r.x - p.x, r.y - p.y)
            let length = simd_length_squared(delta)
            let t = length == 0 ? 0 : clamp(simd_dot(offset, delta) / length, 0, 1)
            return simd_length_squared(offset - t * delta) <= 1 / 262_144
        }
        if flat(b), flat(c) {
            guard remaining > 0 else { return false }
            path.addLine(to: q)
            remaining -= 1
            return true
        }
        guard depth < 24 else { return false }
        let ab = (a + b) * 0.5, bc = (b + c) * 0.5, cd = (c + d) * 0.5
        let abc = (ab + bc) * 0.5, bcd = (bc + cd) * 0.5
        let middle = (abc + bcd) * 0.5
        return append(a, ab, abc, middle, to: path, remaining: &remaining, depth: depth + 1)
            && append(middle, bcd, cd, d, to: path, remaining: &remaining, depth: depth + 1)
    }
}
