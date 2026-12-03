import ChromaCore
import CoreGraphics

/// Translated texture with a harmonic boundary correction. Solving for the
/// difference to the donor keeps the donor's gradients while matching the color
/// of the destination at the edge of the brush.
enum SpotHealing {
    static func ink(_ source: PaintImage, tip: BrushFootprint, area: IntRect,
                    canvas: IntRect) -> DabInk? {
        guard let donor = findDonor(source.pixel, tip: tip, area: area, canvas: canvas) else { return nil }
        let patch = readDonor(source, in: area.offset(by: donor), canvas: canvas)
        return blend(destination: { source.pixel($0, $1) }, donor: donor, tip: tip, area: area, canvas: canvas,
                     source: { source.pixel($0, $1) },
                     texture: { x, y in patch.pixel(x - donor.x - area.x, y - donor.y - area.y) })
    }

    static func preciseInk(_ sample: @escaping @Sendable (Int, Int) -> SIMD4<Float>,
                           tip: BrushFootprint, area: IntRect, canvas: IntRect, extended: Bool = false) -> DabInk? {
        guard let donor = findDonor(sample, tip: tip, area: area, canvas: canvas) else { return nil }
        return blend(destination: sample, donor: donor, tip: tip, area: area, canvas: canvas, source: sample,
                     texture: { x, y in
                         sample(clamp(x, canvas.minX, canvas.maxX - 1), clamp(y, canvas.minY, canvas.maxY - 1))
                     }, preserveExtendedColor: extended)
    }

    static func correctionStride(_ area: IntRect) -> Int { max(1, (max(area.width, area.height) + 47) / 48) }

    /// Keeps the donor's gradients while matching the paint target at the boundary.
    static func blend(destination: (Int, Int) throws -> SIMD4<Float>, donor: IntPoint, tip: BrushFootprint, area: IntRect,
                      canvas: IntRect, source: @Sendable (Int, Int) -> SIMD4<Float>,
                      texture: @escaping @Sendable (Int, Int) -> SIMD4<Float>,
                      preserveExtendedColor: Bool = false, clipDonor: Bool = false) rethrows -> DabInk {
        let stride = correctionStride(area)
        let columns = (area.width - 1) / stride + 3, rows = (area.height - 1) / stride + 3
        var fixed = [Bool](repeating: true, count: columns * rows)
        var correction = [SIMD4<Float>](repeating: .zero, count: columns * rows)
        var edgeSum = SIMD4<Float>.zero
        var edgeCount: Float = 0
        for row in 0..<rows {
            let y = area.y + (row - 1) * stride
            for column in 0..<columns {
                let x = area.x + (column - 1) * stride
                let index = row * columns + column
                if area.contains(IntPoint(x: x, y: y)), tip.weight(x, y) > 0.05 {
                    fixed[index] = false
                } else {
                    let u = clamp(x, canvas.minX, canvas.maxX - 1)
                    let v = clamp(y, canvas.minY, canvas.maxY - 1)
                    let sx = clamp(u + donor.x, canvas.minX, canvas.maxX - 1)
                    let sy = clamp(v + donor.y, canvas.minY, canvas.maxY - 1)
                    let delta = try destination(u, v) - source(sx, sy)
                    correction[index] = delta
                    edgeSum += delta
                    edgeCount += 1
                }
            }
        }
        let mean = edgeSum / max(edgeCount, 1)
        for i in fixed.indices where !fixed[i] { correction[i] = mean }
        // Successive over-relaxation on the coarse grid. The donor retains
        // full-resolution detail even when the correction grid is coarsened.
        let relaxation: Float = 1.65
        for _ in 0..<max(columns, rows) * 2 {
            var largestChange: Float = 0
            for row in 1..<(rows - 1) {
                for col in 1..<(columns - 1) {
                    let i = row * columns + col
                    if fixed[i] { continue }
                    let neighbors = correction[i - columns] + correction[i + columns]
                        + correction[i - 1] + correction[i + 1]
                    let change = (neighbors * 0.25 - correction[i]) * relaxation
                    correction[i] += change
                    largestChange = max(largestChange, abs(change.x), abs(change.y), abs(change.z), abs(change.w))
                }
            }
            if largestChange < 0.0005 { break }
        }
        return .replace { [correction] x, y, original in
            let sx = x + donor.x, sy = y + donor.y
            if clipDonor && !canvas.contains(IntPoint(x: sx, y: sy)) { return original }
            let u = x - area.x, v = y - area.y
            let col = u / stride + 1, row = v / stride + 1
            let tx = Float(u % stride) / Float(stride), ty = Float(v % stride) / Float(stride)
            let i = row * columns + col
            let top = correction[i] + (correction[i + 1] - correction[i]) * tx
            let bottom = correction[i + columns] + (correction[i + columns + 1] - correction[i + columns]) * tx
            let healed = texture(sx, sy) + top + (bottom - top) * ty
            let alpha = clamp(healed.w, 0, 1)
            if preserveExtendedColor {
                return alpha > 0 ? SIMD4(healed.x, healed.y, healed.z, alpha) : .zero
            }
            return SIMD4(clamp(healed.x, 0, alpha), clamp(healed.y, 0, alpha), clamp(healed.z, 0, alpha), alpha)
        }
    }

