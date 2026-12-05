import CoreGraphics

/// Non-destructive mask settings. Density is a fraction and feather is measured in document pixels.
public struct MaskAdjustments: Hashable, Sendable {
    public let density: Double
    public let feather: Double
    package let step: Int
    package let boxWidths: [Int]
    package let padding: Int

    public init(density: Double = 1, feather: Double = 0) {
        self.density = density.isNaN ? 1 : clamp(density, 0, 1)
        self.feather = feather.isNaN ? 0 : clamp(feather, 0, 1000)
        let maximumStep = max(1, Int(self.feather / 16))
        step = self.density == 0 ? 1 : 1 << (Int.bitWidth - 1 - maximumStep.leadingZeroBitCount)
        boxWidths = self.density == 0 ? [] : FeatherBlur.widths(radius: self.feather / Double(step))
        let halo = boxWidths.reduce(0) { $0 + $1 / 2 }
        // A stored pixel can be half a cell from its center. Interpolation reaches one more cell.
        padding = halo * step + (step > 1 ? 3 * step / 2 : 0)
    }

    package static let standard = Self()

    package func coverage(_ stored: Double) -> Double {
        1 - density * (1 - clamp(stored, 0, 1))
    }

    package func expanded(_ rect: IntRect) -> IntRect {
        guard !rect.isEmpty, density != 0 else { return .zero }
        let halo = padding
        return rect.insetBy(dx: -halo, dy: -halo)
    }

    package func scaled(by affine: CGAffineTransform) -> Self {
        scaled(by: abs(affine.a * affine.d - affine.b * affine.c).squareRoot())
    }

    package func scaled(by factor: Double) -> Self {
        guard feather > 0, factor.isFinite, abs(factor - 1) > 1e-12 else { return self }
        return Self(density: density, feather: feather * factor)
    }
}
