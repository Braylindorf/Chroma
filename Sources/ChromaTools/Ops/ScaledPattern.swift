import ChromaCore
import Foundation

/// Samples a repeating pattern at another size, in document space and associated color. Reducing averages everything a
/// pixel covers. Enlarging interpolates between pixel centers, including across the repeat. A 32-bit layer reads the
/// pattern's Float32 pixels, whose colors can lie outside 0 to 1.
///
/// The vertical half of the work is the same along a row, so it is kept for the row read last. Read rows in order and
/// from one thread.
final class ScaledPattern {
    private let size: IntSize
    private let origin: IntPoint
    /// Pattern pixels per document pixel.
    private let step: Double
    private let extended: Bool
    /// The pattern when enlarging, and its running sums (one column and row larger) when reducing.
    private let pixels: [SIMD4<Float>]
    private let sums: [SIMD4<Double>]
    private var currentRow: Int?
    private var blended: [SIMD4<Float>]
    private var summed: [SIMD4<Double>]

    /// Nil at 100%, where a fill reads the pattern itself.
    init?(pattern: Pattern, percent: Double, origin: IntPoint, format: PixelFormat) {
        let scale = percent.isFinite ? clamp(percent, 1, 1000) : 100
        guard scale != 100, !pattern.isEmpty else { return nil }
        size = pattern.size
        self.origin = origin
        step = 100 / scale
        extended = format == .rgba32f
        let table = Self.table(of: pattern, for: format)
        pixels = scale > 100 ? table : []
        sums = scale > 100 ? [] : Self.sums(of: table, size: size)
        blended = scale > 100 ? Array(repeating: .zero, count: size.width) : []
        summed = scale > 100 ? [] : Array(repeating: .zero, count: size.width + 1)
    }

    /// The pattern's pixels row by row, at the precision a layer in `format` keeps.
    static func table(of pattern: Pattern, for format: PixelFormat) -> [SIMD4<Float>] {
        let width = pattern.width
        return switch format {
        case .rgba16u: (0..<pattern.size.area).map { pattern.exactPremultipliedPixel(atX: $0 % width, y: $0 / width) }
        case .rgba32f: (0..<pattern.size.area).map { pattern.floatPremultipliedPixel(atX: $0 % width, y: $0 / width) }
        default: pattern.premultipliedTable()
        }
    }

    @inline(__always)
    func pixel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        if currentRow != y { prepare(y) }
        let start = phase(x - origin.x, period: size.width)
        guard !blended.isEmpty else {
            let sum = summed.withUnsafeBufferPointer { Self.sum(to: start + step, in: $0) - Self.sum(to: start, in: $0) }
            let value = SIMD4<Float>(sum / (step * step))
            // Subtracting sums can leave a trace outside the range.
            let alpha = clamp(value.w, 0, 1)
            if extended { return alpha > 1e-7 ? SIMD4(value.x, value.y, value.z, alpha) : .zero }
            return SIMD4(clamp(value.x, 0, alpha), clamp(value.y, 0, alpha), clamp(value.z, 0, alpha), alpha)
        }
        let (a, b, weight) = neighbors(start, period: size.width)
        return blended.withUnsafeBufferPointer { $0[a] + ($0[b] - $0[a]) * weight }
    }

    private func prepare(_ y: Int) {
        currentRow = y
        let start = phase(y - origin.y, period: size.height)
        if pixels.isEmpty {
            let stride = size.width + 1
            for column in 0..<stride {
                func sum(to end: Double) -> SIMD4<Double> {
                    let repeats = floor(end / Double(size.height)), rest = end - repeats * Double(size.height)
                    let row = min(Int(rest), size.height - 1)
                    let a = sums[row * stride + column], b = sums[(row + 1) * stride + column]
                    return a + (b - a) * (rest - Double(row)) + sums[size.height * stride + column] * repeats
                }
                summed[column] = sum(to: start + step) - sum(to: start)
            }
        } else {
            let (a, b, weight) = neighbors(start, period: size.height)
            for column in 0..<size.width {
                let top = pixels[a * size.width + column]
                blended[column] = top + (pixels[b * size.width + column] - top) * weight
            }
        }
    }

    /// Where a document pixel starts in the pattern, from 0 to `period`.
    @inline(__always)
    private func phase(_ offset: Int, period: Int) -> Double {
        let value = Double(offset) * step, length = Double(period)
        return value - floor(value / length) * length
    }

    /// The two pattern pixels whose centers lie around a document pixel's center, and the share of the second.
    @inline(__always)
    private func neighbors(_ start: Double, period: Int) -> (Int, Int, Float) {
        let center = start + (step - 1) / 2, low = floor(center)
        let first = low < 0 ? period - 1 : Int(low)
        return (first, first + 1 == period ? 0 : first + 1, Float(center - low))
    }

    /// The sum of a repeating row from 0 to `end`, which can lie inside a pixel.
    @inline(__always)
    private static func sum(to end: Double, in sums: UnsafeBufferPointer<SIMD4<Double>>) -> SIMD4<Double> {
        let period = sums.count - 1
        let repeats = floor(end / Double(period)), rest = end - repeats * Double(period)
        let index = min(Int(rest), period - 1)
        return sums[index] + (sums[index + 1] - sums[index]) * (rest - Double(index)) + sums[period] * repeats
    }

    private static func sums(of table: [SIMD4<Float>], size: IntSize) -> [SIMD4<Double>] {
        let stride = size.width + 1
        var sums = [SIMD4<Double>](repeating: .zero, count: stride * (size.height + 1))
        for y in 0..<size.height {
            var row = SIMD4<Double>.zero
            for x in 0..<size.width {
                row += SIMD4<Double>(table[y * size.width + x])
                sums[(y + 1) * stride + x + 1] = sums[y * stride + x + 1] + row
            }
        }
        return sums
    }
}
