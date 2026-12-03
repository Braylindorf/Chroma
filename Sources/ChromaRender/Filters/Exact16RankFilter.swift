import ChromaCore

enum Exact16RankFilter: Sendable {
    case median(step: Int, extent: Int)
    case oil(radius: Int, cleanliness: Double)

    init?(_ filter: Filter) {
        switch filter {
        case .median(let radius):
            guard radius >= 1 else { return nil }
            let r = Int(radius)
            let step = max(1, (r + 5) / 6)
            self = .median(step: step, extent: r / step)
        case .oilPaint(let radius, let cleanliness):
            guard radius >= 1 else { return nil }
            self = .oil(radius: Int(radius), cleanliness: Double(clamp(cleanliness, 0, 10)) * 0.065)
        default:
            return nil
        }
    }

    @inline(__always)
    private static func luma(_ words: SIMD4<UInt16>) -> UInt64 {
        let rgba = SIMD4<UInt64>(clamping: words)
        return (rgba.x * 299 + rgba.y * 587 + rgba.z * 114) * rgba.w
    }

    func pixel(_ p: IntPoint, in source: inout Exact16FilterSource) -> SIMD4<Float> {
        switch self {
        case .median(let step, let extent):
            let side = 2 * extent + 1
            let count = side * side
            let ranked = withUnsafeTemporaryAllocation(of: UInt64.self, capacity: count) { values in
                for row in 0..<side {
                    let y = p.y + (row - extent) * step
                    for column in 0..<side {
                        let x = p.x + (column - extent) * step
                        let index = row * side + column
                        // At most 169 taps. Row-major order breaks exact luma ties.
                        values.initializeElement(at: index, to: (Self.luma(source.words(x, y)) << 8) | UInt64(index))
                    }
                }
                return Self.medianKey(values)
            }
            let index = Int(ranked & 255)
            return PixelConversion.unpackRGBA16(source.words(p.x + (index % side - extent) * step,
                                                            p.y + (index / side - extent) * step))
        case .oil(let radius, let cleanliness):
            let side = UInt128(radius + 1), count = side * side
            var bestVariance = UInt128.max
            var best = SIMD4<Double>.zero
            var average = SIMD4<Double>.zero
            for sy in [-1, 1] {
                for sx in [-1, 1] {
                    var sum = SIMD4<Double>.zero
                    var tones: UInt128 = 0
                    var squares: UInt128 = 0
                    for y in 0...radius {
                        for x in 0...radius {
                            let words = source.words(p.x + sx * x, p.y + sy * y)
                            let value = SIMD4<Double>(words) / 65535
                            sum += value * SIMD4(value.w, value.w, value.w, 1)
                            let tone = UInt128(Self.luma(words))
                            tones += tone
                            squares += tone * tone
                        }
                    }
                    // All quadrants have the same tap count. The integer numerator
                    // compares their variances exactly, including almost-flat quadrants.
                    let variance = count * squares - tones * tones
                    let mean = sum / Double(count)
                    if variance < bestVariance {
                        bestVariance = variance
                        best = mean
                    }
                    average += mean * 0.25
                }
            }
            return SIMD4<Float>(best + (average - best) * cleanliness)
        }
    }

    /// Partitions only the side that contains the middle key.
    private static func medianKey(_ values: UnsafeMutableBufferPointer<UInt64>) -> UInt64 {
        let middle = values.count / 2
        var low = 0
        var high = values.count - 1
        while low < high {
            var i = low, j = high
            let pivot = values[(low + high) / 2]
            while i <= j {
                while values[i] < pivot { i += 1 }
                while values[j] > pivot { j -= 1 }
                if i <= j {
                    values.swapAt(i, j)
                    i += 1
                    j -= 1
                }
            }
            if middle <= j { high = j }
            else if middle >= i { low = i }
            else { break }
        }
        return values[middle]
    }
}
