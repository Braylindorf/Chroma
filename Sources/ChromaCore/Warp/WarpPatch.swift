import CoreGraphics
import simd

/// A bicubic Bézier patch that bends a box. Its sixteen points are in rows from the top left, in widths and heights of the
/// box: the corners, two points along each edge and four inside. At rest they stand a third apart, and nothing bends.
package struct WarpPatch: Equatable, Sendable {
    package var points: [SIMD2<Double>]

    package static let identity = Self(points: (0..<16).map { SIMD2(Double($0 % 4) / 3, Double($0 / 4) / 3) })

    package var isIdentity: Bool { self == .identity }

    /// The corners clockwise from the top left, then the points along the edges the same way. They are the patch's handles.
    package static let corners = [0, 3, 15, 12]
    package static let edges = [1, 2, 7, 11, 14, 13, 8, 4]

    /// The points a corner takes along: those beside it.
    package static func neighbors(ofCorner index: Int) -> [Int] {
        switch index {
        case 0: [1, 4, 5]
        case 3: [2, 7, 6]
        case 15: [14, 11, 10]
        case 12: [13, 8, 9]
        default: []
        }
    }

    /// Moves the surface at `uv` by `delta`, changing the points as little as that takes.
    package mutating func moveSurface(at uv: SIMD2<Double>, by delta: SIMD2<Double>) {
        let u = Self.weights(uv.x), v = Self.weights(uv.y)
        let total = simd_length_squared(u) * simd_length_squared(v)
        for index in points.indices { points[index] += delta * (u[index % 4] * v[index / 4] / total) }
    }

    /// Cubic Bernstein weights.
    package static func weights(_ t: Double) -> SIMD4<Double> {
        let s = 1 - t
        return SIMD4(s * s * s, 3 * s * s * t, 3 * s * t * t, t * t * t)
    }

    /// Their derivatives.
    static func slopes(_ t: Double) -> SIMD4<Double> {
        let s = 1 - t
        return SIMD4(-3 * s * s, 3 * s * (s - 2 * t), 3 * t * (2 * s - t), 3 * t * t)
    }
}
