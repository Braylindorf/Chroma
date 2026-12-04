import ChromaCore
import CoreGraphics
import Foundation
import simd

/// An area of a document as one opaque image in the document's own profile, with transparency as paper.
/// The image composites nothing until it is drawn, and then holds only a band of rows, so a page never needs a
/// buffer of its own size. Create and draw it on one thread.
package final class PrintRaster {
    /// What the image covers, in document pixels. It starts and ends on whole blocks, so it can reach past the canvas.
    package let area: IntRect
    package let image: CGImage
    private let provider: ExportRasterProvider

    /// `reduction` averages blocks of that many pixels a side into one. `composite` supplies the visible pixels of the
    /// rectangle it is given, and is never called for native CMYK, whose inks are read directly.
    package init(_ document: Document, region: IntRect, reduction: Int = 1, isCancelled: @escaping () -> Bool = { false },
                 composite: (IntRect) throws -> any CompositeBandSource) throws {
        try Self.validate(document)
        let block = max(1, reduction)
        let clipped = region.intersection(document.bounds)
        guard !clipped.isEmpty else { throw IOError.writeFailed("there is nothing to print here") }
        let origin = IntPoint(x: clipped.minX / block * block, y: clipped.minY / block * block)
        let source = IntRect(x: origin.x, y: origin.y, width: clipped.maxX - origin.x, height: clipped.maxY - origin.y)
            .expandedToBlocks(block, within: document.bounds)
        let input = document.colorMode == .cmyk ? InkBands(document, region: source) : try composite(source)
        let bands = PrintBands(input, block: block, isCancelled: isCancelled)
        let layout = try RasterExportLayout(opaqueDocument: document, depth: document.bitDepth.rawValue > 8 ? 16 : 8)
        provider = try ExportRasterProvider(bands, layout: layout)
        guard let image = layout.image(size: bands.size, provider: provider.makeProvider(sequential: true)) else {
            throw IOError.writeFailed("could not create the page image")
        }
        self.image = image
        area = IntRect(x: origin.x, y: origin.y, width: bands.size.width * block, height: bands.size.height * block)
    }

    /// Throws what stopped the image from being read, after drawing it.
    package func checkError() throws { try provider.checkError() }

    /// Refuses a document whose pixels or profile can't be printed, before any of it is read.
    package static func validate(_ document: Document) throws {
        let size = document.size
        guard !size.isEmpty, size.width <= 300_000, size.height <= 300_000 else {
            throw IOError.writeFailed("the canvas is empty or too large to print")
        }
        if document.colorMode == .cmyk { return try document.validateInkStack() }
        let profile = document.colorProfile
        if profile.graySpace != nil { try profile.requireGray(.export, depth: document.bitDepth) }
        else if document.colorMode == .rgb { try profile.requireRGB(.export, depth: document.bitDepth) }
    }
}

private extension IntRect {
    /// Grows the far edges to whole blocks from the origin, as far as `bounds` allows.
    func expandedToBlocks(_ block: Int, within bounds: IntRect) -> IntRect {
        func length(_ length: Int, _ limit: Int) -> Int { min((length + block - 1) / block * block, limit) }
        return IntRect(x: x, y: y, width: length(width, bounds.maxX - x), height: length(height, bounds.maxY - y))
    }
}

/// Averages square blocks of associated samples. A block cut by the canvas edge averages the pixels it has.
private final class PrintBands: CompositeBandSource {
    let size: IntSize
    private let input: any CompositeBandSource
    private let block: Int
    private let isCancelled: () -> Bool
    private let bandHeight: Int
    private var rows = 0..<0
    private var output: [SIMD4<Float>] = []

    init(_ input: any CompositeBandSource, block: Int, isCancelled: @escaping () -> Bool) {
        self.input = input
        self.block = block
        self.isCancelled = isCancelled
        size = IntSize(width: (input.size.width + block - 1) / block, height: (input.size.height + block - 1) / block)
        bandHeight = max(1, min(64, (4 << 20) / (size.width * MemoryLayout<SIMD4<Float>>.stride)))
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        if isCancelled() { throw CancellationError() }
        if block == 1 { return try input.withBand(containing: row, consume) }
        if !rows.contains(row) {
            let first = row / bandHeight * bandHeight
            let next = first..<min(first + bandHeight, size.height)
            output = [SIMD4<Float>](repeating: .zero, count: next.count * size.width)
            for y in next { try average(row: y, into: (y - first) * size.width) }
            rows = next
        }
        try output.withUnsafeBytes { pixels in
            var band = CompositeBand(rows: rows, bytesPerRow: size.width * MemoryLayout<SIMD4<Float>>.stride, pixels: pixels)
            band.format = .rgba32f
            try consume(band)
        }
    }

    private func average(row: Int, into start: Int) throws {
        let width = input.size.width
        let source = row * block..<min((row + 1) * block, input.size.height)
        var y = source.lowerBound
        while y < source.upperBound {
            try input.withBand(containing: y) { band in
                let end = min(source.upperBound, band.rows.upperBound)
                for y in y..<end {
                    for x in 0..<width { output[start + x / block] += band.pixel(x: x, y: y) }
                }
                y = end
            }
        }
        for x in 0..<size.width {
            let columns = min((x + 1) * block, width) - x * block
            output[start + x] /= Float(columns * source.count)
        }
    }
}

/// A native CMYK composite. The four components of each pixel are cyan, magenta, yellow and black over bare paper.
final class InkBands: CompositeBandSource {
    let size: IntSize
    private let document: Document
    private let origin: IntPoint
    private let bandHeight: Int
    private var rows = 0..<0
    private var packed: [SIMD4<Float>] = []

    init(_ document: Document, region: IntRect) {
        self.document = document
        size = region.size
        origin = region.origin
        bandHeight = max(1, min(64, (8 << 20) / (size.width * MemoryLayout<SIMD4<Float>>.stride)))
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        if !rows.contains(row) {
            try Task.checkCancellation()
            let first = row / bandHeight * bandHeight
            rows = first..<min(first + bandHeight, size.height)
            let document = self.document, origin = self.origin, width = size.width
            // Associated inks are the ink left on white paper, whatever the coverage.
            packed = ParallelIO.collect(count: rows.count) { index in
                document.mergedInkRow(at: IntPoint(x: origin.x, y: origin.y + first + index), width: width).map(\.ink)
            }.flatMap { $0 }
        }
        try packed.withUnsafeBytes { pixels in
            var band = CompositeBand(rows: rows, bytesPerRow: size.width * MemoryLayout<SIMD4<Float>>.stride, pixels: pixels)
            band.format = .rgba32f
            try consume(band)
        }
    }
}
