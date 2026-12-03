import ChromaCore
import Foundation
import simd

/// Exact exports read associated Float32 bands and optionally resample with bilinear pixel-center mapping.
/// Two copied source rows bridge source band boundaries without re-requesting a retired band.
final class Exact16ExportBands: CompositeBandSource {
    private struct Tap {
        var lower: Int
        var upper: Int
        var weight: Float

        init(index: Int, from source: Int, to target: Int) {
            let p = (Double(index) + 0.5) * Double(source) / Double(target) - 0.5
            let i = Int(floor(p))
            lower = clamp(i, 0, source - 1)
            upper = clamp(i + 1, 0, source - 1)
            weight = Float(p - Double(i))
        }
    }

    let size: IntSize
    private let input: any CompositeBandSource
    private let columns: [Tap]
    private let bandHeight: Int
    private var rows: Range<Int> = 0..<0
    private var output: [SIMD4<Float>] = []
    private var sourceRows: [(index: Int, words: [SIMD4<Float>])] = []

    init(_ input: any CompositeBandSource, scale: Double) throws {
        guard scale.isFinite, scale > 0, !input.size.isEmpty,
              let width = Int(exactly: (Double(input.size.width) * scale).rounded()),
              let height = Int(exactly: (Double(input.size.height) * scale).rounded()) else {
            throw IOError.writeFailed("invalid exact 16-bit export dimensions or scale")
        }
        self.input = input
        size = IntSize(width: max(1, width), height: max(1, height))
        if size != input.size {
            _ = try FileIO.rasterByteCount(width: size.width, height: size.height, stride: PixelBuffer.bytesPerPixel)
        }
        bandHeight = max(1, min(64, (4 << 20) / (size.width * MemoryLayout<SIMD4<Float>>.stride)))
        columns = size == input.size ? [] : (0..<size.width).map { Tap(index: $0, from: input.size.width, to: max(1, width)) }
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        if columns.isEmpty {
            try input.withBand(containing: row, consume)
            return
        }
        if !rows.contains(row) {
            let first = row / bandHeight * bandHeight
            let band = first..<min(first + bandHeight, size.height)
            let stride = size.width
            let columns = self.columns
            output = try [SIMD4<Float>](unsafeUninitializedCapacity: band.count * stride) { output, initialized in
                for y in band {
                    try Task.checkCancellation()
                    let tap = Tap(index: y, from: input.size.height, to: size.height)
                    let top = try sourceRow(tap.lower), bottom = try sourceRow(tap.upper)
                    top.withUnsafeBufferPointer { top in
                        bottom.withUnsafeBufferPointer { bottom in
                            for column in columns {
                                let a = top[column.lower] * (1 - column.weight) + top[column.upper] * column.weight
                                let b = bottom[column.lower] * (1 - column.weight) + bottom[column.upper] * column.weight
                                output.initializeElement(at: initialized, to: a * (1 - tap.weight) + b * tap.weight)
                                initialized += 1
                            }
                        }
                    }
                }
            }
            rows = band
        }
        try output.withUnsafeBytes { pixels in
            var band = CompositeBand(rows: rows, bytesPerRow: size.width * MemoryLayout<SIMD4<Float>>.stride, pixels: pixels)
            band.format = .rgba32f
            try consume(band)
        }
    }

    private func sourceRow(_ index: Int) throws -> [SIMD4<Float>] {
        if let row = sourceRows.first(where: { $0.index == index }) { return row.words }
        var output: [SIMD4<Float>] = []
        try input.withBand(containing: index) { band in
            output = (0..<input.size.width).map { band.pixel(x: $0, y: index) }
        }
        if sourceRows.count == 2 { sourceRows.removeFirst() }
        sourceRows.append((index, output))
        return output
    }
}
