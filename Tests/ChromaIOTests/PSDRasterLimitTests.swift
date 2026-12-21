import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

/// The writer and the reader hold a layer to the same size, so a saved file always opens again.
@Suite struct PSDRasterLimitTests {
    /// A layer that covers `size` with two painted pixels, one in each far corner.
    private func document(layer size: IntSize, depth: BitDepth) -> Document {
        let format = ColorMode.rgb.pixelFormat(for: depth)
        var raster = RasterContent(format: format)
        for p in [IntPoint.zero, IntPoint(x: size.width - 1, y: size.height - 1)] {
            raster.surface.fill(premultiplied: SIMD4(0.5, 0.25, 1, 1), in: IntRect(origin: p, size: IntSize(width: 1, height: 1)))
        }
        return Document(size: IntSize(width: 8, height: 8), pixelFormat: format,
                        layers: [Layer(name: "Wide", content: .pixels(raster))])
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func theWriterAndReaderAcceptTheSameLayers(depth: BitDepth) throws {
        // The widest layer a lowered limit admits, then one column more.
        let limit = 64 * 64 * 8, height = 64
        let widest = limit / height / min(ColorMode.rgb.pixelFormat(for: depth).bytesPerPixel, 8)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("limit.psd")
            func write(width: Int, limit: Int) throws {
                let document = document(layer: IntSize(width: width, height: height), depth: depth)
                try PSDStructure.$maximumLayerBytes.withValue(limit) {
                    try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
                }
            }
            func read() throws -> Document {
                try PSDStructure.$maximumLayerBytes.withValue(limit) { try PSDReader.read(Data(contentsOf: url)) }
            }
            try write(width: widest, limit: limit)
            let raster = try #require(try read().layers.first?.raster)
            #expect(PSDPixelRows.bounds(raster) == IntRect(size: IntSize(width: widest, height: height)))
            expectPixel(raster.pixel(atDocument: IntPoint(x: widest - 1, y: height - 1)), SIMD4(0.5, 0.25, 1, 1))

            #expect(throws: IOError.self) { try write(width: widest + 1, limit: limit) }
            try write(width: widest + 1, limit: .max)
            #expect(throws: IOError.self) { try read() }
        }
    }

    @Test func thirtyTwoBitLayersMayCoverAsManyPixelsAsSixteenBitOnes() throws {
        let largest = IntSize(width: 16384, height: 8192)
        for format in [PixelFormat.rgba16u, .rgba16f, .rgba32f] {
            try PSDStructure.checkLayerRaster(largest, format: format)
            #expect(throws: IOError.self) {
                try PSDStructure.checkLayerRaster(IntSize(width: largest.width + 1, height: largest.height), format: format)
            }
        }
    }
}
