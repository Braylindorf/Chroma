import ChromaCore
import CoreGraphics
import simd

extension GradientFill {
    /// Re-express the transformed center, orientation, and reference length in the new bounds.
    /// Nonuniform scaling preserves the linear/reflected projection. The other styles keep
    /// their shape and use a single scale (radial stays circular, for example).
    func applying(_ transform: CGAffineTransform, from old: IntRect, to new: IntRect) -> Self {
        guard !old.isEmpty, !new.isEmpty, !transform.isIdentity || old != new else { return self }
        var result = self
        let from = old.cgRect, to = new.cgRect
        let center = CGPoint(x: from.midX + offset.x * from.width,
                             y: from.midY + offset.y * from.height).applying(transform)
        result.offset = SIMD2((center.x - to.midX) / to.width, (center.y - to.midY) / to.height)
        let axis = SIMD2<Double>(direction)
        let determinant = transform.a * transform.d - transform.b * transform.c
        let forwards = SIMD2(transform.a * axis.x + transform.c * axis.y,
                             transform.b * axis.x + transform.d * axis.y)
        let along: SIMD2<Double>
        let stretch: Double
        switch style {
        case .linear, .reflected:
            along = SIMD2(transform.d * axis.x - transform.b * axis.y,
                          -transform.c * axis.x + transform.a * axis.y) / determinant
            stretch = 1 / simd_length(along)
        default:
            along = forwards
            stretch = simd_length(forwards)
        }
        let next = simd_normalize(along)
        if transform.a != 1 || transform.b != 0 || transform.c != 0 || transform.d != 1 {
            result.angle = -atan2(next.y, next.x) * 180 / .pi
        }

        func referenceRadius(_ rect: CGRect, _ axis: SIMD2<Double>) -> Double {
            let size = SIMD2(Double(rect.width), Double(rect.height))
            switch style {
            case .radial: return max(size.x, size.y)
            case .diamond:
                let a = simd_abs(axis)
                return max(simd_dot(a, size), simd_dot(SIMD2(a.y, a.x), size))
            default: return simd_dot(simd_abs(axis), size)
            }
        }
        if style == .angle {
            if determinant < 0 { result.reflectedAngle.toggle() }
        } else {
            result.scale = clamp(scale * stretch * referenceRadius(from, axis) / referenceRadius(to, next),
                                 0.000001, 1_000_000)
        }
        return result
    }
}
