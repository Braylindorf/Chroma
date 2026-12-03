import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaUI
import Foundation
import ImageIO
import PrismColorCore
import Testing

@Suite struct HDRExportTests {
    @Test(arguments: [ExportFormat.exr, .hdr])
    func hdrDispatchReopensTheRenderedComposite(format: ExportFormat) throws {
        let size = IntSize(width: 9, height: 3)
        let area = IntRect(size: size)
        var lower = RasterContent(format: .rgba32f)
        var upper = RasterContent(format: .rgba32f)
        lower.writeFloatPixels((0..<area.area).map { [Float($0) * 0.312343, 0.125, 0.375, 0.75] },
                               in: area, selection: nil)
        upper.writeFloatPixels(Array(repeating: [0.3354317, 2.14234, 0.375, 0.75], count: area.area),
                               in: area, selection: nil)
        var top = Layer(name: "Above", content: .pixels(upper))
        top.opacity = 0.6875
        top.mask = LayerMask(size: size, fill: 174)
        let document = try Document(size: size, workingProfile: Self.linearRGB(), pixelFormat: .rgba32f,
                                    layers: [Layer(name: "Below", content: .pixels(lower)), top])
        let compositor = Compositor()
        let expected = try compositor.samplePrecise(document, in: area).colors
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentActions.exportDocument(document, format: format, options: .init(), to: url)
        let reopened = try DocumentIO.read(from: url)
        let decoded = try compositor.samplePrecise(reopened, in: area).colors
        #expect(reopened.bitDepth == .thirtyTwo && reopened.colorMode == .rgb)
        try #require(decoded.count == expected.count)
        for (before, after) in zip(expected, decoded) {
            if format == .exr {
                #expect((0..<4).allSatisfy { before[$0].bitPattern == after[$0].bitPattern })
            } else {
                let white = 1 - before.w
                #expect(after.w == 1)
                for c in 0..<3 { #expect(abs(before[c] + white - after[c]) <= 0.03125) }
            }
        }
    }

    @Test(arguments: [BitDepth.eight, .sixteen, .thirtyTwo])
    func defaultEXRDepthFollowsDocumentDepth(depth: BitDepth) throws {
        let size = IntSize(width: 2, height: 2)
        let document = try Document(size: size, workingProfile: Self.linearRGB(), pixelFormat: depth.pixelFormat)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).exr")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentActions.exportDocument(document, format: .exr, options: .init(), to: url)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyDepth] as? Int == (depth == .thirtyTwo ? 32 : 16))
    }

    @Test func singleFloatRasterExportsWithoutRoundingItsSamples() throws {
        let size = IntSize(width: 2, height: 1)
        let area = IntRect(size: size)
        let samples: [SIMD4<Float>] = [
            [3.1415927, -.leastNonzeroMagnitude, Float(bitPattern: 0x3f800001), 0.375],
            [400_000, -0.0, -17.3, 1],
        ]
        var raster = RasterContent(format: .rgba32f)
        raster.writeFloatPixels(samples, in: area, selection: nil)
        let document = try Document(size: size, workingProfile: Self.linearRGB(), pixelFormat: .rgba32f,
                                    layers: [Layer(name: "HDR", content: .pixels(raster))])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).exr")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentActions.exportDocument(document, format: .exr, options: .init(), to: url)
        let reopened = try DocumentIO.read(from: url)
        let after = try #require(reopened.activeLayer?.raster).readFloatPixels(in: area)
        func bits(_ sample: SIMD4<Float>) -> [UInt32] { (0..<4).map { sample[$0].bitPattern } }
        #expect(after.map(bits) == samples.map(bits))
    }

    private static func linearRGB() throws -> WorkingColorProfile {
        let encoding = try RGBEncoding(red: .init(0.64, 0.33), green: .init(0.30, 0.60), blue: .init(0.15, 0.06),
                                       tone: GrayEncoding(transfer: .gamma(1)))
        let profile = try ICCWriter.rgb(encoding, description: "Linear RGB", copyright: "Chroma")
        return try WorkingColorProfile(bytes: profile.bytes, origin: .assigned)
    }
}
