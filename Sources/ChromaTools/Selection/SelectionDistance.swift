import ChromaCore

enum SelectionDistance {
    /// Exact squared Euclidean distance via row scans and the lower envelope of column parabolas.
    static func squared(from mask: GrayBuffer, inside: Bool) -> [Float] {
        let width = mask.width, height = mask.height
        let infinity = Float(width) * Float(width) + Float(height) * Float(height) + 1
        var rows = [Float](repeating: infinity, count: mask.data.count)
        var output = [Float](repeating: .infinity, count: mask.data.count)
        mask.data.withUnsafeBufferPointer { source in
            rows.withUnsafeMutableBufferPointer { rowDistance in
                for y in 0..<height {
                    let row = y * width
                    var nearest = -2 * (width + height)
                    for x in 0..<width {
                        if (source[row + x] >= 128) == inside { nearest = x }
                        let dx = Float(x - nearest)
                        rowDistance[row + x] = min(infinity, dx * dx)
                    }
                    nearest = 2 * (width + height)
                    for x in (0..<width).reversed() {
                        if (source[row + x] >= 128) == inside { nearest = x }
                        let dx = Float(nearest - x)
                        rowDistance[row + x] = min(rowDistance[row + x], dx * dx)
                    }
                }
            }
        }
        var centers = [Int](repeating: 0, count: height)
        var breaks = [Float](repeating: 0, count: height + 1)
        rows.withUnsafeBufferPointer { rowDistance in
            output.withUnsafeMutableBufferPointer { result in
                for x in 0..<width {
                    var count = 0
                    for y in 0..<height {
                        let cost = rowDistance[y * width + x]
                        guard cost < infinity else { continue }
                        var start = -Float.infinity
                        while count > 0 {
                            let previous = centers[count - 1]
                            // Algebraically equivalent to subtracting two squared coordinates.
                            start = Float(y + previous) / 2
                                + (cost - rowDistance[previous * width + x]) / (2 * Float(y - previous))
                            if start > breaks[count - 1] { break }
                            count -= 1
                            start = -.infinity
                        }
                        centers[count] = y
                        breaks[count] = start
                        count += 1
                    }
                    guard count > 0 else { continue }
                    breaks[count] = .infinity
                    var parabola = 0
                    for y in 0..<height {
                        while breaks[parabola + 1] < Float(y) { parabola += 1 }
                        let center = centers[parabola], dy = Float(y - center)
                        result[y * width + x] = dy * dy + rowDistance[center * width + x]
                    }
                }
            }
        }
        return output
    }
}
