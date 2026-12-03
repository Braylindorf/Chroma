import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct ColorModeRoundTripTests {
    static let modes = ColorMode.allCases.filter(\.isEditingSupported)
    static let cases = modes.flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    @Test(arguments: cases)
    func layeredAndTIFF(_ mode: ColorMode, _ depth: BitDepth) throws {
        let size = IntSize(width: 11, height: 3)
        let sample = RGBA(r: 0.2, g: 0.42, b: 0.68)
        var pixels = PixelBuffer(width: size.width, height: size.height, fill: sample)
        pixels.setPixel(10, 2, RGBA.white.premultiplied)
        let layer = Layer.pixels("Mode fixture", buffer: pixels, format: .rgba16f)
        var document = Document(size: size, pixelFormat: .rgba16f, layers: [layer])
        if mode == .cmyk {
            document = try document.convertedInks(profile: .generic(), format: depth == .eight ? .cmyk8 : .cmyk16)
            document.pixelAspectRatio = PixelAspectRatio.presets[3]
            let source = try #require(document.activeLayer?.inkRaster)
            try withIOTestDirectory { dir in
                for format in [ExportFormat.chroma, .psd, .tiff] {
                    let url = dir.appendingPathComponent("plates." + format.fileExtension)
                    try DocumentIO.exportInks(document, format: format, options: .init(), to: url)
                    let restored = try DocumentIO.read(from: url)
                    #expect(restored.colorMode == mode && restored.bitDepth == depth)
                    #expect(restored.cmykProfile?.bytes == document.cmykProfile?.bytes)
                    if format != .tiff {
                        #expect(restored.activeLayer?.name == layer.name)
                        #expect(restored.pixelAspectRatio == document.pixelAspectRatio)
                    }
                    let raster = try #require(restored.activeLayer?.inkRaster)
                    for point in [IntPoint.zero, IntPoint(x: 10, y: 2)] {
                        #expect(raster.sample(at: point) == source.sample(at: point))
                    }
                }
            }
            return
        }
        document.convertColorMode(to: mode, depth: depth)
        document.pixelAspectRatio = PixelAspectRatio.presets[3]
        let expected = try #require(document.activeLayer?.raster)
        let flattened = expected.read(documentRect: document.bounds)
        try withIOTestDirectory { dir in
            for format in [ExportFormat.chroma, .psd, .tiff] {
                let url = dir.appendingPathComponent("sample." + format.fileExtension)
                try DocumentIO.export(document: document, flattened: flattened, format: format, options: ExportOptions(), to: url)
                let restored = try DocumentIO.read(from: url)
                #expect(restored.colorMode == mode, "\(format)")
                #expect(restored.bitDepth == depth, "\(format)")
                #expect(restored.pixelFormat == mode.pixelFormat(for: depth))
                if format != .tiff { #expect(restored.pixelAspectRatio == document.pixelAspectRatio) }
                if format == .chroma || (format == .psd && mode != .bitmap) {
                    #expect(restored.activeLayer?.name == layer.name)
                }
                let raster = try #require(restored.activeLayer?.raster)
                let tolerance: Float = mode == .lab && depth == .eight ? 0.02 : (format == .tiff ? 0.015 : 0.002)
                for point in [IntPoint(x: 0, y: 0), IntPoint(x: 10, y: 2)] {
                    let source = expected.pixel(atDocument: point)
                    let output = raster.pixel(atDocument: point)
                    for component in 0..<4 {
                        #expect(abs(output[component] - source[component]) <= tolerance,
                                "\(format) at \(point): \(output) vs. \(source)")
                    }
                }
            }
        }
    }

    @Test func storageConversionRespectsModeUntilModeChanges() {
        var doc = Document(size: IntSize(width: 3, height: 2), background: .black)
        doc.convertColorMode(to: .bitmap, depth: .one)
        doc.convertPixelFormat(to: .rgba32f)
        #expect(doc.bitDepth == .one && doc.pixelFormat == .rgba8)
        doc.convertColorMode(to: .rgb, depth: .thirtyTwo)
        #expect(doc.bitDepth == .thirtyTwo && doc.pixelFormat == .rgba32f)
        #expect(doc.activeLayer?.raster?.surface.format == .rgba32f)
    }

    @Test(arguments: ColorProfile.allCases)
    func floatTIFFAndPSDPreservePrecisionBeyondHalf(profile: ColorProfile) throws {
        let size = IntSize(width: 3, height: 2)
        let precise = SIMD4<Float>(-0.12345678, 0.45678912, 1.234567, 1)
        var raster = RasterContent(format: .rgba32f)
        raster.writeFloatPixels([SIMD4<Float>](repeating: precise, count: size.area), in: IntRect(size: size), selection: nil)
        let layer = Layer(name: "Float", content: .pixels(raster))
        let doc = Document(size: size, colorProfile: profile, pixelFormat: .rgba32f, layers: [layer])
        let composite = FloatFixture(size: size, pixels: raster.readFloatPixels(in: doc.bounds))
        try withIOTestDirectory { directory in
            for format in [ExportFormat.chroma, .psd, .tiff] {
                let url = directory.appendingPathComponent("precise." + format.fileExtension)
                try DocumentIO.export(document: doc, composite: composite, format: format, options: ExportOptions(), to: url)
                let restored = try DocumentIO.read(from: url)
                #expect(restored.bitDepth == .thirtyTwo, "\(format)")
                #expect(restored.colorProfile.digest == WorkingColorProfile.system(profile).digest, "\(format)")
                let loaded = try #require(restored.activeLayer?.raster).pixel(atDocument: .zero)
                #expect(abs(loaded.x - precise.x) < 0.000001, "\(format): \(loaded)")
                #expect(abs(loaded.y - precise.y) < 0.000001, "\(format): \(loaded)")
                #expect(abs(loaded.z - precise.z) < 0.000001, "\(format): \(loaded)")
            }
        }
    }
}

private final class FloatFixture: CompositeBandSource {
    let size: IntSize
    let pixels: [SIMD4<Float>]

    init(size: IntSize, pixels: [SIMD4<Float>]) {
        self.size = size
        self.pixels = pixels
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        try pixels.withUnsafeBytes {
            var band = CompositeBand(rows: 0..<size.height, bytesPerRow: size.width * PixelFormat.rgba32f.bytesPerPixel, pixels: $0)
            band.format = .rgba32f
            try consume(band)
        }
    }
}
