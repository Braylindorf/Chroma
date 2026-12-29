import ChromaCore
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import ChromaIO

@Suite struct RasterPageTests {
    @Test func placingAssociatedAlphaCountsFloatTiles() throws {
        let data = try tiff([shallow(width: 4, height: 3, color: .white, alpha: true)])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("associated.tiff")
            try data.write(to: url)
            #expect(try RasterIO.readTransferImage(data).pixelFormat == .rgba32f)
            try RasterIO.$maximumRasterBytes.withValue(Tile.size * Tile.size * 4) {
                #expect(try RasterIO.read(url).pixelFormat == .rgba8)
                do {
                    _ = try RasterIO.readTransferImage(data)
                    Issue.record("Placed a Float32 tile with only enough space for RGBA8")
                } catch IOError.tooLarge {}
            }
        }
    }

    @Test func decodingIntoGrayCountsTheWorkingBuffer() throws {
        let data = try tiff([shallow(width: Tile.size, height: Tile.size, color: .white)])
        let profile = WorkingColorProfile.genericGray()
        #expect(RasterIO.decode(data, profile: profile) != nil)
        RasterIO.$maximumRasterBytes.withValue(Tile.size * Tile.size * 4) {
            let refused = RasterIO.decode(data, profile: profile) == nil
            #expect(refused)
        }
    }

    @Test func reducedResolutionFirstDirectoryIsNotTheFirstPage() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("reduced.tiff")
            var data = try tiff([picture(width: 4, height: 3, color: .white),
                                 picture(width: 9, height: 7, color: .black)])
            data = try replacingFillOrder(in: data, with: 254, long: 1)
            try data.write(to: url)
            #expect(try DocumentIO.read(from: url).size == IntSize(width: 9, height: 7))
            #expect(try RasterIO.readTransferImage(data).size == IntSize(width: 9, height: 7))
        }
    }

    @Test func rejectsCyclicTIFFOnOpenAndPlace() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("cycle.tiff")
            var data = try tiff([picture(width: 4, height: 3, color: .white)])
            let first = try TIFFDirectory(data)
            let header = first.width == 4 ? 4 : 8
            data.replaceSubrange(first.nextOffset..<first.nextOffset + first.width, with: data[header..<header + first.width])
            try data.write(to: url)
            #expect(throws: IOError.self) { try DocumentIO.read(from: url) }
            #expect(throws: IOError.self) { try RasterIO.readTransferImage(data) }
        }
    }

    @Test(arguments: [8, 16, 32])
    func tiffPagesPreserveNativeSamples(depth: Int) throws {
        try withIOTestDirectory { directory in
            let a = directory.appendingPathComponent("first.tiff")
            let b = directory.appendingPathComponent("second.tiff")
            let joined = directory.appendingPathComponent("pages.tiff")
            try writeRaster(a, width: 3, depth: depth, photometric: 2)
            try writeRaster(b, width: 5, depth: depth, photometric: 2)
            try joinClassicTIFF(a, b).write(to: joined)
            let inventory = try #require(try RasterPages.inspect(joined))
            #expect(inventory.pages.map(\.size) == [IntSize(width: 3, height: 2), IntSize(width: 5, height: 2)])
            let reader = RasterPages.Reader(inventory)
            try expectSamePicture(reader.read(0), DocumentIO.read(from: a))
            try expectSamePicture(reader.read(1), DocumentIO.read(from: b))
            try expectSamePicture(reader.read(0), DocumentIO.read(from: joined))
        }
    }

    @Test(arguments: [1, 5, 8, 9])
    func tiffPageKeepsItsOwnColorModel(photometric: Int) throws {
        try withIOTestDirectory { directory in
            let a = directory.appendingPathComponent("rgb.tiff")
            let b = directory.appendingPathComponent("different-mode.tiff")
            let joined = directory.appendingPathComponent("mixed.tiff")
            try writeRaster(a, width: 3, depth: 8, photometric: 2)
            try writeRaster(b, width: 5, depth: 16, photometric: UInt16(photometric))
            try joinClassicTIFF(a, b).write(to: joined)
            let inventory = try #require(try RasterPages.inspect(joined))
            let document = try RasterPages.Reader(inventory).read(1)
            #expect(document.colorMode == (photometric == 1 ? .grayscale : photometric == 5 ? .cmyk : .lab))
            try expectSamePicture(document, DocumentIO.read(from: b))
        }
    }

    @Test func tiffPagesKeepTheirOwnProfileAndDepth() throws {
        try withIOTestDirectory { directory in
            let a = directory.appendingPathComponent("p3.tiff"), b = directory.appendingPathComponent("srgb.tiff")
            let joined = directory.appendingPathComponent("profiles.tiff")
            try writeRaster(a, width: 3, depth: 8, photometric: 2)
            try writeRaster(b, width: 5, depth: 8, photometric: 2, rgbProfile: .sRGB)
            try joinClassicTIFF(a, b).write(to: joined)
            let reader = RasterPages.Reader(try #require(try RasterPages.inspect(joined)))
            let first = try reader.read(0), second = try reader.read(1)
            #expect(first.colorProfile.digest != second.colorProfile.digest)
            try expectSamePicture(first, DocumentIO.read(from: a))
            try expectSamePicture(second, DocumentIO.read(from: b))
        }
    }

    @Test func blackAndWhitePagesStayApartFromGray() throws {
        try withIOTestDirectory { directory in
            let gray = directory.appendingPathComponent("gray.tiff"), fax = directory.appendingPathComponent("fax.tiff")
            try tinyTIFF([8]).write(to: gray)
            try tinyTIFF([1]).write(to: fax)
            #expect(try DocumentIO.read(from: gray).colorMode != DocumentIO.read(from: fax).colorMode)
            for (index, order) in [[8, 1], [1, 8]].enumerated() {
                let joined = directory.appendingPathComponent("both-\(index).tiff")
                try tinyTIFF(order).write(to: joined)
                let reader = RasterPages.Reader(try #require(try RasterPages.inspect(joined)))
                for (page, bits) in order.enumerated() {
                    try expectSamePicture(reader.read(page), DocumentIO.read(from: bits == 8 ? gray : fax))
                }
            }
        }
    }

    /// A Lab page that becomes a layer converts as a placed Lab picture does.
    @Test func labPagesConvertAsPlacedPictures() throws {
        try withIOTestDirectory { directory in
            let a = directory.appendingPathComponent("rgb.tiff"), b = directory.appendingPathComponent("lab.tiff")
            let joined = directory.appendingPathComponent("mixed.tiff")
            try writeRaster(a, width: 3, depth: 8, photometric: 2)
            try writeRaster(b, width: 5, depth: 16, photometric: 8)
            try joinClassicTIFF(a, b).write(to: joined)
            let reader = RasterPages.Reader(try #require(try RasterPages.inspect(joined)))
            let first = try reader.read(0), settings = InkConversionSettings()
            let layer = try reader.readForLayer(1, into: first, labProfile: { _ in .sRGB }, settings: settings)
            let placed = try RasterIO.readTransferImage(Data(contentsOf: b),
                                                        labTransfer: LabImageTransfer(destination: first.colorProfile, settings: settings))
            try expectSamePicture(layer, placed)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func tiffLayerDepthHandlesInlineAndOffsetChannels(big: Bool, little: Bool) throws {
        let width = big ? 8 : 4, countWidth = big ? 8 : 2
        func bytes(_ value: Int, _ size: Int) -> [UInt8] {
            withUnsafeBytes(of: little ? value.littleEndian : value.bigEndian) {
                little ? Array($0.prefix(size)) : Array($0.suffix(size))
            }
        }
        func depth(_ bits: [Int], samples: Int? = nil, format: Int? = nil, truncate: Bool = false) throws -> Int {
            var data = Data(little ? [0x49, 0x49] : [0x4d, 0x4d])
            data += bytes(big ? 43 : 42, 2)
            if big { data += bytes(8, 2) + [0, 0] }
            data += bytes(width * 2, width)
            var fields = [(258, bits), (277, [samples ?? bits.count])]
            if let format { fields.append((339, Array(repeating: format, count: bits.count))) }
            data += bytes(fields.count, countWidth)
            let payloadStart = data.count + fields.count * (4 + 2 * width) + width
            var payload = Data()
            for (tag, values) in fields {
                data += bytes(tag, 2) + bytes(3, 2) + bytes(values.count, width)
                let encoded = values.flatMap { bytes($0, 2) }
                if encoded.count <= width {
                    data += encoded + Array(repeating: 0, count: width - encoded.count)
                } else {
                    data += bytes(payloadStart + payload.count, width)
                    payload += encoded
                }
            }
            data += bytes(0, width)
            data += payload
            if truncate { data.removeLast() }
            return try TIFFDirectory(data).layerDepth(in: data)
        }
        #expect(try depth([8]) == 8)
        #expect(try depth([8, 8, 8]) == 8)
        #expect(try depth([16, 16, 16]) == 16)
        #expect(try depth([16, 16, 16, 16, 16], format: 1) == 16)
        #expect(try depth([16, 16, 16], format: 3) == 32)
        #expect(try depth([32, 32, 32], format: 3) == 32)
        #expect(try depth([8, 8, 16]) == 32)
        #expect(try depth([8], samples: 3) == 32)
        #expect(try depth([8, 8, 8, 8, 8], truncate: true) == 32)
    }

    @Test(arguments: [8, 16])
    func layerBudgetUsesFirstPagesChannelDepth(depth: Int) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("pages.tiff")
            let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: depth, bytesPerRow: 0,
                space: ColorProfile.sRGB.cgColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let image = try #require(context.makeImage())
            var data = try tiff(Array(repeating: image, count: 13))
            // Only change the directory. The twelve large pages have no matching pixel data to decode.
            let pages = try #require(try TIFFDirectory.pages(in: data, type: UTType.tiff.identifier as CFString))
            for page in pages.dropLast() {
                for field in page.fields {
                    let tag = RasterICC.number(data, field, 2, little: page.little)
                    guard tag == 256 || tag == 257 else { continue }
                    let bytes = RasterICC.number(data, field + 2, 2, little: page.little) == 3 ? 2 : 4
                    let start = field + 4 + page.width
                    data.replaceSubrange(start..<start + bytes, with: page.bytes(4096, count: bytes))
                }
            }
            try data.write(to: url)
            let inventory = try #require(try RasterPages.inspect(url))
            #expect(inventory.pages.count == 13)
            if depth == 16 {
                #expect(throws: PageSelectionError.self) { try inventory.layerCanvasSize() }
            } else {
                #expect(try inventory.layerCanvasSize() == IntSize(width: 4096, height: 4096))
            }
            // The small final page can still be opened independently.
            let last = try RasterPages.Reader(inventory).read(12)
            #expect(last.size == IntSize(width: 8, height: 8))
            #expect(last.bitDepth.rawValue == depth)
        }
    }

    @Test func layerBudgetUsesMetadataBeforeDecode() throws {
        try withIOTestDirectory { directory in
            let first = directory.appendingPathComponent("first.tiff")
            let second = directory.appendingPathComponent("second.tiff")
            let joined = directory.appendingPathComponent("large.tiff")
            try writeRaster(first, width: 3, depth: 8, photometric: 2)
            try writeRaster(second, width: 4, depth: 8, photometric: 2)
            var data = try joinClassicTIFF(first, second)
            let header = try TIFFDirectory(data)
            let page = try TIFFDirectory(data, at: header.next(in: data))
            for tag in [256, 257] {
                let field = try #require(page.fields.first { RasterICC.number(data, $0, 2) == tag })
                replaceWord(70_000, at: field + 8, in: &data)
            }
            try data.write(to: joined)
            let inventory = try #require(try RasterPages.inspect(joined))
            #expect(inventory.pages.last?.size == IntSize(width: 70_000, height: 70_000))
            #expect(throws: PageSelectionError.self) { try inventory.layerCanvasSize() }
        }
    }

    @Test(arguments: [false, true], [8, 16])
    func apngPatchesRespectBlendAndDisposal(hasPoster: Bool, depth: Int) throws {
        let red = RGBA(r: 1, g: 0, b: 0)
        let green = RGBA(r: 0, g: 1, b: 0)
        let blue = RGBA(r: 0, g: 0, b: 1)
        try withIOTestDirectory { directory in
            func picture(width: Int, height: Int, color: RGBA) throws -> (header: Data, pixels: Data) {
                try png(depth == 16 ? self.picture(width: width, height: height, color: color)
                    : shallow(width: width, height: height, color: color))
            }
            let full = try picture(width: 4, height: 3, color: red)
            #expect(full.header[24] == depth)
            let greenPatch = try picture(width: 1, height: 1, color: green)
            let bluePatch = try picture(width: 1, height: 1, color: blue)
            let data = apng(header: full.header, poster: hasPoster ? full.pixels : nil, frames: [
                APNGFrame(pixels: full.pixels, width: 4, height: 3),
                APNGFrame(pixels: greenPatch.pixels, x: 1, disposal: 2, over: true),
                APNGFrame(pixels: bluePatch.pixels, x: 2, over: true),
            ])
            let url = directory.appendingPathComponent("animation.png")
            try data.write(to: url)
            let inventory = try #require(try RasterPages.inspect(url))
            #expect(inventory.isAnimated && inventory.pages.count == 3)
            #expect(inventory.pages.allSatisfy { $0.size == IntSize(width: 4, height: 3) })
            #expect(abs((inventory.pages[1].duration ?? 0) - 0.2) < 0.001)
            let reader = RasterPages.Reader(inventory)
            let first = try #require(try reader.read(0).activeLayer?.raster)
            let second = try #require(try reader.read(1).activeLayer?.raster)
            let last = try #require(try reader.read(2).activeLayer?.raster)
            let greenPoint = IntPoint(x: 1, y: 0), bluePoint = IntPoint(x: 2, y: 0)
            #expect(first.pixel(atDocument: greenPoint) == red.premultiplied)
            #expect(second.pixel(atDocument: greenPoint) == green.premultiplied)
            #expect(second.pixel(atDocument: bluePoint) == red.premultiplied)
            #expect(last.pixel(atDocument: greenPoint) == red.premultiplied)
            #expect(last.pixel(atDocument: bluePoint) == blue.premultiplied)
        }
    }

    /// Every 16-bit code counts, so the frames are composed here and compared exactly.
    @Test(arguments: [false, true], [1, 6])
    func sixteenBitAPNGFramesComposeExactly(hasPoster: Bool, orientation: Int) throws {
        typealias Code = SIMD4<UInt16>
        let base = Code(40_001, 20_003, 9_999, 50_021)
        let veil = Code(5, 65_001, 30_011, 21_111), solid = Code(123, 456, 60_789, 33_333), last = Code(65_535, 1, 2, 1)
        func over(_ front: Code, _ back: Code) -> Code {
            let a = Double(front.w) / 65_535, b = Double(back.w) / 65_535 * (1 - a)
            func mix(_ i: Int) -> UInt16 { UInt16(((Double(front[i]) * a + Double(back[i]) * b) / (a + b)).rounded()) }
            return Code(mix(0), mix(1), mix(2), UInt16(((a + b) * 65_535).rounded()))
        }
        // The four middle pixels of the top row, left to right.
        let expected: [[Code]] = [
            [base, base, base, base],
            [base, over(veil, base), base, base],
            [base, base, solid, base],
            [over(last, base), base, .zero, base],
        ]
        try withIOTestDirectory { directory in
            let full = try png(sixteen(width: 4, height: 3, base))
            var header = full.header
            if orientation != 1 { header.append(exif(orientation: orientation)) }
            let data = try apng(header: header, poster: hasPoster ? full.pixels : nil, frames: [
                APNGFrame(pixels: full.pixels, width: 4, height: 3),
                APNGFrame(pixels: png(sixteen(width: 1, height: 1, veil)).pixels, x: 1, disposal: 2, over: true),
                APNGFrame(pixels: png(sixteen(width: 1, height: 1, solid)).pixels, x: 2, disposal: 1),
                APNGFrame(pixels: png(sixteen(width: 1, height: 1, last)).pixels, over: true),
            ])
            let url = directory.appendingPathComponent("deep.png")
            try data.write(to: url)
            let inventory = try #require(try RasterPages.inspect(url))
            let turned = orientation == 6
            let size = turned ? IntSize(width: 3, height: 4) : IntSize(width: 4, height: 3)
            #expect(inventory.pages.map(\.size) == Array(repeating: size, count: 4))
            let reader = RasterPages.Reader(inventory)
            // Back and forth, since each frame builds on the ones before it.
            for index in [3, 1, 2, 3] {
                let document = try reader.read(index)
                #expect(document.size == size && document.bitDepth == .sixteen && abs(document.resolution - 144) < 0.1)
                let raster = try #require(document.activeLayer?.raster)
                for x in 0..<4 {
                    let point = turned ? IntPoint(x: 2, y: x) : IntPoint(x: x, y: 0)
                    let color = raster.exact16Pixel(at: point) ?? .zero
                    #expect(color == expected[index][x], "frame \(index), pixel \(x)")
                }
            }
            try expectSamePicture(reader.read(0), DocumentIO.read(from: url))
        }
    }

    /// The first frame of an animation with its own poster can be smaller than the canvas. The poster isn't behind it.
    @Test(arguments: [8, 16])
    func posterIsNotBehindTheFirstFrame(depth: Int) throws {
        let red = RGBA(r: 1, g: 0, b: 0), blue = RGBA(r: 0, g: 0, b: 1)
        try withIOTestDirectory { directory in
            func picture(width: Int, height: Int, color: RGBA) throws -> (header: Data, pixels: Data) {
                if depth == 8 { return try png(shallow(width: width, height: height, color: color, alpha: true)) }
                let code = SIMD4(UInt16(color.r * 65_535), UInt16(color.g * 65_535), UInt16(color.b * 65_535), UInt16(60_000))
                return try png(sixteen(width: width, height: height, code))
            }
            let poster = try picture(width: 4, height: 3, color: red), patch = try picture(width: 1, height: 1, color: blue)
            let url = directory.appendingPathComponent("poster.png")
            try apng(header: poster.header, poster: poster.pixels, frames: [
                APNGFrame(pixels: patch.pixels, x: 1), APNGFrame(pixels: patch.pixels, x: 2, over: true),
            ]).write(to: url)
            let inventory = try #require(try RasterPages.inspect(url))
            #expect(inventory.pages.count == 2)
            let reader = RasterPages.Reader(inventory)
            for (index, filled) in [(0, [1]), (1, [1, 2])] {
                let raster = try #require(try reader.read(index).activeLayer?.raster)
                for x in 0..<4 {
                    let pixel = raster.pixel(atDocument: IntPoint(x: x, y: 0))
                    #expect((pixel.w > 0.5) == filled.contains(x) && pixel.x == 0, "frame \(index), pixel \(x)")
                }
            }
            #expect(try DocumentIO.read(from: url).activeLayer?.raster?.pixel(atDocument: IntPoint(x: 3, y: 2)) == .zero)
        }
    }

    @Test(arguments: [1, 6])
    func thumbnailsShowTheComposedFrames(orientation: Int) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let red = SIMD4<UInt16>(65_535, 0, 0, 65_535), blue = SIMD4<UInt16>(0, 0, 65_535, 65_535)
        let full = try png(sixteen(width: 8, height: 4, red)), patch = try png(sixteen(width: 4, height: 4, blue))
        let url = folder.appendingPathComponent("deep.png")
        let header = orientation == 1 ? full.header : full.header + exif(orientation: orientation)
        try apng(header: header, poster: nil, frames: [
            APNGFrame(pixels: full.pixels, width: 8, height: 4),
            APNGFrame(pixels: patch.pixels, width: 4, height: 4, x: 4, disposal: 2),
            APNGFrame(pixels: patch.pixels, width: 4, height: 4),
        ]).write(to: url)
        let thumbnails = RasterPages.Thumbnails(try #require(try RasterPages.inspect(url)))
        for (index, left, right) in [(0, red, red), (1, red, blue), (2, blue, red)] {
            let image = try #require(await thumbnails.image(index, maxPixels: 4))
            let turned = orientation == 6
            #expect(image.width == (turned ? 2 : 4) && image.height == (turned ? 4 : 2))
            let buffer = try #require(PixelBuffer(cgImage: image, colorSpace: ColorProfile.sRGB.cgColorSpace))
            for (x, code) in [(0, left), (3, right)] {
                let color = turned ? buffer.color(1, x) : buffer.color(x, 1)
                #expect((color.r > 0.8) == (code.x > 0) && (color.b > 0.8) == (code.z > 0), "frame \(index), pixel \(x)")
            }
        }
        await thumbnails.close()
        #expect(await thumbnails.image(0, maxPixels: 4) == nil)
    }

    private func deepAnimation(count: Int, poster: Bool = false, orientation: Int = 1) throws -> Data {
        let full = try png(sixteen(width: 256, height: 256, SIMD4(50_000, 100, 1, 55_555)))
        let patch = try png(sixteen(width: 41, height: 32, SIMD4(1, 19_001, 62_345, 32_767)))
        var frames: [APNGFrame] = []
        if !poster { frames.append(APNGFrame(pixels: full.pixels, width: 256, height: 256)) }
        for i in frames.count..<count {
            frames.append(APNGFrame(pixels: patch.pixels, width: 41, height: 32, x: (i * 17) % 215,
                                    disposal: UInt8(i % 3), over: i % 2 == 1))
        }
        let header = orientation == 1 ? full.header : full.header + exif(orientation: orientation)
        return apng(header: header, poster: poster ? full.pixels : nil, frames: frames)
    }

    @Test func scrollingDeepAnimationDecodesEachPatchOnce() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try deepAnimation(count: 100).write(to: url)
        let thumbnails = RasterPages.Thumbnails(try #require(try RasterPages.inspect(url)))
        let decodes = Mutex(0)
        try await APNGExact16.$didDecodeThumbnailPatch.withValue({ _ in decodes.withLock { $0 += 1 } }) {
            for index in 0..<100 {
                _ = try #require(await thumbnails.image(index, maxPixels: 256))
            }
            let forward = decodes.withLock { $0 }
            #expect(forward == 100, "\(forward) patch decodes scrolling forward")
            #expect(APNGExact16.thumbnailCacheByteLimit == 4 << 20)
            let bytes = await thumbnails.thumbnailCacheBytes
            #expect(bytes > 256 * 256 * 4 && bytes <= APNGExact16.thumbnailCacheByteLimit)
            for index in (0..<100).reversed() {
                _ = try #require(await thumbnails.image(index, maxPixels: 256))
            }
            let reverse = decodes.withLock { $0 } - forward
            #expect(reverse <= 800, "\(reverse) patch decodes scrolling back")
        }
        #expect(await thumbnails.thumbnailCacheBytes <= APNGExact16.thumbnailCacheByteLimit)
        _ = try #require(await thumbnails.image(1, maxPixels: 112))
        #expect(await thumbnails.thumbnailCacheBytes <= 256 * 256 * 4)
        await thumbnails.close()
        #expect(await thumbnails.thumbnailCacheBytes == 0)
    }

    @Test func forwardJumpReusesTheLastAvailableThumbnailCheckpoint() throws {
        let data = try deepAnimation(count: 100)
        let animation = try #require(try APNGExact16(data))
        _ = try #require(animation.thumbnail(80, maxPixels: 256))
        _ = try #require(animation.thumbnail(0, maxPixels: 256))

        // The checkpoint for frame 80 exists, but the one for frame 88 has yet to be made.
        let decodes = Mutex(0)
        let image = APNGExact16.$didDecodeThumbnailPatch.withValue({ _ in decodes.withLock { $0 += 1 } }) {
            animation.thumbnail(89, maxPixels: 256)
        }
        let count = decodes.withLock { $0 }
        #expect(count == 10, "\(count) patch decodes jumping to frame 89")
        try expectFresh(#require(image), data: data, index: 89, maxPixels: 256)
    }

    @Test func deepThumbnailCheckpointsFitTheBitmapBudget() throws {
        let data = try deepAnimation(count: 256)
        let animation = try #require(try APNGExact16(data))
        for index in [255, 128, 0, 250] {
            _ = try #require(animation.thumbnail(index, maxPixels: 256))
            #expect(animation.thumbnailCacheBytes == APNGExact16.thumbnailCacheByteLimit)
        }
    }

    private func expectFresh(_ image: CGImage, data: Data, index: Int, maxPixels: Int) throws {
        let fresh = try #require(try APNGExact16(data)?.thumbnail(index, maxPixels: maxPixels))
        try #require(image.width == fresh.width && image.height == fresh.height && image.bitsPerPixel == fresh.bitsPerPixel)
        let actual = try #require(image.dataProvider?.data) as Data
        let expected = try #require(fresh.dataProvider?.data) as Data
        let row = image.width * image.bitsPerPixel / 8
        let matches = (0..<image.height).allSatisfy { y in
            let a = y * image.bytesPerRow, b = y * fresh.bytesPerRow
            return actual[a..<(a + row)] == expected[b..<(b + row)]
        }
        #expect(matches, "Frame \(index) at \(maxPixels) pixels")
    }

    @Test(arguments: [false, true], 1...8)
    func deepThumbnailsMatchFreshDecodesAcrossSeeksAndSizes(poster: Bool, orientation: Int) throws {
        let data = try deepAnimation(count: 27, poster: poster, orientation: orientation)
        let animation = try #require(try APNGExact16(data))
        for limit in [112, 37, 112] {
            for index in Array(0..<10) + [26, 24, 23, 16, 18, 8, 2, 0, 25] {
                let image = try #require(animation.thumbnail(index, maxPixels: limit))
                try expectFresh(image, data: data, index: index, maxPixels: limit)
            }
        }
    }

    @Test func cancellingADecodedPatchLeavesItForTheNextRequest() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try deepAnimation(count: 14, poster: true, orientation: 6)
        try data.write(to: url)
        let thumbnails = RasterPages.Thumbnails(try #require(try RasterPages.inspect(url)))
        let cancelled = await Task {
            await APNGExact16.$didDecodeThumbnailPatch.withValue({ index in
                if index == 9 { withUnsafeCurrentTask { $0?.cancel() } }
            }) {
                await thumbnails.image(9, maxPixels: 112) == nil && Task.isCancelled
            }
        }.value
        #expect(cancelled)
        let decoded = Mutex([Int]())
        let image = await APNGExact16.$didDecodeThumbnailPatch.withValue({ i in decoded.withLock { $0.append(i) } }) {
            await thumbnails.image(10, maxPixels: 112)
        }
        #expect(decoded.withLock { $0 } == [9, 10])
        try expectFresh(#require(image), data: data, index: 10, maxPixels: 112)
        await thumbnails.close()
    }

    @Test func singlePicturesHaveNoPages() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("one.tiff")
            let data = try tiff([picture(width: 4, height: 3, color: .white)])
            try data.write(to: url)
            #expect(try RasterPages.inspect(url) == nil)
            // A file whose only directory calls itself a reduced version still opens.
            let reduced = try replacingFillOrder(in: data, with: 254, long: 1)
            try reduced.write(to: url)
            #expect(try RasterPages.inspect(url) == nil)
            #expect(try DocumentIO.read(from: url).size == IntSize(width: 4, height: 3))
            #expect(try RasterIO.readTransferImage(reduced).size == IntSize(width: 4, height: 3))
        }
    }

    /// Camera raw files are TIFF directories of previews and sensor data.
    @Test func rawPhotosHaveNoPages() throws {
        let pictures = try tiff([picture(width: 4, height: 3, color: .white), picture(width: 9, height: 7, color: .black)])
        let png = UTType.png.identifier as CFString, tiffType = UTType.tiff.identifier as CFString
        #expect(try TIFFDirectory.pages(in: pictures, type: tiffType)?.count == 2)
        #expect(try TIFFDirectory.pages(in: pictures, type: "com.nikon.raw-image" as CFString) == nil)
        #expect(try TIFFDirectory.pages(in: pictures, type: png) == nil)
        let dng = try replacingFillOrder(in: pictures, with: 50706, long: 0x0104_0000)
        #expect(try TIFFDirectory.pages(in: dng, type: tiffType) == nil)
    }

    @Test func gifRestorePreviousComposesSmallFrames() throws {
        let red = RGBA(r: 1, g: 0, b: 0)
        let green = RGBA(r: 0, g: 1, b: 0)
        let blue = RGBA(r: 0, g: 0, b: 1)
        try withIOTestDirectory { directory in
            var data = Data("GIF89a".utf8)
            // Four by three canvas with no global color table.
            data.append(contentsOf: [4, 0, 3, 0, 0x70, 0, 0])
            data.append(try gifFrame(picture(width: 4, height: 3, color: red), x: 0, disposal: 1))
            data.append(try gifFrame(picture(width: 1, height: 1, color: green), x: 1, disposal: 3))
            data.append(try gifFrame(picture(width: 1, height: 1, color: blue), x: 2, disposal: 1))
            data.append(0x3b)
            let url = directory.appendingPathComponent("animation.gif")
            try data.write(to: url)
            let inventory = try #require(try RasterPages.inspect(url))
            #expect(inventory.isAnimated && inventory.pages.count == 3)
            #expect(inventory.pages.allSatisfy { $0.size == IntSize(width: 4, height: 3) })
            #expect(abs((inventory.pages[1].duration ?? 0) - 0.16) < 0.001)
            let reader = RasterPages.Reader(inventory)
            try expectSamePicture(reader.read(0), DocumentIO.read(from: url))
            let second = try #require(try reader.read(1).activeLayer?.raster)
            let last = try #require(try reader.read(2).activeLayer?.raster)
            #expect(second.pixel(atDocument: IntPoint(x: 1, y: 0)) == green.premultiplied)
            #expect(last.pixel(atDocument: IntPoint(x: 1, y: 0)) == red.premultiplied)
            #expect(last.pixel(atDocument: IntPoint(x: 2, y: 0)) == blue.premultiplied)
        }
    }

    @Test(arguments: [false, true])
    func heicDisplayPicturesExcludeGainMaps(hasGainMap: Bool) throws {
        try withIOTestDirectory { directory in
            let original = try #require(Bundle.module.url(forResource: "CodedPQ10", withExtension: "heic", subdirectory: "Fixtures"))
            let url = directory.appendingPathComponent("pictures.heic")
            let data = try heicWithSecondItem(Data(contentsOf: original), gainMap: hasGainMap)
            try data.write(to: url)

            let inventory = try RasterPages.inspect(url)
            if hasGainMap {
                #expect(inventory == nil)
                #expect(try HEIFProfile.imageItems(in: data, count: 1, primaryIndex: 0) == [1])
                let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
                let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
                let contents = properties?[kCGImagePropertyFileContentsDictionary] as? [CFString: Any]
                let images = contents?[kCGImagePropertyImages] as? [[CFString: Any]]
                let auxiliaries = images?.first?[kCGImagePropertyAuxiliaryData] as? [[CFString: Any]]
                let kind = auxiliaries?.first?[kCGImagePropertyAuxiliaryDataType] as? String
                #expect(kind == kCGImageAuxiliaryDataTypeHDRGainMap as String)
            } else {
                let pages = try #require(inventory)
                #expect(pages.pages.count == 2)
                let reader = RasterPages.Reader(pages)
                let standalone = try DocumentIO.read(from: original)
                try expectSamePicture(reader.read(0), standalone)
                try expectSamePicture(reader.read(1), standalone)
            }
        }
    }

    /// Wrap the checked-in coded HEIC samples in a two-item directory, optionally identifying
    /// the second item as an HDR gain-map auxiliary representation of the first.
    private func heicWithSecondItem(_ source: Data, gainMap: Bool) throws -> Data {
        let top = try ICCBoxes.children(source, in: 0..<source.count)
        let fileType = try #require(top.first { $0.type == "ftyp" })
        let metadata = try #require(top.first { $0.type == "meta" })
        let entries = try ICCBoxes.children(source, in: (metadata.body.lowerBound + 4)..<metadata.body.upperBound)
        let info = try #require(entries.first { $0.type == "iinf" })
        let properties = try #require(entries.first { $0.type == "iprp" })
        let location = try #require(entries.first { $0.type == "iloc" })
        let item = Data(source[(info.body.lowerBound + 6)..<info.body.upperBound])
        var secondItem = item
        secondItem[13] = 2
        let propertyBoxes = try ICCBoxes.children(source, in: properties.body)
        let definitions = try #require(propertyBoxes.first { $0.type == "ipco" })
        let associations = try #require(propertyBoxes.first { $0.type == "ipma" })
        var propertyData = Data(source[definitions.body])
        var secondAssociation = Data(source[(associations.body.lowerBound + 8)..<associations.body.upperBound])
        secondAssociation[1] = 2
        if gainMap {
            var auxiliary = Data(repeating: 0, count: 4)
            auxiliary.appendTag("urn:com:apple:photo:2020:aux:hdrgainmap")
            auxiliary.append(0)
            propertyData.append(box("auxC", auxiliary))
            secondAssociation[2] += 1
            let propertyCount = try ICCBoxes.children(source, in: definitions.body).count
            secondAssociation.append(UInt8(propertyCount + 1))
        }
        let ipma = Data([0, 0, 0, 0, 0, 0, 0, 2])
            + source[(associations.body.lowerBound + 8)..<associations.body.upperBound] + secondAssociation
        let iprp = box("iprp", box("ipco", propertyData) + box("ipma", ipma))
        let iinf = box("iinf", Data([0, 0, 0, 0, 0, 2]) + item + secondItem)
        let references = gainMap ? box("iref", Data(repeating: 0, count: 4) + box("auxl", Data([0, 2, 0, 1, 0, 1]))) : Data()
        var meta = Data(repeating: 0, count: 4)
        for entry in entries where entry.type == "hdlr" || entry.type == "dinf" || entry.type == "pitm" {
            meta.append(source[entry.range])
        }
        meta.append(iinf + references + iprp)

        let payloadStart = RasterICC.number(source, location.body.upperBound - 8, 4)
        let length = RasterICC.number(source, location.body.upperBound - 4, 4)
        try #require(payloadStart + length <= source.count)
        let payload = Data(source[payloadStart..<(payloadStart + length)])
        var iloc = Data([0, 0, 0, 0, 0x44, 0, 0, 2])
        let firstOffset = fileType.range.count + 8 + meta.count + 8 + iloc.count + 2 * 14 + 8
        for itemID in 1...2 {
            iloc.appendBE(UInt16(itemID))
            iloc.appendBE(UInt16(0))
            iloc.appendBE(UInt16(1))
            iloc.appendBE(UInt32(firstOffset + (itemID - 1) * length))
            iloc.appendBE(UInt32(length))
        }
        return Data(source[fileType.range]) + box("meta", meta + box("iloc", iloc)) + box("mdat", payload + payload)
    }

    private func box(_ tag: String, _ data: Data) -> Data {
        var box = Data()
        box.appendBE(UInt32(8 + data.count))
        box.appendTag(tag)
        box.append(data)
        return box
    }

    private func gifFrame(_ image: CGImage, x: UInt8, disposal: UInt8) throws -> Data {
        let encoded = try #require(CFDataCreateMutable(nil, 0))
        let writer = try #require(CGImageDestinationCreateWithData(encoded, UTType.gif.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil)
        try #require(CGImageDestinationFinalize(writer))
        let data = encoded as Data
        let global = data[10]
        var index = 13 + (global & 0x80 == 0 ? 0 : 3 << (Int(global & 7) + 1))
        let paletteEnd = index
        while index < data.count, data[index] == 0x21 {
            index += 2
            while index < data.count, data[index] > 0 { index += 1 + Int(data[index]) }
            index += 1
        }
        try #require(index + 10 < data.count && data[index] == 0x2c)
        var descriptor = Data(data[index..<(index + 10)])
        descriptor[1] = x
        var frame = Data([0x21, 0xf9, 4, disposal << 2, 16, 0, 0, 0])
        if descriptor[9] & 0x80 == 0 {
            try #require(paletteEnd > 13)
            descriptor[9] |= 0x80 | (global & 7)
            frame.append(descriptor)
            frame.append(data[13..<paletteEnd])
        } else {
            frame.append(descriptor)
        }
        frame.append(data[(index + 10)..<(data.count - 1)])
        return frame
    }

    /// Two by one gray pixels per page, white and black, in so many bits.
    private func tinyTIFF(_ pages: [Int]) -> Data {
        var data = Data("MM\0*".utf8)
        data.appendBE(UInt32(8))
        for (index, bits) in pages.enumerated() {
            let fields: [(UInt16, UInt16, Int)] = [(256, 4, 2), (257, 4, 1), (258, 3, bits), (259, 3, 1), (262, 3, 1),
                                                   (273, 4, data.count + 2 + 9 * 12 + 4), (277, 3, 1), (278, 4, 1), (279, 4, 2)]
            let next = data.count + 2 + 9 * 12 + 4 + 2
            data.appendBE(UInt16(fields.count))
            for (tag, type, value) in fields {
                data.appendBE(tag)
                data.appendBE(type)
                data.appendBE(UInt32(1))
                if type == 3 {
                    data.appendBE(UInt16(value))
                    data.appendBE(UInt16(0))
                } else { data.appendBE(UInt32(value)) }
            }
            data.appendBE(UInt32(index == pages.count - 1 ? 0 : next))
            data.append(contentsOf: bits == 8 ? [255, 0] : [0x80, 0])
        }
        return data
    }

    private func writeRaster(_ url: URL, width: Int, depth: Int, photometric: UInt16,
                             rgbProfile: ColorProfile = .displayP3) throws {
        let colors = switch photometric { case 1: 1; case 5: 4; default: 3 }
        let bytes: Data? = switch photometric {
        case 1: WorkingColorProfile.genericGray().bytes
        case 5: try CMYKProfile.generic().bytes
        case 2: depth == 32 ? try HDRChromaticities.exr.profile(name: "Linear RGB", origin: .embedded).bytes : WorkingColorProfile.system(rgbProfile).bytes
        default: nil
        }
        var pixels = Data()
        for pixel in 0..<(width * 2) {
            for channel in 0..<(colors + 1) {
                let alpha = channel == colors
                switch depth {
                case 8: pixels.append(alpha ? 145 : UInt8(50 + pixel + channel * 30))
                case 16: pixels.appendBE(alpha ? UInt16(30_003) : UInt16(18_653 + pixel + channel * 271))
                default: pixels.appendBE((alpha ? Float(0.5) : Float(pixel) / 11 + Float(channel)).bitPattern)
                }
            }
        }
        try TIFFStripWriter.write(size: .init(width: width, height: 2), colors: colors, alpha: true, depth: depth,
                                  photometric: photometric, profile: bytes, resolution: 96, compression: .none, to: url) {
            try $0(pixels, false)
        }
    }

    private func joinClassicTIFF(_ a: URL, _ b: URL) throws -> Data {
        var first = try Data(contentsOf: a)
        var second = try Data(contentsOf: b)
        let start = try TIFFDirectory(first)
        let end = try TIFFDirectory(second)
        #expect(start.width == 4 && end.width == 4 && !start.little && !end.little)
        let delta = first.count
        for field in end.fields {
            let tag = RasterICC.number(second, field, 2)
            let type = RasterICC.number(second, field + 2, 2)
            let count = RasterICC.number(second, field + 4, 4)
            let width = switch type { case 3: 2; case 4: 4; case 5: 8; default: 1 }
            let value = RasterICC.number(second, field + 8, 4)
            if tag == 273 {
                #expect(count == 1, "the tiny writer fixture has exactly one strip")
                replaceWord(value + delta, at: field + 8, in: &second)
            } else if count * width > 4 {
                replaceWord(value + delta, at: field + 8, in: &second)
            }
        }
        replaceWord(end.offset + delta, at: start.nextOffset, in: &first)
        first.append(second)
        return first
    }

    private func replaceWord(_ number: Int, at offset: Int, in data: inout Data) {
        var word = Data()
        word.appendBE(UInt32(number))
        data.replaceSubrange(offset..<(offset + 4), with: word)
    }

    private func expectSamePicture(_ actual: Document, _ expected: Document) throws {
        #expect(actual.size == expected.size && actual.bitDepth == expected.bitDepth)
        #expect(actual.colorMode == expected.colorMode && actual.resolution == expected.resolution)
        #expect(actual.colorProfile.bytes == expected.colorProfile.bytes)
        #expect(actual.cmykProfile?.bytes == expected.cmykProfile?.bytes)
        if let inks = actual.activeLayer?.inkRaster, let reference = expected.activeLayer?.inkRaster {
            for x in 0..<actual.size.width {
                for y in 0..<actual.size.height {
                    let point = IntPoint(x: x, y: y)
                    #expect(inks.sample(at: point) == reference.sample(at: point))
                }
            }
        } else {
            let tiles = try #require(actual.activeLayer?.raster?.surface.tiles)
            let reference = try #require(expected.activeLayer?.raster?.surface.tiles)
            #expect(tiles.keys == reference.keys)
            for (coordinate, tile) in tiles {
                let other = try #require(reference[coordinate])
                #expect(tile.withUnsafeBytes { bytes in other.withUnsafeBytes { bytes.elementsEqual($0) } })
            }
        }
    }

    private struct APNGFrame {
        var pixels: Data
        var width = 1, height = 1, x = 0
        var disposal: UInt8 = 0
        var over = false
    }

    private func apng(header: Data, poster: Data?, frames: [APNGFrame]) -> Data {
        var data = header
        var animation = Data()
        animation.appendBE(UInt32(frames.count))
        animation.appendBE(UInt32(0))
        data.append(Exact16PNG.chunk("acTL", animation))
        if let poster { data.append(Exact16PNG.chunk("IDAT", poster)) }
        var sequence: UInt32 = 0
        for (index, frame) in frames.enumerated() {
            var control = Data()
            control.appendBE(sequence)
            sequence += 1
            for value in [frame.width, frame.height, frame.x, 0] { control.appendBE(UInt32(value)) }
            control.appendBE(UInt16(index + 1))
            control.appendBE(UInt16(10))
            control.append(contentsOf: [frame.disposal, frame.over ? 1 : 0])
            data.append(Exact16PNG.chunk("fcTL", control))
            if index == 0, poster == nil {
                data.append(Exact16PNG.chunk("IDAT", frame.pixels))
            } else {
                var payload = Data()
                payload.appendBE(sequence)
                sequence += 1
                payload.append(frame.pixels)
                data.append(Exact16PNG.chunk("fdAT", payload))
            }
        }
        data.append(Exact16PNG.chunk("IEND", Data()))
        return data
    }

    private func exif(orientation: Int) -> Data {
        var exif = Data("II*\0".utf8)
        exif.append(contentsOf: [8, 0, 0, 0, 1, 0, 0x12, 1, 3, 0, 1, 0, 0, 0, UInt8(orientation), 0, 0, 0, 0, 0, 0, 0])
        return Exact16PNG.chunk("eXIf", exif)
    }

    private func shallow(width: Int, height: Int, color: RGBA, alpha: Bool = false) throws -> CGImage {
        let info: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: ColorProfile.sRGB.cgColorSpace, bitmapInfo: info.rawValue))
        context.setFillColor(red: CGFloat(color.r), green: CGFloat(color.g), blue: CGFloat(color.b), alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    /// A 16-bit PNG of one color, with its transparency channel.
    private func sixteen(width: Int, height: Int, _ code: SIMD4<UInt16>) throws -> Data {
        var raster = RasterContent(surface: TiledSurface(format: .rgba16u))
        let size = IntSize(width: width, height: height)
        raster.editExact16(in: IntRect(size: size)) { _, _ in code }
        var data = Data()
        try Exact16PNG.write(raster, size: size, gray: false, profile: nil, resolution: 144) { data.append($0) }
        return data
    }

    /// Turns the FillOrder field of the first directory into another one.
    private func replacingFillOrder(in data: Data, with tag: Int, long value: Int) throws -> Data {
        let first = try TIFFDirectory(data)
        #expect(first.width == 4)
        let field = try #require(first.fields.first { RasterICC.number(data, $0, 2, little: first.little) == 266 })
        var result = data
        let bytes = first.bytes(tag, count: 2) + first.bytes(4, count: 2) + first.bytes(1, count: 4) + first.bytes(value, count: 4)
        result.replaceSubrange(field..<(field + bytes.count), with: bytes)
        return result
    }

    private func png(_ image: CGImage) throws -> (header: Data, pixels: Data) {
        let encoded = try #require(CFDataCreateMutable(nil, 0))
        let encoder = try #require(CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))
        return try png(encoded as Data)
    }

    private func png(_ data: Data) throws -> (header: Data, pixels: Data) {
        var offset = 8
        var start: Int?, pixels = Data()
        while offset <= data.count - 12 {
            let length = RasterICC.number(data, offset, 4)
            if RasterICC.tag(data, offset + 4, "IDAT") {
                if start == nil { start = offset }
                pixels.append(data[(offset + 8)..<(offset + 8 + length)])
            }
            offset += length + 12
        }
        return (Data(data[..<(try #require(start))]), pixels)
    }

    private func picture(width: Int, height: Int, color: RGBA) throws -> CGImage {
        try #require(PixelBuffer(width: width, height: height, fill: color)
            .makeCGImage(colorSpace: ColorProfile.sRGB.cgColorSpace))
    }

    private func tiff(_ images: [CGImage]) throws -> Data {
        let data = try #require(CFDataCreateMutable(nil, 0))
        let encoder = try #require(CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, images.count, nil))
        for image in images { CGImageDestinationAddImage(encoder, image, nil) }
        try #require(CGImageDestinationFinalize(encoder))
        return data as Data
    }
}
