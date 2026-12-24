import ChromaCore
import Foundation
import simd

/// Separable filtering of associated Float32 samples. Retains one output band
/// and at most four horizontally filtered rows, independent of the image height.
final class ScaledExportBands: CompositeBandSource {
    private struct CubicTap {
        let indices: SIMD4<Int>
        let weights: SIMD3<Float>

        func interpolate(_ a: SIMD4<Float>, _ b: SIMD4<Float>, _ c: SIMD4<Float>, _ d: SIMD4<Float>) -> SIMD4<Float> {
            b + (a - b) * weights.x + (c - b) * weights.y + (d - b) * weights.z
        }
    }

    private struct Axis {
        let source: Int
        let target: Int

        // In units of 1/target source pixels, footprint boundaries are exact integers.
        func footprint(_ index: Int) -> Range<Int> {
            let start = index * source
            return start..<(start + source)
        }

        func overlap(_ footprint: Range<Int>, at sample: Int) -> Double {
            let start = max(footprint.lowerBound, sample * target)
            let end = min(footprint.upperBound, (sample + 1) * target)
            return Double(end - start)
        }

        // Catmull–Rom at pixel centers. Extend edge pixels outside the canvas.
        func cubic(_ index: Int) -> CubicTap {
            let center = (Double(index) + 0.5) * Double(source) / Double(target) - 0.5
            let first = Int(center.rounded(.down))
            let t = Float(center - Double(first))
            let t2 = t * t
            let t3 = t2 * t
            let weights = SIMD3(-0.5 * t + t2 - 0.5 * t3, 0.5 * t + 2 * t2 - 1.5 * t3, -0.5 * t2 + 0.5 * t3)
            let indices = SIMD4(max(0, first - 1), max(0, first), min(source - 1, first + 1), min(source - 1, first + 2))
            return CubicTap(indices: indices, weights: weights)
        }
    }

    static func outputSize(_ input: IntSize, scale: Double) throws -> IntSize {
        guard scale.isFinite, scale > 0, !input.isEmpty,
              let width = Int(exactly: (Double(input.width) * scale).rounded()),
              let height = Int(exactly: (Double(input.height) * scale).rounded()) else {
            throw IOError.writeFailed("invalid export dimensions or scale")
        }
        let size = IntSize(width: max(1, width), height: max(1, height))
        guard size == input || max(size.width, size.height, input.width, input.height) <= 300_000 else {
            throw IOError.writeFailed("scaled image exceeds the supported dimensions")
        }
        return size
    }

    static func source(_ input: any CompositeBandSource, scale: Double) throws -> any CompositeBandSource {
        let size = try outputSize(input.size, scale: scale)
        if size == input.size { return input }
        return ScaledExportBands(input, size: size)
    }

    let size: IntSize
    private let input: any CompositeBandSource
    private let xAxis: Axis
    private let yAxis: Axis
    private let bandHeight: Int
    private let columns: [CubicTap]
    private var rows = 0..<0
    private var pixels: [SIMD4<Float>] = []
    private var filteredRows: [(index: Int, pixels: [SIMD4<Float>])] = []

    private init(_ input: any CompositeBandSource, size: IntSize) {
        self.input = input
        self.size = size
        let xAxis = Axis(source: input.size.width, target: size.width)
        self.xAxis = xAxis
        columns = size.width > input.size.width ? (0..<size.width).map { xAxis.cubic($0) } : []
        yAxis = Axis(source: input.size.height, target: size.height)
        bandHeight = max(1, min(64, (4 << 20) / (size.width * MemoryLayout<SIMD4<Float>>.stride)))
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        guard (0..<size.height).contains(row) else { throw IOError.writeFailed("invalid scaled export row") }
        if !rows.contains(row) {
            let first = row / bandHeight * bandHeight
            let next = first..<min(first + bandHeight, size.height)
            pixels = try [SIMD4<Float>](unsafeUninitializedCapacity: next.count * size.width) { output, initialized in
                for y in next {
                    try Task.checkCancellation()
                    try writeRow(y, to: output.baseAddress! + initialized)
                    initialized += size.width
                }
            }
            rows = next
        }
        try pixels.withUnsafeBytes { bytes in
            var band = CompositeBand(rows: rows, bytesPerRow: size.width * 16, pixels: bytes)
            band.format = .rgba32f
            try consume(band)
        }
    }

