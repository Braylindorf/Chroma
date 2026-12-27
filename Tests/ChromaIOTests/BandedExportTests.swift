import ChromaCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ChromaIO

@Suite struct BandedExportTests {
    @Test func oversizedMergedImageStopsBeforeReadingAnotherBand() throws {
        let pixels = fixture(transparent: false)
        let source = FixtureBands(pixels, failAfter: 4)
        try withIOTestDirectory { directory in
            let url = directory.appending(path: "Banded.psd")
            DocumentIO.$psdByteLimit.withValue(8) {
                #expect(throws: PSDSizeLimit.bytes) {
                    try DocumentIO.writePSD(Document(size: pixels.size), composite: source, to: url)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func mergedPSDPreservesBytes(sixteenBit: Bool, transparent: Bool) throws {
        let pixels = fixture(transparent: transparent)
        var clipped = Layer.pixels("Offset", buffer: pixels, at: IntPoint(x: -2, y: 3))
        clipped.mask = LayerMask(size: pixels.size, fill: 174)
        let group = Layer(name: "Group", content: .group(GroupContent(children: [clipped], isExpanded: false)))
        let document = Document(size: pixels.size, colorProfile: .displayP3, layers: [group])
        var options = ExportOptions()
        options.sixteenBit = sixteenBit

        try withIOTestDirectory { directory in
            for ext in ["psd", "psb"] {
                let flat = directory.appendingPathComponent("flat.\(ext)")
                let streamed = directory.appendingPathComponent("streamed.\(ext)")
                try DocumentIO.writePSD(document, flattened: pixels, options: options, to: flat)
                try DocumentIO.writePSD(document, composite: FixtureBands(pixels), options: options, to: streamed)
                #expect(try Data(contentsOf: flat) == Data(contentsOf: streamed))
                let reopened = try DocumentIO.read(from: streamed)
                #expect(reopened.layers.first?.children?.first?.name == clipped.name)
                let mask = reopened.layers.first?.children?.first?.mask
                if sixteenBit {
                    #expect(mask?.wordBuffer?.data == clipped.mask?.buffer.data.map { UInt16($0) * 257 })
                } else {
                    #expect(mask?.buffer == clipped.mask?.buffer)
                }
            }
        }
    }

    @MainActor
    @Test(arguments: [ColorProfile.sRGB, .displayP3, .adobeRGB], [false, true])
    func flatExportsPreserveDecodedPixels(profile: ColorProfile, sixteenBit: Bool) throws {
        let pixels = fixture(transparent: true)
        var options = ExportOptions()
        options.sixteenBit = sixteenBit
        let types = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        try withIOTestDirectory { directory in
            for format in ExportFormat.allCases where !format.isLayered {
                guard let type = UTType(filenameExtension: format.fileExtension), types.contains(type.identifier) else { continue }
                let flat = directory.appendingPathComponent("flat.\(format.fileExtension)")
                let streamed = directory.appendingPathComponent("streamed.\(format.fileExtension)")
                try DocumentIO.export(pixels, colorProfile: profile, resolution: 300, format: format, options: options, to: flat)
                try DocumentIO.export(FixtureBands(pixels), colorProfile: profile, resolution: 300,
                                      format: format, options: options, to: streamed)
                let expected = try DocumentIO.read(from: flat)
                let actual = try DocumentIO.read(from: streamed)
                #expect(actual.colorProfile == expected.colorProfile, "\(format)")
                #expect(actual.resolution == expected.resolution, "\(format)")
                #expect(actual.pixelFormat == expected.pixelFormat, "\(format)")
                #expect(actual.size == expected.size, "\(format)")
                #expect(actual.layers.first?.raster?.read(documentRect: actual.bounds)
                        == expected.layers.first?.raster?.read(documentRect: expected.bounds), "\(format)")
                if format == .png || format == .jpeg || format == .tiff {
                    #expect(try Data(contentsOf: streamed) == Data(contentsOf: flat), "\(format)")
                }
            }
        }
    }

    @Test func failedReadPreservesDestination() throws {
        let pixels = fixture(transparent: true)
        try withIOTestDirectory { directory in
            let destination = directory.appendingPathComponent("export.png")
            let original = Data("previous export".utf8)
            try original.write(to: destination)
            #expect(throws: IOError.self) {
                try DocumentIO.export(FixtureBands(pixels, failAfter: 4), colorProfile: .sRGB, resolution: 72,
                                      format: .png, options: ExportOptions(), to: destination)
            }
            #expect(try Data(contentsOf: destination) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["export.png"])
        }
    }

    @Test(arguments: [false, true])
    func floatCompositePNGQuantizesDirectlyToOutputDepth(sixteenBit: Bool) throws {
        let pixels: [SIMD4<Float>] = [
            SIMD4(0.000_013, 0.31, 0.129_831, 1),
            SIMD4(0.100_013, 0.375, 0.721, 0.75),
            SIMD4(0.000_025, 0.000_25, 0.000_075, 0.000_25),
            SIMD4(0.7, 0.2, 0.1, 0),
            SIMD4(.nan, -0.8, 1.4, 0.87),
            SIMD4(1, 0.51, 0, 1.2),
        ]
        var options = ExportOptions()
        options.sixteenBit = sixteenBit
        let layout = try RasterExportLayout(format: .png, profile: .system(.sRGB), options: options)
        let maximum: Float = sixteenBit ? 65_535 : 255
        let expected = pixels.flatMap { pixel -> [UInt16] in
            let color = RGBA(premultiplied: pixel).simd
            return (0..<4).map { channel in
                let value = channel == 3 ? pixel.w : color[channel]
                return value.isNaN ? 0 : UInt16((max(0, min(1, value)) * maximum).rounded())
            }
        }
        var output = Data(count: layout.rowBytes(pixels.count))
        pixels.withUnsafeBytes { bytes in
            var band = CompositeBand(rows: 13..<14, bytesPerRow: bytes.count, pixels: bytes)
            band.format = .rgba32f
            output.withUnsafeMutableBytes { layout.convertRow(width: pixels.count, into: $0, from: band, row: 13) }
        }
        let actual: [UInt16] = output.withUnsafeBytes { bytes in
            if sixteenBit { return bytes.bindMemory(to: UInt16.self).map(UInt16.init(littleEndian:)) }
            return bytes.map(UInt16.init)
        }
        #expect(actual == expected)
    }

    private func fixture(transparent: Bool) -> PixelBuffer {
        var buffer = PixelBuffer(width: 43, height: 29)
        for y in 0..<buffer.height {
            for x in 0..<buffer.width {
                let a: Float = transparent && y >= 20 ? Float(x % 11) / 10 : 1
                buffer.setPixel(x, y, SIMD4(Float(x) / 43 * a, Float(y) / 29 * a, Float((x + y) % 17) / 16 * a, a))
            }
        }
        return buffer
    }
}

private enum FixtureFailure: Error { case cannotRead }

private final class FixtureBands: CompositeBandSource {
    var size: IntSize { pixels.size }
    private let pixels: PixelBuffer
    private let failAfter: Int

    init(_ pixels: PixelBuffer, failAfter: Int = .max) {
        self.pixels = pixels
        self.failAfter = failAfter
    }

    func withBand(containing row: Int, _ consume: (CompositeBand) throws -> Void) throws {
        if row >= failAfter { throw FixtureFailure.cannotRead }
        let start = row / 4 * 4
        let rows = start..<min(start + 4, size.height)
        try pixels.data.withUnsafeBytes { bytes in
            let band = UnsafeRawBufferPointer(rebasing: bytes[(rows.lowerBound * pixels.bytesPerRow)..<(rows.upperBound * pixels.bytesPerRow)])
            try consume(CompositeBand(rows: rows, bytesPerRow: pixels.bytesPerRow, pixels: band))
        }
    }
}