    private static func findDonor(_ sample: (Int, Int) -> SIMD4<Float>, tip: BrushFootprint, area: IntRect,
                                  canvas: IntRect) -> IntPoint? {
        // Compare matching points around the footprint and try nearby
        // translations in every direction, including closer ones for edges.
        let farX = max(2, Int((Double(tip.rect.width) * 0.85).rounded()))
        let farY = max(2, Int((Double(tip.rect.height) * 0.85).rounded()))
        var best: IntPoint?
        var bestScore = Float.infinity
        var bestIsInside = false
        let step = max(1, min(area.width, area.height) / 10)
        for scale in [1.0, 0.65, 1.5] {
            let dx = max(1, Int(Double(farX) * scale))
            let dy = max(1, Int(Double(farY) * scale))
            for sy in -1...1 {
                for sx in -1...1 where sx != 0 || sy != 0 {
                    let shift = IntPoint(x: sx * dx, y: sy * dy)
                    let donor = area.offset(by: shift)
                    let fits = canvas.contains(donor)
                    if bestIsInside && !fits { continue }
                    var score: Float = 0
                    var count: Float = 0
                    for y in Swift.stride(from: area.minY, to: area.maxY, by: step) {
                        for x in Swift.stride(from: area.minX, to: area.maxX, by: step) {
                            let w = tip.weight(x, y)
                            if w > 0.2 { continue }
                            let u = clamp(x + shift.x, canvas.minX, canvas.maxX - 1)
                            let v = clamp(y + shift.y, canvas.minY, canvas.maxY - 1)
                            let a = sample(x, y), b = sample(u, v)
                            let d = a - b
                            score += d.x * d.x + d.y * d.y + d.z * d.z + 2 * d.w * d.w
                            count += 1
                        }
                    }
                    // Avoid copying the blemish back from an overlapping donor.
                    let overlap = area.intersection(donor).area
                    let outside = area.area - canvas.intersection(donor).area
                    score = score / max(1, count) + Float(overlap + 4 * outside) * 0.025 / Float(area.area)
                    if (fits && !bestIsInside) || score < bestScore {
                        best = shift
                        bestScore = score
                        bestIsInside = fits
                    }
                }
            }
        }
        return best
    }

    private static func readDonor(_ image: PaintImage, in area: IntRect, canvas: IntRect) -> PixelBuffer {
        if canvas.contains(area) { return image.read(area) }
        var output = PixelBuffer(size: area.size)
        output.data.withUnsafeMutableBufferPointer { pixels in
            var i = 0
            for y in area.minY..<area.maxY {
                let v = clamp(y, canvas.minY, canvas.maxY - 1)
                for x in area.minX..<area.maxX {
                    let u = clamp(x, canvas.minX, canvas.maxX - 1)
                    writePaintPixel(image.pixel(u, v), pixels, i)
                    i += 4
                }
            }
        }
        return output
    }

}
