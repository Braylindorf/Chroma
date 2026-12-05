import Accelerate

/// Three separable box passes approximate a Gaussian with sigma equal to half the feather radius.
package enum FeatherBlur {
    package static func widths(radius: Double) -> [Int] {
        guard radius.isFinite, radius > 0 else { return [] }
        let sigma = radius / 2
        let ideal = (4 * sigma * sigma + 1).squareRoot()
        let lower = max(1, Int(ideal) - (Int(ideal).isMultiple(of: 2) ? 1 : 0))
        let upper = lower + 2
        let passesAtLower = clamp(Int(((12 * sigma * sigma - Double(3 * lower * lower + 12 * lower + 9))
                                        / Double(-4 * lower - 4)).rounded()), 0, 3)
        return (0..<3).map { $0 < passesAtLower ? lower : upper }.filter { $0 > 1 }
    }

    /// Filter a plane that already includes the full input halo. Each pass emits only
    /// pixels with a complete kernel, so the last plane contains exactly the requested crop.
    static func crop(_ input: [Double], size: IntSize, widths: [Int]) -> [Double] {
        var samples = input
        var width = size.width, height = size.height
        for kernel in widths {
            samples = pass(samples, width: width, height: height, kernel: kernel)
            width -= kernel - 1
            samples = pass(samples, width: height, height: width, kernel: kernel)
            height -= kernel - 1
        }
        return samples
    }

    /// Filter each row and transpose so the next pass also reads contiguous samples.
    private static func pass(_ input: [Double], width: Int, height: Int, kernel: Int) -> [Double] {
        let columns = width - kernel + 1
        var sums = [Double](repeating: 0, count: columns * height)
        var output = sums
        input.withUnsafeBufferPointer { source in
            sums.withUnsafeMutableBufferPointer { destination in
                let src = source.baseAddress!, dst = destination.baseAddress!
                for row in 0..<height {
                    vDSP_vswsumD(src + row * width, 1, dst + row * columns, 1,
                                 vDSP_Length(columns), vDSP_Length(kernel))
                }
                var divisor = Double(kernel)
                vDSP_vsdivD(dst, 1, &divisor, dst, 1, vDSP_Length(destination.count))
                vDSP_mtransD(dst, 1, &output, 1, vDSP_Length(columns), vDSP_Length(height))
            }
        }
        return output
    }
}
