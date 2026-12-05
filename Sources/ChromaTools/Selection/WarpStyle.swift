import ChromaCore
import CoreGraphics
import Foundation
import simd

/// What bends the grid: nothing yet, a hand or a preset.
public enum WarpStyle: String, CaseIterable, Sendable {
    case flat, custom
    case arc, arcLower, arcUpper, arch, bulge, flag, wave, fish, rise, fisheye, inflate, squeeze, twist

    public static let presets = allCases.filter(\.isPreset)

    public var isPreset: Bool { self != .flat && self != .custom }

    public var title: String {
        switch self {
        case .flat: "None"
        case .arcLower: "Arc Lower"
        case .arcUpper: "Arc Upper"
        default: rawValue.capitalized
        }
    }

    /// The bend a preset starts with, in percent.
    static let firstBend = 50.0

    /// The patch that bends a box of `size`. The numbers are percentages from −100 to 100. At zero nothing moves at all.
    func patch(bend: Double, horizontal: Double, vertical: Double, size: CGSize) -> WarpPatch {
        guard isPreset, bend != 0 || horizontal != 0 || vertical != 0 else { return .identity }
        let half = SIMD2(size.width / 2, size.height / 2)
        var patch = WarpPatch.identity
        if bend != 0 { patch.points = points(clamp(bend / 100, -1, 1), half) }
        let h = clamp(horizontal / 100, -1, 1), v = clamp(vertical / 100, -1, 1)
        guard h != 0 || v != 0 else { return patch }
        // Taper from the middle: one side grows as the other shrinks.
        for index in patch.points.indices {
            let p = patch.points[index] * 2 - 1, at = simd_clamp(p, SIMD2(repeating: -1), .one)
            patch.points[index] = (p * SIMD2(1 + v * at.y, 1 + h * at.x) + 1) / 2
        }
        return patch
    }

    /// `half` is half the box. A positive bend goes up or outward.
    private func points(_ k: Double, _ half: SIMD2<Double>) -> [SIMD2<Double>] {
        /// How far a side's middle moves, and how far its two inner points do for that.
        let depth = k * half.y, inner = depth * 4 / 3
        /// The same for the swing of a cubic S, whose highest point is 1/(2√3) of its points' distance.
        let swing = depth * 2 * 3.0.squareRoot()
        func arc(_ u: Double, _ y: Double) -> SIMD2<Double> {
            let up: Double = k < 0 ? -1 : 1, turn = abs(k) * .pi / 2
            // The middle row keeps its length unless the box is too tall to bend around its lower edge.
            let center = max(half.x / turn, half.y), radius = center - up * y
            let side: Double = u < 0 ? -1 : 1
            var p = SIMD2(side * radius * sin(turn), center - radius * cos(turn))
            if abs(u) < 1 { p -= 4 / 3 * tan(turn / 2) * radius * SIMD2(side * cos(turn), sin(turn)) }
            return SIMD2(p.x, up * p.y)
        }
        return (0..<16).map { index in
            let i = index % 4, j = index / 4
            let u = Double(i) * 2 / 3 - 1, v = Double(j) * 2 / 3 - 1
            let rest = SIMD2(u, v) * half
            let insideColumn = i == 1 || i == 2, insideRow = j == 1 || j == 2
            let lower = Double(j) / 3, upper = 1 - lower
            var p = rest
            switch self {
            case .flat, .custom: break
            case .arc: p = arc(u, rest.y)
            case .arcLower: if insideColumn { p.y += inner * lower }
            case .arcUpper: if insideColumn { p.y -= inner * upper }
            case .arch: if insideColumn { p.y -= inner }
            case .bulge: if insideColumn { p.y += inner * v }
            case .flag: if insideColumn { p.y += i == 1 ? -swing : swing }
            case .wave: if insideColumn, insideRow { p.y += (i == 1 ? -swing : swing) * 4 / 3 }
            case .fish: if insideColumn { p.y += (i == 1 ? swing : -swing) * v }
            case .rise: p.y += i < 2 ? depth : -depth
            case .fisheye: if insideColumn, insideRow { p *= 1 + max(2 * k, k) }
            case .inflate:
                if insideColumn { p.y += inner * v / 2 }
                if insideRow { p.x += k * half.x * 4 / 3 * u / 2 }
            case .squeeze:
                if insideColumn { p.y += inner * v / 2 }
                if insideRow { p.x -= k * half.x * 4 / 3 * u / 2 }
            case .twist:
                // Around the middle, and less at the edges.
                let amount = k * (insideColumn && insideRow ? 5 : insideColumn || insideRow ? 0.75 : 0)
                p += amount * SIMD2(-v, u) * half
            }
            return (p / half + 1) / 2
        }
    }
}

/// How a box is bent: by hand, or by a preset and its three numbers.
struct Warp: Equatable, Sendable {
    private(set) var style = WarpStyle.flat
    private(set) var bend = 0.0, horizontal = 0.0, vertical = 0.0
    private(set) var patch = WarpPatch.identity

    init() {}

    init(dragged patch: WarpPatch) {
        style = .custom
        self.patch = patch
    }

    init(_ style: WarpStyle, bend: Double, horizontal: Double, vertical: Double, size: CGSize) {
        self.style = style
        self.bend = bend
        self.horizontal = horizontal
        self.vertical = vertical
        patch = style.patch(bend: bend, horizontal: horizontal, vertical: vertical, size: size)
    }

    /// The same bend for a box of another size. A preset keeps its look, and a dragged grid its points.
    func fitted(to size: CGSize) -> Self {
        style.isPreset ? Self(style, bend: bend, horizontal: horizontal, vertical: vertical, size: size) : self
    }
}
