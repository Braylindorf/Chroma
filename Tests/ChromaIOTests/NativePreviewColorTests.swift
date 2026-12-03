import ChromaCore
@testable import ChromaIO
import CoreGraphics
import Foundation
import ImageIO
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing

struct NativePreviewColorTests {
    @Test(arguments: [ColorProfile.sRGB, .displayP3, .adobeRGB])
    func previewMatchesClippedLinearDisplayReference(_ space: ColorProfile) throws {
        try check(WorkingColorProfile.system(space), color: SIMD4(1.5, -0.2, 0.5, 1))
    }

    @Test func resampledLinearFloat32ClipsAfterDisplayConversion() throws {
        let entry = try #require(ProfileCatalog.entry(id: "rgb.srgb.linear"))
        let profile = try WorkingColorProfile(bytes: entry.generatedProfile().bytes, origin: .assigned)
        try check(profile, color: SIMD4(1.5, -0.2, 0.5, 1))
    }

    private func check(_ profile: WorkingColorProfile, color: SIMD4<Float>) throws {
        let size = IntSize(width: 384, height: 4)
        var raster = RasterContent(format: .rgba32f)
        raster.surface.fill(premultiplied: color, in: IntRect(size: size))
        let document = Document(size: size, workingProfile: profile, pixelFormat: .rgba32f,
                                layers: [Layer(name: "Extended color", content: .pixels(raster))])
        let flattened = raster.read(documentRect: document.bounds)
        for supplied in [nil, flattened] {
            try checkPreview(document, flattened: supplied, color: color)
        }
    }

    private func checkPreview(_ document: Document, flattened: PixelBuffer?, color: SIMD4<Float>) throws {
        let data = try NativePreview.png(document, flattened: flattened)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 256)
        let p3 = WorkingColorProfile.displayP3
        #expect(image.colorSpace?.copyICCData() as Data? == p3.bytes)
        let decoded = try #require(PixelBuffer(cgImage: image, colorSpace: p3.cgColorSpace))
        let actual = decoded.pixel(128, 1)
        let conversion = try ColorConversion.make(from: document.colorProfile.apple, to: p3.apple,
                                                  options: InkConversionSettings().options(separatingRGB: false))
        let expected = try conversion.linearDisplayP3(SIMD4<Double>(color))
        for c in 0..<3 {
            let code = TransferFunction.sRGB.encode(clamp(expected[c], 0, 1))
            #expect(abs(Double(actual[c]) - code) <= 1.0 / 255)
        }
    }
}
