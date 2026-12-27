import Foundation

/// The tone curve of Brightness/Contrast without Use Legacy: Brightness first, then Contrast.
///
/// Brightness is a straight line from black whose slope doubles every 110.5 steps. At a height of 58% it bends into a shoulder
/// that ends exactly at white. A negative amount is the inverse of the positive one. Contrast subtracts a sine that is zero
/// at black, the middle and white. The constants are fitted to measured curves, as docs/architecture/rendering.md describes.
package struct BrightnessContrastCurve: Sendable {
    package static let kneeHeight = 0.58
    /// Slope of the straight part, 1 or more. Negative amounts divide by it.
    package let slope: Double
    /// Where the straight part ends.
    package let knee: Double
    /// How fast the shoulder approaches white. `bend` holds it back near white and fades out for small and large amounts.
    package let steepness: Double
    package let bend: Double
    package let contrast: Double
    /// Whether Brightness is negative.
    package let darkens: Bool

    package init(_ params: BrightnessContrastParams) {
        slope = exp2(abs(Double(params.brightness)) / 110.5)
        knee = Self.kneeHeight / slope
        let start = slope * (1 - knee) / (1 - Self.kneeHeight)
        steepness = start - 1
        bend = 3.1 * (start - 1) / (start * start * start * start)
        contrast = 0.000975 * Double(params.contrast)
        darkens = params.brightness < 0
    }

    /// The curve at `x`, limited to 0…1.
    package func callAsFunction(_ x: Double) -> Double {
        guard x > 0 else { return 0 }
        guard x < 1 else { return 1 }
        let y = darkens ? darkened(x) : brightened(x)
        return clamp(y - contrast * sin(2 * .pi * y), 0, 1)
    }

    private func brightened(_ x: Double) -> Double {
        if x <= knee { return x * slope }
        let u = (x - knee) / (1 - knee)
        return 1 - (1 - Self.kneeHeight) * (1 - u) * exp(-u * (steepness + bend * u))
    }

    private func darkened(_ x: Double) -> Double {
        if x <= Self.kneeHeight { return x / slope }
        // Newton's method on z = -log(1 - u), where the shoulder is nearly straight. Five steps reach Double precision.
        let target = -log((1 - x) / (1 - Self.kneeHeight))
        var z = target / (steepness + 1)
        for _ in 0..<5 {
            let rest = exp(-z), u = 1 - rest
            z -= (z + u * (steepness + bend * u) - target) / (1 + rest * (steepness + 2 * bend * u))
        }
        return 1 - (1 - knee) * exp(-z)
    }
}
