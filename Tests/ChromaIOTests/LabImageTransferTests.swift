import ChromaCore
@testable import ChromaIO
import Foundation
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import Testing

struct LabImageTransferTests {
    @Test func placingLabTIFFCountsFloatTiles() throws {
        let data = tiff(SIMD3(32768, 0, 0))
        let transfer = LabImageTransfer(destination: .sRGB, settings: .init())
        try RasterIO.$maximumRasterBytes.withValue(Tile.size * Tile.size * 8) {
            do {
                _ = try RasterIO.readTransferImage(data, labTransfer: transfer)
                Issue.record("Placed a Float32 tile with only enough space for RGBA16U")
            } catch IOError.tooLarge {}
        }
    }

    @Test(arguments: [false, true], [0, 1, 2])
    func placingLabPSDCountsFloatTiles(large: Bool, compression: Int) throws {
        let data = psd(SIMD3(32768, 32768, 32768), large: large, compression: compression)
        let cost = Tile.size * Tile.size * PixelFormat.rgba32f.bytesPerPixel
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent(large ? "lab.psb" : "lab.psd")
            try data.write(to: url)
            let destination = Document(size: IntSize(width: 1, height: 1))
            func place() throws -> Document {
                try DocumentIO.readForPlacement(from: url, into: destination, settings: .init())
            }
            try RasterIO.$maximumRasterBytes.withValue(cost / 2) {
                do {
                    _ = try place()
                    Issue.record("Placed a Float32 tile with only enough space for RGBA16U")
                } catch IOError.tooLarge {}
            }
            try RasterIO.$maximumRasterBytes.withValue(cost) {
                let placed = try place()
                #expect(placed.pixelFormat == .rgba32f)
            }
        }
    }

    @Test func placesPSDAndTIFFUsingTheLabDeviceReference() throws {
        let entry = try #require(ProfileCatalog.entry(id: "rgb.srgb.linear"))
        let profile = try WorkingColorProfile(bytes: entry.generatedProfile().bytes, origin: .assigned)
        let size = IntSize(width: 1, height: 1)
        let destination = Document(size: size, workingProfile: profile, pixelFormat: .rgba32f)
        let settings = InkConversionSettings(intent: .absoluteColorimetric, compensateBlack: false)
        let conversion = try LabConversion(profile: profile.apple, direction: .labToDevice,
                                           options: settings.options(separatingRGB: false))
        let color = Lab(66, 118, -63)
        let psdWords = LabEncoding.psd.encode16(color)
        let tiffWords = LabEncoding.tiffCIELab.encode16(color)
        try withIOTestDirectory { dir in
            for (name, data, sample) in [
                ("lab.psd", psd(psdWords), LabEncoding.psd.decode(psdWords)),
                ("lab.tiff", tiff(tiffWords), LabEncoding.tiffCIELab.decode(tiffWords))
            ] {
                let url = dir.appendingPathComponent(name)
                try data.write(to: url)
                let source = try DocumentIO.readForPlacement(from: url, into: destination, settings: settings)
                let raster = try #require(DocumentIO.directWorkingRaster(source))
                let actual = raster.pixel(atDocument: .zero)
                let expected = try conversion.convert(SIMD4(sample, 0))
                #expect(source.colorProfile.digest == profile.digest)
                #expect(actual.w == 1)
                #expect(actual.x > 1)
                for c in 0..<3 { #expect(abs(Double(actual[c]) - expected[c]) <= 0.000002) }
                if name.hasSuffix("tiff") {
                    let pasted = try DocumentIO.decodeExternalClipboardImage(data, into: destination, settings: settings)
                    #expect(pasted.activeLayer?.raster?.pixel(atDocument: .zero) == actual)
                }
            }
        }
    }

    private func psd(_ lab: SIMD3<UInt16>, large: Bool = false, compression: Int = 0) -> Data {
        var data = Data("8BPS".utf8)
        data.appendBE(UInt16(large ? 2 : 1))
        data.append(Data(repeating: 0, count: 6))
        data.appendBE(UInt16(3))
        data.appendBE(UInt32(1))
        data.appendBE(UInt32(1))
        data.appendBE(UInt16(16))
        data.appendBE(UInt16(9))
        for _ in 0..<3 { data.appendBE(UInt32(0)) }
        if large { data.appendBE(UInt32(0)) }
        if compression == 2 {
            var payload = Data()
            for c in 0..<3 { payload.appendBE(lab[c]) }
            data.append(PSDZIPTests.storedZIP(payload, predicted: false))
        } else {
            data.appendBE(UInt16(compression))
            if compression == 1 {
                for _ in 0..<3 {
                    if large { data.appendBE(UInt32(3)) }
                    else { data.appendBE(UInt16(3)) }
                }
            }
            for c in 0..<3 {
                if compression == 1 { data.append(1) }
                data.appendBE(lab[c])
            }
        }
        return data
    }

    private func tiff(_ lab: SIMD3<UInt16>) -> Data {
        let fieldCount = 10
        let samples = 8 + 2 + 12 * fieldCount + 4
        let pixels = samples + 6
        let fields: [(UInt16, UInt16, UInt32, UInt32)] = [
            (256, 4, 1, 1), (257, 4, 1, 1), (258, 3, 3, UInt32(samples)),
            (259, 3, 1, 1 << 16), (262, 3, 1, 8 << 16), (273, 4, 1, UInt32(pixels)),
            (277, 3, 1, 3 << 16), (278, 4, 1, 1), (279, 4, 1, 6), (284, 3, 1, 1 << 16)
        ]
        var data = Data([0x4d, 0x4d, 0, 42, 0, 0, 0, 8])
        data.appendBE(UInt16(fieldCount))
        for (tag, type, count, value) in fields {
            data.appendBE(tag)
            data.appendBE(type)
            data.appendBE(count)
            data.appendBE(value)
        }
        data.appendBE(UInt32(0))
        for _ in 0..<3 { data.appendBE(UInt16(16)) }
        for c in 0..<3 { data.appendBE(lab[c]) }
        return data
    }
}
