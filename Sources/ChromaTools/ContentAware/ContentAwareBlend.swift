import ChromaCore

/// A bounded harmonic correction, as in Spot Healing. Solve the difference to the donor on a
/// coarse grid and interpolate it under the full-resolution texture.
struct ContentAwareBlend {
    private let region: IntRect
    private let step: Int
    private let columns: Int
    private let correction: [SIMD4<Float>]

    init(mask: ContentAwareMask, backdrop: ContentAwarePixels, strength: Float,
         donor: (Int, Int) -> SIMD4<Float>) {
        let rect = mask.rect
        region = rect
        let step = SpotHealing.correctionStride(rect)
        self.step = step
        let columns = (rect.width - 1) / step + 3
        let rows = (rect.height - 1) / step + 3
        self.columns = columns
        var fixed = [Bool](repeating: true, count: columns * rows)
        var corrections = [SIMD4<Float>](repeating: .zero, count: fixed.count)
        var sum = SIMD4<Float>.zero
        var count: Float = 0
        for y in 0..<rows {
            for x in 0..<columns {
                let u = rect.x + (x - 1) * step, v = rect.y + (y - 1) * step
                let i = y * columns + x
                if mask[u, v] > 127 {
                    fixed[i] = false
                } else {
                    let a = backdrop[u, v], b = donor(u, v)
                    guard a.w > 0.015, b.w > 0.015 else { continue }
                    var delta = (a / a.w - b / b.w) * strength
                    delta.w = 0
                    corrections[i] = delta
                    sum += delta
                    count += 1
                }
            }
        }
        let mean = sum / max(count, 1)
        for i in fixed.indices where !fixed[i] { corrections[i] = mean }
        for _ in 0..<(max(rows, columns) * 2) {
            var change: Float = 0
            for y in 1..<(rows - 1) {
                for x in 1..<(columns - 1) {
                    let i = y * columns + x
                    guard !fixed[i] else { continue }
                    let average = (corrections[i - 1] + corrections[i + 1]
                                   + corrections[i - columns] + corrections[i + columns]) * 0.25
                    let delta = (average - corrections[i]) * 1.65
                    corrections[i] += delta
                    change = max(change, abs(delta.x), abs(delta.y), abs(delta.z))
                }
            }
            if change < 0.0005 { break }
        }
        correction = corrections
    }

    func apply(_ pixel: SIMD4<Float>, x: Int, y: Int) -> SIMD4<Float> {
        let u = x - region.x, v = y - region.y
        let col = u / step + 1, row = v / step + 1
        let tx = Float(u % step) / Float(step), ty = Float(v % step) / Float(step)
        let i = row * columns + col
        let a = correction[i] + (correction[i + 1] - correction[i]) * tx
        let b = correction[i + columns] + (correction[i + columns + 1] - correction[i + columns]) * tx
        return pixel + (a + (b - a) * ty) * pixel.w
    }
}
