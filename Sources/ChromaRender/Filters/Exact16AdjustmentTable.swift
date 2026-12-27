import ChromaCore
import Foundation

// For channel-only functions that can amplify an input rounding error (very narrow Curves
// segments, high Levels gamma or Exposure near black), evaluate the native domain in Double.
// The GPU uses the table's Float32 result before mixing coverage and encoding each band.
enum Exact16AdjustmentTable {
    static func make(_ adjustment: Adjustment) -> [SIMD4<Float>] {
        switch adjustment {
        case .levels(let p):
            let red = levels(p.red), green = levels(p.green), blue = levels(p.blue), master = levels(p.rgb)
            return table { SIMD3(master(red($0)), master(green($0)), master(blue($0))) }
        case .curves(let p):
            let red = AdjustmentCurve(p.red), green = AdjustmentCurve(p.green), blue = AdjustmentCurve(p.blue)
            let master = AdjustmentCurve(p.rgb)
            return table { SIMD3(curve(master, curve(red, $0)), curve(master, curve(green, $0)),
                                 curve(master, curve(blue, $0))) }
        case .exposure(let p):
            let gain = exp2(Double(p.exposure))
            let offset = Double(p.offset), tone = Double(p.toneGamma), power = 1 / (max(0.01, Double(p.gamma)) * tone)
            return table { x in SIMD3(repeating: pow(clamp(pow(x, tone) * gain + offset, 0, 1), power)) }
        case .brightnessContrast(let p) where !p.usesEarlierFormula:
            let curve = BrightnessContrastCurve(p)
            return table { SIMD3(repeating: curve($0)) }
        case .brightnessContrast(let p):
            let gain = exp2(-2.5 * Double(p.brightness) / 150)
            let contrast = Double(p.contrast) / 100
            return table { c in
                let x = c / (c + (1 - c) * gain)
                let y = contrast < 0 ? x + (0.5 - x) * -contrast
                    : x + 2 * contrast * (2 * x - 1) * x * (1 - x)
                return SIMD3(repeating: clamp(y, 0, 1))
            }
        default:
            preconditionFailure("The adjustment needs all color channels.")
        }
    }

    private static func table(_ evaluate: (Double) -> SIMD3<Double>) -> [SIMD4<Float>] {
        (0...65535).map { code in SIMD4(SIMD3<Float>(evaluate(Double(code) / 65535)), 0) }
    }

    private static func levels(_ p: LevelsChannel) -> (Double) -> Double {
        let black = Double(p.inputBlack), range = max(Double(p.inputWhite) - black, 1e-6)
        let low = Double(p.outputBlack), delta = Double(p.outputWhite) - low
        let gamma = 1 / max(0.01, Double(p.gamma))
        return { x in clamp(low + delta * pow(clamp((x - black) / range, 0, 1), gamma), 0, 1) }
    }

    private static func curve(_ curve: AdjustmentCurve, _ x: Double) -> Double {
        let rows = curve.segments
        guard let first = rows.first, x > Double(first.x) else { return Double(curve.first) }
        guard x < Double(rows[rows.count - 2].y) else { return Double(curve.last) }
        var low = 0, high = rows.count / 2 - 1
        while low < high {
            let mid = (low + high) / 2
            if x <= Double(rows[mid * 2].y) { high = mid } else { low = mid + 1 }
        }
        let p = SIMD4<Double>(rows[low * 2]), m = SIMD4<Double>(rows[low * 2 + 1])
        let t = (x - p.x) / (p.y - p.x)
        let d = p.w - p.z
        return clamp(p.z + t * (m.x + t * (3 * d - 2 * m.x - m.y + t * (m.x + m.y - 2 * d))), 0, 1)
    }
}
