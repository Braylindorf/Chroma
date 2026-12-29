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
        func handles(_ fill: Self, in rect: CGRect) -> (axis: SIMD2<Double>, center: CGPoint) {
            let geometry = Self.pixelGeometry(size: SIMD2(Float(rect.width), Float(rect.height)),
                                              direction: fill.direction, scale: Float(fill.scale), linear: style == .linear)
            return (SIMD2<Double>(geometry.axis), CGPoint(x: rect.minX + Double(geometry.center.x),
                                                         y: rect.minY + Double(geometry.center.y)))
        }
        let source = usesPixelAxis ? handles(self, in: from) : nil
        let origin = source?.center ?? CGPoint(x: from.midX, y: from.midY)
        let center = CGPoint(x: origin.x + offset.x * from.width,
                             y: origin.y + offset.y * from.height).applying(transform)
        result.offset = SIMD2((center.x - to.midX) / to.width, (center.y - to.midY) / to.height)
        let axis = source.map { simd_normalize($0.axis) } ?? SIMD2<Double>(direction)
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
        if style == .angle && determinant < 0 { result.reflectedAngle.toggle() }
        if let source {
            // Invert the first-edge construction. A snapped displacement is
            // reachable at the larger of the two axis fractions.
            let size = SIMD2(Double(new.width), Double(new.height))
            let moved = next * (simd_length(source.axis) * stretch)
            let rounded = moved.rounded(.toNearestOrAwayFromZero)
            let vector = style == .linear || simd_abs(moved).max() < 1 ? moved : rounded
            var target = handles(result, in: to)
            if SIMD2<Float>(target.axis) != SIMD2<Float>(vector) {
                result.angle = -atan2(vector.y, vector.x) * 180 / .pi
                result.scale = clamp((2 * simd_abs(vector) / size).max(), 0.000001, 1_000_000)
                target = handles(result, in: to)
            }
            if style == .linear, SIMD2<Float>(target.axis) != SIMD2<Float>(vector) {
                // A rotated or scaled line may no longer land on pixels. Express it
                // as a continuous native ramp so the projection stays exact.
                result.usesPixelLine = nil
                result.scale = clamp(2 * simd_length(moved) / simd_dot(simd_abs(next), size), 0.000001, 1_000_000)
            } else {
                result.offset = SIMD2((center.x - target.center.x) / to.width, (center.y - target.center.y) / to.height)
            }
            return result
        }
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
        if style != .angle {
            result.scale = clamp(scale * stretch * referenceRadius(from, axis) / referenceRadius(to, next),
                                 0.000001, 1_000_000)
        }
        return result
    }
}
