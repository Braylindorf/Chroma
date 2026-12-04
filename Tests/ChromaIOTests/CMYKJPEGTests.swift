import ChromaCore
@testable import ChromaIO
import Foundation
import Testing

@Suite struct CMYKJPEGTests {
    enum Encoding: CaseIterable {
        case direct, complemented, ycck
    }

    private static let patches: [SIMD4<UInt16>] = [SIMD4(20, 60, 100, 140), SIMD4(180, 120, 70, 30)]

    @Test(arguments: Encoding.allCases, [false, true])
    func opensNativeDeviceSamples(encoding: Encoding, progressive: Bool) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("patches.jpg")
            try Self.fixture(encoding, progressive: progressive).write(to: url)
            let document = try DocumentIO.read(from: url)
            #expect(document.colorMode == .cmyk)
            #expect(document.bitDepth == .eight)
            #expect(document.cmykProfile == (try CMYKProfile.generic()))
            let raster = try #require(document.activeLayer?.inkRaster)
            for (index, patch) in Self.patches.enumerated() {
                let sample = raster.sample(at: IntPoint(x: index * 8 + 4, y: 4))
                Self.expectInk(sample, patch, tolerance: encoding == .ycck ? 2 : 0)
            }
        }
    }

    @Test func splitProfileAndOrientationSurviveOpenAndExport() throws {
        try withIOTestDirectory { directory in
            let original = directory.appendingPathComponent("oriented.jpg")
            let exported = directory.appendingPathComponent("exported.jpg")
            let profile = try CMYKProfile.generic()
            var data = Self.fixture(.ycck, progressive: true)
            // Insert the two APP2 chunks out of order, including when the system's ICC fits in one.
            let split = profile.bytes.count / 2
            let profileChunks = [profile.bytes.prefix(split), profile.bytes.dropFirst(split)].enumerated().map { index, bytes in
                Self.segment(0xe2, Array("ICC_PROFILE\0".utf8) + [UInt8(index + 1), 2] + bytes)
            }
            // Little-endian EXIF IFD0 with Orientation=6 and a camera Make string.
            let exif: [UInt8] = Array("Exif\0\0".utf8) + [
                73, 73, 42, 0, 8, 0, 0, 0, 2, 0,
                15, 1, 2, 0, 14, 0, 0, 0, 38, 0, 0, 0,
                18, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0,
                0, 0, 0, 0,
            ] + Array("FixtureCamera\0".utf8)
            data.insert(contentsOf: Self.segment(0xe1, exif) + profileChunks[1] + profileChunks[0], at: 2)
            try data.write(to: original)
            let document = try DocumentIO.read(from: original)
            #expect(document.size == IntSize(width: 8, height: 16))
            #expect(document.cmykProfile?.bytes == profile.bytes)
            #expect(document.cmykProfile?.origin == .embedded)
            let sourceRaster = try #require(document.activeLayer?.inkRaster)
            Self.expectInk(sourceRaster.sample(at: IntPoint(x: 4, y: 4)), Self.patches[0], tolerance: 2)
            Self.expectInk(sourceRaster.sample(at: IntPoint(x: 4, y: 12)), Self.patches[1], tolerance: 2)
            let metadata = try #require(document.photoMetadata)
            #expect(String(decoding: metadata.xmpPacket, as: UTF8.self).contains("FixtureCamera"))
            var options = ExportOptions()
            options.quality = 1
            try DocumentIO.exportInks(document, format: .jpeg, options: options, to: exported)
            let exportedData = try Data(contentsOf: exported)
            #expect(try RasterICC.jpegProfile(in: exportedData).bytes == profile.bytes)
            let reopened = try DocumentIO.read(from: exported)
            #expect(reopened.size == document.size)
            #expect(reopened.cmykProfile?.bytes == profile.bytes)
            let exportedMetadata = try #require(reopened.photoMetadata)
            #expect(String(decoding: exportedMetadata.xmpPacket, as: UTF8.self).contains("FixtureCamera"))
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func exportsPaperMatteAndEightBitInks(format: CMYKFormat) throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 32, height: 8)
            let profile = try CMYKProfile.generic()
            var document = Document(size: size, resolution: 144, inkFormat: format, profile: profile)
            let id = try #require(document.activeLayerID)
            let inks: SIMD4<UInt16> = format == .cmyk8 ? SIMD4(128, 63, 224, 253) : SIMD4(33028, 16200, 57569, 65030)
            let half: UInt16 = format == .cmyk8 ? 128 : 32768
            let bounds = document.bounds
            document.updateLayer(id) { layer in
                layer.withInks { raster in
                    raster.edit(bounds) { point, _ in
                        let alpha = switch point.x {
                        case 8..<16: half
                        case 16..<24: UInt16(0)
                        default: format.maximum
                        }
                        return CMYKSample(ink: inks, alpha: alpha)
                    }
                }
                var mask = LayerMask(size: size)
                for y in 0..<size.height {
                    for x in 24..<32 { mask.buffer[x, y] = 0 }
                }
                mask.touch()
                layer.mask = mask
                layer.locks = .all
            }
            var hiddenRaster = CMYKRaster(format: format)
            hiddenRaster.fill(bounds, with: .black(format))
            var hidden = Layer(name: "Hidden", content: .inks(hiddenRaster))
            hidden.isVisible = false
            document.layers.append(hidden)
            var options = ExportOptions()
            options.quality = 1
            options.sixteenBit = true
            let url = directory.appendingPathComponent("matte.jpg")
            try DocumentIO.exportInks(document, format: .jpeg, options: options, to: url)
            let jpeg = try RasterICC.jpegProfile(in: Data(contentsOf: url))
            #expect(jpeg.components == 4)
            #expect(jpeg.bytes == profile.bytes)
            let decoded = try DocumentIO.read(from: url)
            #expect(decoded.colorMode == .cmyk)
            #expect(decoded.bitDepth == .eight)
            #expect(decoded.resolution == 144)
            let raster = try #require(decoded.activeLayer?.inkRaster)
            let cyan: UInt16 = format == .cmyk8 ? 128 : 129
            let expected = [SIMD4<UInt16>(cyan, 63, 224, 253), SIMD4<UInt16>(64, 32, 112, 127), .zero, .zero]
            for (index, patch) in expected.enumerated() {
                Self.expectInk(raster.sample(at: IntPoint(x: index * 8 + 4, y: 4)), patch, tolerance: 0)
            }
            options.embedColorProfile = false
            #expect(throws: IOError.self) { try DocumentIO.exportInks(document, format: .jpeg, options: options, to: url) }
            options.embedColorProfile = true
            options.scale = 0.5
            #expect(throws: IOError.self) { try DocumentIO.exportInks(document, format: .jpeg, options: options, to: url) }
            #expect(try DocumentIO.read(from: url).size == size)
        }
    }

    @Test func lowerQualityCompressesTheInkSamplesMore() throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 64, height: 64)
            let bounds = IntRect(size: size)
            var raster = CMYKRaster(format: .cmyk8)
            raster.edit(bounds) { point, _ in
                let code = UInt16((point.x * 73 + point.y * 47) % 256)
                return CMYKSample(ink: SIMD4(code, 255 - code, code / 2, 63), alpha: 255)
            }
            var document = Document(size: size, inkFormat: .cmyk8, profile: try .generic())
            let id = try #require(document.activeLayerID)
            document.updateLayer(id) { $0.content = .inks(raster) }
            let url = directory.appendingPathComponent("detail.jpg")
            var options = ExportOptions()
            let sizes = try [0.1, 1.0].map { quality in
                options.quality = quality
                try DocumentIO.exportInks(document, format: .jpeg, options: options, to: url)
                let data = try Data(contentsOf: url)
                #expect(try RasterICC.jpegProfile(in: data).components == 4)
                #expect(try DocumentIO.read(from: url).size == size)
                return data.count
            }
            #expect(sizes[0] < sizes[1])
        }
    }

    @Test func rejectsTruncatedOversizedAndWrongComponentCount() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("invalid.jpg")
            let valid = Self.fixture(.complemented)
            let frame = try #require(valid.range(of: Data([0xff, 0xc0]))?.lowerBound)
            let scan = try #require(valid.range(of: Data([0xff, 0xda]))?.lowerBound)
            var tooLarge = valid
            tooLarge.replaceSubrange(frame + 5..<frame + 9, with: [0xff, 0xff, 0xff, 0xff])
            var wrongLength = valid
            wrongLength[frame + 3] = 23
            wrongLength.insert(contentsOf: [1, 0x11, 0], at: frame + 22)
            var wrongCount = valid
            wrongCount[frame + 9] = 2
            let damage: [(Data, String)] = [
                (Data(valid.dropLast()), "truncated CMYK JPEG scans"),
                (Data(valid.prefix(scan + 1)), "missing CMYK JPEG frame or scan"),
                (tooLarge, "CMYK JPEG dimensions exceed"),
                (wrongLength, "invalid JPEG frame component table"),
            ]
            try wrongCount.write(to: url)
            #expect(throws: (any Error).self) { try DocumentIO.read(from: url) }
            for (data, reason) in damage {
                try data.write(to: url)
                #expect(throws: IOError.self) {
                    do { _ = try DocumentIO.read(from: url) }
                    catch let error as IOError {
                        #expect(error.localizedDescription.contains(reason))
                        throw error
                    }
                }
            }
        }
    }

    @Test func ordinaryJPEGUsesThreeComponents() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("rgb.jpg")
            let size = IntSize(width: 16, height: 8)
            var options = ExportOptions()
            options.quality = 1
            try DocumentIO.export(PixelBuffer(size: size), colorProfile: .sRGB, resolution: 72,
                                  format: .jpeg, options: options, to: url)
            #expect(try RasterICC.jpegProfile(in: Data(contentsOf: url)).components == 3)
            let document = try DocumentIO.read(from: url)
            #expect(document.colorMode == .rgb)
            #expect(document.size == size)
            #expect(document.activeLayer?.raster != nil)
        }
    }

    @Test func rejectsOversizedExportBeforeCreatingAFile() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("too-large.jpg")
            let profile = try CMYKProfile.generic()
            for size in [IntSize(width: 65_536, height: 1), IntSize(width: 65_535, height: 65_535)] {
                let document = Document(size: size, inkFormat: .cmyk8, profile: profile)
                let reason = try #require(ExportFormat.jpeg.unavailableReason(in: .cmyk, size: size))
                #expect(throws: IOError.self) {
                    do { try DocumentIO.exportInks(document, format: .jpeg, options: .init(), to: url) }
                    catch let error as IOError {
                        #expect(error.localizedDescription.contains(reason))
                        throw error
                    }
                }
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    private static func expectInk(_ sample: CMYKSample, _ patch: SIMD4<UInt16>, tolerance: Int) {
        #expect(sample.alpha == 255)
        for channel in 0..<4 { #expect(abs(Int(sample.ink[channel]) - Int(patch[channel])) <= tolerance) }
    }

    private static func segment(_ marker: UInt8, _ payload: [UInt8]) -> Data {
        let length = payload.count + 2
        return Data([0xff, marker, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)] + payload)
    }

    /// Two constant 8×8 blocks per component. Only DC coefficients are nonzero.
    private static func fixture(_ encoding: Encoding, progressive: Bool = false) -> Data {
        var jpeg = Data([0xff, 0xd8])
        if encoding != .direct {
            jpeg += segment(0xee, Array("Adobe".utf8) + [0, 100, 0, 0, 0, 0, encoding == .ycck ? 2 : 0])
        }
        jpeg += segment(0xdb, [0] + [UInt8](repeating: 1, count: 64))
        let ids: [UInt8] = encoding == .direct ? Array("CMYK".utf8) : [1, 2, 3, 4]
        let frame = ids.flatMap { [$0, UInt8(0x11), UInt8(0)] }
        jpeg += segment(progressive ? 0xc2 : 0xc0, [8, 0, 8, 0, 16, 4] + frame)
        // DC categories 0…11 use four-bit codes. The only AC code is end-of-block.
        let dc = [UInt8(0), 0, 0, 0, 12] + [UInt8](repeating: 0, count: 12) + Array(UInt8(0)...11)
        let ac = [UInt8(0x10), 1] + [UInt8](repeating: 0, count: 16)
        jpeg += segment(0xc4, dc + ac)
        let selectors = ids.flatMap { [$0, UInt8(0)] }
        jpeg += segment(0xda, [4] + selectors + [0, progressive ? 0 : 63, 0])
        var bits: [UInt8] = []
        var previous = [Int](repeating: 0, count: 4)
        for patch in patches {
            let c = Double(patch[0]), m = Double(patch[1]), y = Double(patch[2]), k = Double(patch[3])
            let encoded: [Double] = switch encoding {
            case .direct: [c, m, y, k]
            case .complemented: [255 - c, 255 - m, 255 - y, 255 - k]
            case .ycck: [
                0.299 * c + 0.587 * m + 0.114 * y,
                128 - 0.168736 * c - 0.331264 * m + 0.5 * y,
                128 + 0.5 * c - 0.418688 * m - 0.081312 * y,
                255 - k,
            ]
            }
            for (index, value) in encoded.enumerated() {
                let dc = (Int(value.rounded()) - 128) * 8
                let diff = dc - previous[index]
                previous[index] = dc
                let category = Int.bitWidth - abs(diff).leadingZeroBitCount
                for shift in (0..<4).reversed() { bits.append(UInt8((category >> shift) & 1)) }
                let amplitude = diff < 0 ? diff + (1 << category) - 1 : diff
                for shift in (0..<category).reversed() { bits.append(UInt8((amplitude >> shift) & 1)) }
                if !progressive { bits.append(0) }
            }
        }
        while !bits.count.isMultiple(of: 8) { bits.append(1) }
        for start in stride(from: 0, to: bits.count, by: 8) {
            let byte = bits[start..<start + 8].reduce(UInt8(0)) { ($0 << 1) | $1 }
            jpeg.append(byte)
            if byte == 0xff { jpeg.append(0) }
        }
        if progressive {
            for id in ids {
                jpeg += segment(0xda, [1, id, 0, 1, 63, 0])
                jpeg.append(0x3f) // Two AC end-of-block codes, padded with ones.
            }
        }
        jpeg.append(contentsOf: [0xff, 0xd9])
        return jpeg
    }
}
