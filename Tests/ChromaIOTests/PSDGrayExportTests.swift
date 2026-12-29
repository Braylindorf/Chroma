import ChromaCore
import CoreGraphics
import Foundation
import ImageIO
import PrismColorCore
import Testing
@testable import ChromaIO

extension PSDDepthTests {
    @Test func nativeSaveKeepsAssumedFloatGrayExportCurve() throws {
        let input = try read(file(depth: 32, mode: 1, planes: [floats([0.25, 0.5])])).document
        let pixels = try #require(input.activeLayer?.raster?.read(documentRect: input.bounds))
        try withIOTestDirectory { directory in
            let native = directory.appendingPathComponent("gray.chroma")
            try DocumentIO.writeNative(input, to: native)
            let reopened = try DocumentIO.read(from: native)
            for document in [input, reopened] {
                #expect(document.colorProfile.origin == .assumed)
                let url = directory.appendingPathComponent("gray.png")
                try DocumentIO.export(document: document, flattened: pixels, format: .png, options: .init(), to: url)
                let bytes = try Data(contentsOf: url)
                let profile = try #require(try RasterICC.read(bytes, container: .png))
                #expect(profile == WorkingColorProfile.genericGray().bytes)
            }
        }
    }

    @Test(arguments: [ToneCurve.identity, .gamma(1.8), .gamma(2.6)])
    func floatGrayExportMatchesCanvas(curve: ToneCurve) throws {
        let profile = try ICCWriter.gray(white: .d65, curve: curve, description: "Gray", copyright: "Chroma")
        let document = try read(file(depth: 32, mode: 1, planes: [floats(Array(repeating: 0.25, count: 16))],
                                     resources: resource(1039, profile.bytes))).document
        try verifyGrayExport(document)
    }

    @Test(arguments: [CGColorSpace.acescgLinear, CGColorSpace.rommrgb].map { $0 as String })
    func convertedRGBExportMatchesCanvas(space: String) throws {
        let bytes = try #require(CGColorSpace(name: space as CFString)?.copyICCData())
        let pixels = PixelBuffer(width: 16, height: 8, fill: RGBA(r: 0.25, g: 0.25, b: 0.25))
        let layer = Layer.pixels("Gray", buffer: pixels, format: .rgba32f)
        var document = Document(size: pixels.size, pixelFormat: .rgba32f, layers: [layer])
        document.colorProfile = try WorkingColorProfile(bytes: bytes as Data, origin: .assigned)
        document.convertColorMode(to: .grayscale, depth: .thirtyTwo)
        try verifyGrayExport(document)
    }

    @Test func floatGrayExportWithoutEmbedding() throws {
        let profile = try ICCWriter.gray(white: .d65, curve: .identity, description: "Linear gray", copyright: "Chroma")
        let input = try read(file(depth: 32, mode: 1, planes: [floats(Array(repeating: 0.25, count: 16))],
                                  resources: resource(1039, profile.bytes))).document
        let pixels = try #require(input.activeLayer?.raster?.read(documentRect: input.bounds))
        try withIOTestDirectory { directory in
            for format in [ExportFormat.png, .bmp] {
                let url = directory.appendingPathComponent("gray.\(format.fileExtension)")
                var options = ExportOptions()
                options.embedColorProfile = false
                try DocumentIO.export(document: input, flattened: pixels, format: format, options: options, to: url)
                let bytes = try Data(contentsOf: url)
                #expect(try RasterICC.read(bytes, container: format == .png ? .png : .bitmap) == nil)
                let image = try DocumentIO.read(from: url)
                let code = try #require(image.activeLayer?.raster?.pixel(atDocument: .zero).x)
                // Untagged gray keeps device codes. Untagged RGB encodes linear 0.25 as sRGB.
                #expect(Int((code * 255).rounded()) == (format == .png ? 64 : 137))
            }
        }
    }

    private func verifyGrayExport(_ document: Document) throws {
        let raster = try #require(document.activeLayer?.raster)
        let pixels = raster.read(documentRect: document.bounds)
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let color = try #require(CGColor(colorSpace: document.colorProfile.cgColorSpace, components: [0.25, 0.25, 0.25, 1]))
        let expected = try #require(color.converted(to: linear, intent: .relativeColorimetric, options: nil)?.components?[1])
        try withIOTestDirectory { directory in
            for format in [ExportFormat.png, .tiff, .jpeg] {
                for wide in [false, true] where !wide || format == .png {
                    let url = directory.appendingPathComponent("gray.\(format.fileExtension)")
                    var options = ExportOptions()
                    options.quality = 1
                    options.sixteenBit = wide
                    try DocumentIO.export(document: document, flattened: pixels, format: format, options: options, to: url)
                    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
                    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                    #expect(image.colorSpace?.model == .monochrome)
                    let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue
                    let actual = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 32, bytesPerRow: 16,
                                                        space: linear, bitmapInfo: info))
                    actual.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    let light = try #require(actual.data?.load(fromByteOffset: 4, as: Float.self))
                    #expect(abs(Double(light) - expected) < 0.003, "\(format), wide \(wide)")
                }
            }
        }
    }
}
