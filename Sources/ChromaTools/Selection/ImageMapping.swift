import ChromaCore
import CoreGraphics
import simd

/// An inverse-samplable map between document-space pixel boundaries.
struct ImageMapping: Sendable {
    let forward: simd_double3x3
    let inverse: simd_double3x3

    init(_ affine: CGAffineTransform) {
        forward = simd_double3x3(
            SIMD3(affine.a, affine.b, 0),
            SIMD3(affine.c, affine.d, 0),
            SIMD3(affine.tx, affine.ty, 1)
        )
        inverse = forward.inverse
    }

    init?(source: IntRect, quad: [CGPoint]) { self.init(source: source.cgRect, quad: quad) }

    init?(source: CGRect, quad: [CGPoint]) {
        guard !source.isEmpty, quad.count == 4, quad.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let (a, b, c, d) = (quad[0], quad[1], quad[2], quad[3])
        // A homography with a pole inside the source cannot map a convex bounded rectangle.
        let turns = quad.indices.map { i in
            let u = quad[(i + 1) % 4] - quad[i], v = quad[(i + 2) % 4] - quad[(i + 1) % 4]
            return u.x * v.y - u.y * v.x
        }
        guard turns.allSatisfy({ $0 > 1e-8 }) || turns.allSatisfy({ $0 < -1e-8 }) else { return nil }
        let e = b - c, f = d - c, difference = a - b + c - d
        let determinant = e.x * f.y - e.y * f.x
        let g = (difference.x * f.y - difference.y * f.x) / determinant
        let h = (e.x * difference.y - e.y * difference.x) / determinant
        guard [1 + g, 1 + h, 1 + g + h].allSatisfy({ $0 > 1e-8 }) else { return nil }
        let unitToQuad = simd_double3x3(
            SIMD3(b.x - a.x + g * b.x, b.y - a.y + g * b.y, g),
            SIMD3(d.x - a.x + h * d.x, d.y - a.y + h * d.y, h),
            SIMD3(a.x, a.y, 1)
        )
        let width = Double(source.width), height = Double(source.height)
        let sourceToUnit = simd_double3x3(
            SIMD3(1 / width, 0, 0), SIMD3(0, 1 / height, 0),
            SIMD3(-Double(source.minX) / width, -Double(source.minY) / height, 1)
        )
        forward = unitToQuad * sourceToUnit
        inverse = forward.inverse
    }

    init?(rectifying quad: [CGPoint], to output: IntRect) {
        guard let reverse = ImageMapping(source: output, quad: quad) else { return nil }
        forward = reverse.inverse
        inverse = reverse.forward
    }

    func rectifiedBounds(of rect: IntRect, in plane: CGPath) -> IntRect {
        guard !rect.isEmpty else { return .zero }
        let clipped = plane.intersection(CGPath(rect: rect.cgRect, transform: nil))
        let points = polygonVertices(clipped).map(point)
        guard !points.isEmpty, points.allSatisfy({ abs($0.x) < 1e12 && abs($0.y) < 1e12 }) else { return .zero }
        return IntRect(enclosing: boundingRect(points))
    }

    var affine: CGAffineTransform? {
        let (a, b, c) = forward.columns
        guard abs(a.z) < 1e-12, abs(b.z) < 1e-12, c.z != 0 else { return nil }
        return CGAffineTransform(a: a.x / c.z, b: a.y / c.z, c: b.x / c.z, d: b.y / c.z,
                                 tx: c.x / c.z, ty: c.y / c.z)
    }

    var integerTranslation: IntPoint? {
        guard let t = affine, abs(t.a - 1) < 1e-10, abs(t.d - 1) < 1e-10,
              abs(t.b) < 1e-10, abs(t.c) < 1e-10,
              abs(t.tx) < 1e12, abs(t.ty) < 1e12,
              abs(t.tx - t.tx.rounded()) < 1e-10, abs(t.ty - t.ty.rounded()) < 1e-10 else { return nil }
        return IntPoint(x: Int(t.tx.rounded()), y: Int(t.ty.rounded()))
    }

    var isPixelPermutation: Bool {
        guard let t = affine else { return false }
        func integer(_ x: Double) -> Bool { abs(x - x.rounded()) < 1e-10 }
        return ((abs(abs(t.a) - 1) < 1e-10 && abs(abs(t.d) - 1) < 1e-10 && abs(t.b) < 1e-10 && abs(t.c) < 1e-10)
                || (abs(abs(t.b) - 1) < 1e-10 && abs(abs(t.c) - 1) < 1e-10 && abs(t.a) < 1e-10 && abs(t.d) < 1e-10))
            && integer(t.tx) && integer(t.ty)
    }

    func point(_ point: CGPoint) -> CGPoint {
        let p = forward * SIMD3(Double(point.x), Double(point.y), 1)
        return CGPoint(x: p.x / p.z, y: p.y / p.z)
    }

    func sourcePoint(_ x: Double, _ y: Double) -> SIMD2<Double> {
        let p = inverse * SIMD3(x, y, 1)
        return SIMD2(p.x / p.z, p.y / p.z)
    }

    func bounds(of rect: IntRect) -> IntRect? {
        let corners = rect.cgRect.corners.map(point)
        guard corners.allSatisfy({ abs($0.x) < 1e12 && abs($0.y) < 1e12 }) else { return nil }
        func snap(_ x: Double) -> Double {
            abs(x - x.rounded()) < 1e-8 ? x.rounded() : x
        }
        let xs = corners.map { snap($0.x) }, ys = corners.map { snap($0.y) }
        guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return nil }
        return IntRect(enclosing: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
    }
}

extension CGRect {
    var corners: [CGPoint] {
        [CGPoint(x: minX, y: minY), CGPoint(x: maxX, y: minY),
         CGPoint(x: maxX, y: maxY), CGPoint(x: minX, y: maxY)]
    }

    var midpoint: CGPoint { CGPoint(x: midX, y: midY) }
}
