import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PixelFormatIOTests {
    @Test(arguments: [false, true])
    func rasterImportSelectsStorage(sixteenBit: Bool) throws {
        let pixels = PixelBuffer(width: 257, height: 9, fill: RGBA(r: 0.52, g: 0.76, b: 0.19, a: 0.49))
        try withIOTestDirectory { dir in
            let path = dir.appendingPathComponent("source.png")
            var options = ExportOptions()
            options.sixteenBit = sixteenBit
            try DocumentIO.export(pixels, colorProfile: .sRGB, resolution: 72,
                                  format: .png, options: options, to: path)
            let document = try DocumentIO.read(from: path)
            let format: PixelFormat = sixteenBit ? .rgba16u : .rgba8
            #expect(document.pixelFormat == format)
            let surface = try #require(document.activeLayer?.raster?.surface)
            #expect(surface.format == format)
            #expect(surface.tiles.count == 2)
            expectPixel(surface.pixel(at: IntPoint(x: 256, y: 8)), pixels.pixel(256, 8),
                        tolerance: sixteenBit ? 0.0006 : 0.004)
        }
    }

    @Test(arguments: [false, true])
    func psdImportSelectsStorageAndStreamsRowBlocks(sixteenBit: Bool) throws {
        let size = IntSize(width: 270, height: 129)
        let pixelFormat: PixelFormat = sixteenBit ? .rgba16u : .rgba8
        var pixels = PixelBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let alpha = Float((y & 127) + 1) / 128
                pixels.setPixel(x, y, SIMD4(Float(x & 255) / 255 * alpha, 0.14 * alpha, 0.62 * alpha, alpha))
            }
        }
        let origin = IntPoint(x: -33, y: 21)
        let layer = Layer.pixels("Plane order", buffer: pixels, at: origin, format: pixelFormat)
        let document = Document(size: size, pixelFormat: pixelFormat, layers: [layer])
        try withIOTestDirectory { dir in
            let path = dir.appendingPathComponent("row-blocks.psd")
            var options = ExportOptions()
            options.sixteenBit = sixteenBit
            options.embedColorProfile = false
            try DocumentIO.writePSD(document, flattened: pixels, options: options, to: path)
            let restored = try DocumentIO.read(from: path)
            #expect(restored.pixelFormat == pixelFormat)
            let expected = try #require(document.activeLayer?.raster)
            let read = try #require(restored.activeLayer?.raster)
            #expect(read.surface.format == pixelFormat)
            #expect(read.offset == origin)
            for y in [0, 63, 64, 127, 128] {
                for x in [0, 17, 128, 255, 256, 269] {
                    let point = IntPoint(x: x, y: y) + origin
                    expectPixel(read.pixel(atDocument: point), expected.pixel(atDocument: point), tolerance: 0.0006)
                }
            }
        }
    }
}