    private func writeRow(_ y: Int, to target: UnsafeMutablePointer<SIMD4<Float>>) throws {
        if size.height < input.size.height {
            let span = yAxis.footprint(y)
            var sums = [SIMD4<Double>](repeating: .zero, count: size.width)
            try sums.withUnsafeMutableBufferPointer { sums in
                for row in span.lowerBound / size.height...(span.upperBound - 1) / size.height {
                    try Task.checkCancellation()
                    let weight = yAxis.overlap(span, at: row)
                    let samples = try horizontalRow(row)
                    samples.withUnsafeBufferPointer { samples in
                        for x in sums.indices { sums[x] += SIMD4<Double>(samples[x]) * weight }
                    }
                }
                let normalization = Double(input.size.height)
                for x in sums.indices { (target + x).initialize(to: resolved(SIMD4<Float>(sums[x] / normalization))) }
            }
        } else if size.height > input.size.height {
            let tap = yAxis.cubic(y)
            let a = try horizontalRow(tap.indices.x), b = try horizontalRow(tap.indices.y)
            let c = try horizontalRow(tap.indices.z), d = try horizontalRow(tap.indices.w)
            for x in 0..<size.width {
                (target + x).initialize(to: resolved(tap.interpolate(a[x], b[x], c[x], d[x])))
            }
        } else {
            let samples = try horizontalRow(y)
            for x in 0..<size.width { (target + x).initialize(to: resolved(samples[x])) }
        }
    }

    private func horizontalRow(_ row: Int) throws -> [SIMD4<Float>] {
        if let cached = filteredRows.first(where: { $0.index == row }) { return cached.pixels }
        var samples: [SIMD4<Float>] = []
        try input.withBand(containing: row) { band in
            guard band.rows.contains(row), band.rows.upperBound <= input.size.height,
                  band.bytesPerRow >= input.size.width * band.format.bytesPerPixel,
                  band.rows.count <= band.pixels.count / band.bytesPerRow else {
                throw IOError.writeFailed("the compositor returned an invalid export band")
            }
            samples = (0..<size.width).map { x in horizontalPixel(x, row: row, band: band) }
        }
        guard !samples.isEmpty else { throw IOError.writeFailed("the compositor did not supply export pixels") }
        let capacity = size.height > input.size.height ? 4 : 1
        if filteredRows.count == capacity { filteredRows.removeFirst() }
        filteredRows.append((row, samples))
        return samples
    }

    private func horizontalPixel(_ x: Int, row: Int, band: CompositeBand) -> SIMD4<Float> {
        if size.width < input.size.width {
            let span = xAxis.footprint(x)
            var sum = SIMD4<Double>.zero
            for sample in span.lowerBound / size.width...(span.upperBound - 1) / size.width {
                sum += SIMD4<Double>(band.pixel(x: sample, y: row)) * xAxis.overlap(span, at: sample)
            }
            return SIMD4<Float>(sum / Double(input.size.width))
        }
        if size.width > input.size.width {
            let tap = columns[x]
            let i = tap.indices
            return tap.interpolate(band.pixel(x: i.x, y: row), band.pixel(x: i.y, y: row),
                                   band.pixel(x: i.z, y: row), band.pixel(x: i.w, y: row))
        }
        return band.pixel(x: x, y: row)
    }

    private func resolved(_ pixel: SIMD4<Float>) -> SIMD4<Float> {
        // Clamp coverage overshoot after both passes while preserving straight color.
        guard pixel.w > 0 else { return .zero }
        return pixel.w > 1 ? pixel / pixel.w : pixel
    }
}
