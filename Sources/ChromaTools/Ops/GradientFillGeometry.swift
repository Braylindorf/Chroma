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
        let origin = usesPixelAxis ? CGPoint(x: floor(from.midX) + 0.5, y: floor(from.midY) + 0.5)
                                   : CGPoint(x: from.midX, y: from.midY)
        let center = CGPoint(x: origin.x + offset.x * from.width,
                             y: origin.y + offset.y * from.height).applying(transform)
        let target = usesPixelAxis ? CGPoint(x: floor(to.midX) + 0.5, y: floor(to.midY) + 0.5)
                                   : CGPoint(x: to.midX, y: to.midY)
        result.offset = SIMD2((center.x - target.x) / to.width, (center.y - target.y) / to.height)
        // Transform the resolved handles, including the displacement from the center pixel.
        var axis = SIMD2<Double>(direction)
        var radius: Double = 0
        if usesPixelAxis {
            let size = SIMD2(Float(old.width), Float(old.height))
            let vector = SIMD2<Double>(Self.pixelAxis(size: size, direction: direction, scale: Float(scale)))
            radius = simd_length(vector)
            axis = simd_normalize(vector)
        }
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
        if usesPixelAxis {
            // Invert the first-edge construction. A snapped displacement is
            // reachable at the larger of the two axis fractions.
            let size = SIMD2(Double(new.width), Double(new.height))
            let moved = next * (radius * stretch)
            let rounded = moved.rounded(.toNearestOrAwayFromZero)
            let vector = simd_abs(moved).max() < 1 ? moved : rounded
            let original = Self.pixelAxis(size: SIMD2<Float>(size), direction: direction, scale: Float(scale))
            if original != SIMD2<Float>(vector) {
                result.angle = -atan2(vector.y, vector.x) * 180 / .pi
                result.scale = clamp((2 * simd_abs(vector) / size).max(), 0.000001, 1_000_000)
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
