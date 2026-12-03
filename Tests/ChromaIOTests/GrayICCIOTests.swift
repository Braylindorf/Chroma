import ChromaCore
@testable import ChromaIO
import CoreGraphics
import Foundation
import ImageIO
import PrismColorCatalog
import PrismColorCore
import Testing
import simd

@Suite struct GrayICCIOTests {
    private static let formats: [ExportFormat] = [.png, .tiff, .psd, .chroma, .jpeg]
    private static let grays = [UInt8(0), 1, 8, 17, 63, 128, 137, 231, 255]

    private func profile(_ id: String = "gray.gain-20", untagged: Bool = false) throws -> WorkingColorProfile {
        let entry = try #require(ProfileCatalog.entry(id: id))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected a resolved grayscale profile: \(id)")
        }
        return try WorkingColorProfile(bytes: icc.bytes, origin: .embedded, intentionallyUntagged: untagged)
    }

    private func ramp(_ profile: WorkingColorProfile) -> (Document, PixelBuffer) {
        let size = IntSize(width: 16 * Self.grays.count, height: 16)
        var flat = PixelBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let v = Float(Self.grays[x / 16]) / 255
                flat.setPixel(x, y, SIMD4(v, v, v, 1))
            }
        }
        let layer = Layer.pixels("Ramp", buffer: flat, format: .rgba8)
        var doc = Document(size: size, workingProfile: profile, layers: [layer])
        doc.colorMode = .grayscale
        return (doc, flat)
    }

    private func codes(_ document: Document, at point: IntPoint) throws -> [UInt8] {
        let tile = try #require(document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)])
        let offset = (point.y * Tile.size + point.x) * 4
        return tile.withUnsafeBytes { Array($0[offset..<offset + 4]) }
    }

    @Test(arguments: formats)
    func dotGainCodesAndPayloadSurviveRoundTrip(_ format: ExportFormat) throws {
        let profile = try profile()
        let (document, flat) = ramp(profile)
        var options = ExportOptions()
        options.quality = 1
        try withIOTestDirectory { dir in
            var original = document
            var pixels = flat
            for pass in 0...1 {
                let url = dir.appendingPathComponent("Gray-\(pass).\(format.fileExtension)")
                try DocumentIO.export(document: original, flattened: pixels, format: format, options: options, to: url)
                let reopened = try DocumentIO.read(from: url)
                #expect(reopened.colorMode == .grayscale)
                #expect(reopened.colorProfile.bytes == profile.bytes)
                #expect(reopened.colorProfile.origin == .embedded)

                let decoded: (Data, Int, Int)?
                let container: RasterICC.Container? = switch format {
                case .png: .png
                case .tiff: .tiff
                case .jpeg: .jpeg
                default: nil
                }
                if let container {
                    let file = try Data(contentsOf: url)
                    #expect(try RasterICC.read(file, container: container) == profile.bytes)
                    let source = try #require(CGImageSourceCreateWithData(file as CFData, nil))
                    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                    #expect(image.bitsPerComponent == 8 && image.colorSpace?.model == .monochrome)
                    let data = try #require(image.dataProvider?.data)
                    decoded = (data as Data, image.bytesPerRow, image.bitsPerPixel / 8)
                } else {
                    decoded = nil
                }
                for (index, value) in Self.grays.enumerated() {
                    let point = IntPoint(x: index * 16 + 8, y: 8)
                    let code = decoded.map { data, stride, fields in data[point.y * stride + point.x * fields] } ?? value
                    if format != .jpeg { #expect(code == value) }
                    #expect(try codes(reopened, at: point) == [code, code, code, 255])
                }
                original = reopened
                pixels = try #require(reopened.activeLayer?.raster).read(documentRect: reopened.bounds)
            }
        }
    }

    @Test func nativeKeepsStoredGrayWhilePSDEncodesEnteringDescriptors() throws {
        let profile = try profile()
        let gray = try #require(profile.graySpace)
        let (rampDocument, flat) = ramp(profile)
        var document = rampDocument
        let fill = RGBA(white: 0.4)
        let picked = RGBA(r: 0.8, g: 0.2, b: 0.2)
        let code = gray.chromeColor(picked)
        var layer = Layer(name: "Solid", content: .solidColor(fill))
        var overlay = ColorOverlayEffect()
        overlay.color = fill
        var style = LayerStyle()
        style.colorOverlay = overlay
        layer.style = style
        document.layers.append(layer)
        try withIOTestDirectory { dir in
            let native = dir.appendingPathComponent("stored.chroma")
            try DocumentIO.writeNative(document, to: native)
            let reopenedNative = try DocumentIO.read(from: native)
            let openedLayer = try #require(reopenedNative.layer(layer.id))
            guard case .solidColor(let nativeFill) = openedLayer.content else {
                Issue.record("Native file lost its solid fill")
                return
            }
            #expect(nativeFill == fill)
            #expect(openedLayer.style == style)
            #expect(try codes(reopenedNative, at: IntPoint(x: 88, y: 8)) == [128, 128, 128, 255])

            let psd = dir.appendingPathComponent("descriptors.psd")
            try DocumentIO.writePSD(document, flattened: flat, to: psd)
            let reopened = try DocumentIO.read(from: psd)
            let reopenedLayer = try #require(reopened.layers.first { $0.name == layer.name })
            guard case .solidColor(let psdFill) = reopenedLayer.content else {
                Issue.record("PSD lost its solid-fill descriptor")
                return
            }
            #expect(abs(psdFill.r - fill.r) < 0.00001)
            let psdOverlay = try #require(reopenedLayer.style?.colorOverlay?.color)
            #expect(abs(psdOverlay.r - fill.r) < 0.00001)

            // Author external RGB descriptors directly, without the PSD writer's gray-to-sRGB conversion.
            var bytes = try Data(contentsOf: psd)
            let encodedColor = gray.previewInChrome(fill)
            let writtenFill = PSDAdjustments.solid(encodedColor)
            let fillRange = try #require(bytes.range(of: writtenFill))
            bytes.replaceSubrange(fillRange, with: PSDAdjustments.solid(picked))
            let writtenStyle = PSDEffects.write(style.mappingColors { _ in encodedColor })
            let styleRange = try #require(bytes.range(of: writtenStyle))
            bytes.replaceSubrange(styleRange, with: PSDEffects.write(style.mappingColors { _ in picked }))
            try bytes.write(to: psd)

            let imported = try DocumentIO.read(from: psd)
            let importedLayer = try #require(imported.layers.first { $0.name == layer.name })
            guard case .solidColor(let importedFill) = importedLayer.content else {
                Issue.record("PSD lost its external RGB fill")
                return
            }
            #expect(importedFill == code)
            #expect(importedLayer.style?.colorOverlay?.color == code)
        }
    }

    @Test func heicExportsGrayThroughItsRGBRepresentation() throws {
        let gray = try profile()
        let (document, flat) = ramp(gray)
        try withIOTestDirectory { directory in
            let output = directory.appendingPathComponent("gray.heic")
            var options = ExportOptions()
            options.quality = 1
            try DocumentIO.export(document: document, flattened: flat, format: .heic, options: options, to: output)
            let reopened = try DocumentIO.read(from: output)
            #expect(reopened.colorMode == .rgb)
            #expect(reopened.colorProfile.bytes == gray.rgbRepresentation.bytes)
            let patch = try codes(reopened, at: .init(x: 88, y: 8))
            #expect(patch.prefix(3).allSatisfy { abs(Int($0) - 128) <= 2 })
        }
    }

    @Test func grayPNGImportsStraightSamplesAcrossAlpha() throws {
        let gray = try profile()
        let samples = Data([17, 0, 128, 1, 251, 64, 63, 255])
        let provider = try #require(CGDataProvider(data: samples as CFData))
        let image = try #require(CGImage(width: 4, height: 1, bitsPerComponent: 8, bitsPerPixel: 16,
                                        bytesPerRow: 8, space: gray.cgColorSpace,
                                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("straight.png")
            try RasterICCExport.exact(gray.bytes, in: bytes as Data, container: .png).write(to: url)
            let document = try DocumentIO.read(from: url)
            for x in 0..<4 {
                let gray = samples[x * 2]
                #expect(try codes(document, at: .init(x: x, y: 0)) == [gray, gray, gray, samples[x * 2 + 1]])
            }
        }
    }

    @Test func missingInvalidAndIntentionallyUntaggedProfiles() throws {
        let embedded = try profile(untagged: true)
        let (document, flat) = ramp(embedded)
        var noICC = ExportOptions()
        noICC.embedColorProfile = false
        try withIOTestDirectory { dir in
            for format in [ExportFormat.png, .tiff, .jpeg, .psd] {
                let url = dir.appendingPathComponent("untagged.\(format.fileExtension)")
                try DocumentIO.export(document: document, flattened: flat, format: format, options: noICC, to: url)
                let reopened = try DocumentIO.read(from: url)
                #expect(reopened.colorProfile == .genericGray(origin: .assumed, intentionallyUntagged: format == .psd))
            }
            let psb = dir.appendingPathComponent("tagged.psb")
            try DocumentIO.writePSD(document, flattened: flat, to: psb)
            #expect(try DocumentIO.read(from: psb).colorProfile == embedded)
            #expect(try codes(DocumentIO.read(from: psb), at: .init(x: 88, y: 8)) == [128, 128, 128, 255])

            let source = try Data(contentsOf: dir.appendingPathComponent("untagged.png"))
            let badURL = dir.appendingPathComponent("invalid.png")
            for bad in [Data(repeating: 0, count: 144), WorkingColorProfile.sRGB.bytes] {
                try RasterICCExport.exact(bad, in: source, container: .png).write(to: badURL)
                #expect(throws: (any Error).self) { try DocumentIO.read(from: badURL) }
            }
        }
    }

    @Test func nativePreviewEncodesGrayProfileInDisplayP3() throws {
        let gray = try profile()
        let (document, flat) = ramp(gray)
        let rgb = WorkingColorProfile.displayP3
        let conversion = try ICCConversion(from: gray.icc, to: rgb.icc, intent: .relativeColorimetric,
                                           policy: .chroma, compensateBlack: true)
        for supplied in [flat, nil] {
            let png = try NativePreview.png(document, flattened: supplied)
            let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.colorSpace?.copyICCData() as Data? == rgb.bytes)
            let pixels = try #require(PixelBuffer(cgImage: image, colorSpace: rgb.cgColorSpace))
            for (i, code) in Self.grays.enumerated() {
                let expected = conversion.convert([Double(code)/255, 0, 0, 0])
                let actual = pixels.pixel(16*i+8, 8)
                #expect(abs(Double(actual.x) - expected.x) <= 1.0/255)
            }
        }
    }

    @Test func legacyRampPreservesStorageAndDisplayedAppearance() throws {
        let url = try #require(Bundle.module.url(forResource: "LegacyGrayscaleDisplayP3", withExtension: "chroma",
                                                 subdirectory: "Fixtures"))
        let document = try DocumentIO.read(from: url)
        #expect(document.colorMode == .grayscale)
        #expect(document.colorProfile.origin == .assumed)
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        var peak = 0.0
        for i in 0...255 {
            let code = UInt8(i)
            #expect(try codes(document, at: .init(x: i, y: 0)) == [code, code, code, 255])
            let old = try displayRGB(Double(i) / 255, in: ColorProfile.displayP3.cgColorSpace, to: linear)
            let new = try displayRGB(Double(i) / 255, in: document.colorSpace, to: linear)
            peak = max(peak, simd_abs(new - old).max())
        }
        print("Legacy Display P3 neutral ramp maximum linear RGB error \(peak)")
        #expect(peak <= 0.00015)
    }

    private func displayRGB(_ code: Double, in profile: CGColorSpace, to destination: CGColorSpace) throws -> SIMD3<Double> {
        let input = try #require(CGColor(colorSpace: profile, components: [code, code, code, 1]))
        let rgb = try #require(input.converted(to: destination, intent: .relativeColorimetric, options: nil)?.components)
        return SIMD3(rgb[0], rgb[1], rgb[2])
    }
}
