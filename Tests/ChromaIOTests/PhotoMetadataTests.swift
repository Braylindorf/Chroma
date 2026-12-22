import ChromaCore
@testable import ChromaIO
import CoreGraphics
import Foundation
import ImageIO
import PrismColorCore
import Testing

@Suite struct PhotoMetadataTests {
    @Test func openedJPEGKeepsCameraAndCaptionThroughNativeSave() throws {
        let original = temporary("jpg")
        let native = temporary("chroma")
        let exported = temporary("jpg")
        defer { remove(original, native, exported) }
        try fixture(to: original)
        let opened = try DocumentIO.read(from: original)
        #expect(opened.size == IntSize(width: 24, height: 32))
        try DocumentIO.writeNative(opened, to: native)
        let restored = try DocumentIO.read(from: native)
        let pixels = try #require(restored.activeLayer?.raster).read(documentRect: restored.bounds)
        try DocumentIO.export(document: restored, flattened: pixels, format: .jpeg, options: .init(), to: exported)
        let packet = try xmp(at: exported)
        #expect(packet.contains("FixtureCamera"))
        #expect(packet.contains("FixtureLens"))
        #expect(packet.contains("FixtureAuthor"))
        #expect(packet.contains("FixtureCaption"))
        #expect(!packet.contains("GPSLatitude"))
    }

    @Test(arguments: [ExportFormat.jpeg, .heic, .avif, .tiff, .png, .webp, .gif])
    func rasterExportPoliciesKeepPixelsAndICC(format: ExportFormat) throws {
        guard format.hasPlatformEncoder else { return }
        try withIOTestDirectory { directory in
            let original = directory.appendingPathComponent("original.jpg")
            try fixture(to: original)
            let document = try DocumentIO.read(from: original)
            let stored = String(decoding: try #require(document.photoMetadata).xmpPacket, as: UTF8.self)
            for field in ["Orientation", "PixelXDimension", "PixelYDimension", "ColorSpace", "XResolution", "YResolution"] {
                #expect(!stored.contains(field))
            }
            #expect(stored.contains("© Léa 著作権"))
            let flattened = try #require(document.activeLayer?.raster).read(documentRect: document.bounds)
            var referencePixels: [Float16]?
            var referenceICC: Data?
            for (policy, location) in [(ExportMetadata.none, true), (.copyrightAndContact, true), (.all, false), (.all, true)] {
                var options = ExportOptions()
                options.metadata = policy
                options.includeLocation = location
                // Use the ordinary scaled composite path and non-square dimensions so a second rotation is apparent.
                options.scale = 0.5
                let url = directory.appendingPathComponent("output.\(format.fileExtension)")
                try DocumentIO.export(document: document, flattened: flattened, format: format, options: options, to: url)
                let result = try DocumentIO.read(from: url)
                #expect(result.size == IntSize(width: 12, height: 16))
                let data = try Data(contentsOf: url)
                let packet = try xmp(at: url)
                let keepsAll = policy == .all
                let keepsLocation = keepsAll && location
                #expect(packet.contains("FixtureCamera") == keepsAll)
                #expect(packet.contains("FixtureLens") == keepsAll)
                #expect(packet.contains("FixtureCaption") == keepsAll)
                #expect(packet.contains("2024-01-02") == keepsAll)
                #expect(packet.contains("FixtureAuthor") == (policy != .none))
                #expect(packet.contains("© Léa 著作権") == (policy != .none))
                #expect(packet.contains("author@example.com") == (policy != .none))
                #expect(packet.contains("GPSLatitude") == keepsLocation)
                #expect(packet.contains("GPSLongitude") == keepsLocation)
                if !keepsLocation {
                    for rawTag in ["GPSLatitude", "GPSLongitude", "13,30N", "22,15E"] {
                        #expect(data.range(of: Data(rawTag.utf8)) == nil)
                    }
                }
                let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
                let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
                #expect((props[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
                if format != .gif && format != .webp {
                    let dpi = try #require(props[kCGImagePropertyDPIWidth] as? Double)
                    #expect(abs(dpi - 144) < 0.05)
                }
                if !keepsLocation { #expect(props[kCGImagePropertyGPSDictionary] == nil) }
                let pixels = try #require(result.activeLayer?.raster).read(documentRect: result.bounds).data
                let container = RasterICC.Container(try #require(format.imageIODestinationType).identifier)
                let icc = try RasterICC.read(data, container: container)
                if policy == .none {
                    referencePixels = pixels
                    referenceICC = icc
                } else {
                    #expect(pixels == referencePixels)
                    #expect(icc == referenceICC)
                }
            }
        }
    }

    @Test(arguments: [ExportFormat.png, .tiff], [ColorMode.rgb, .grayscale])
    func exact16ExportsKeepWordsAndICC(format: ExportFormat, mode: ColorMode) throws {
        try withIOTestDirectory { directory in
            let original = directory.appendingPathComponent("original.jpg")
            try fixture(to: original)
            let size = IntSize(width: 17, height: 13)
            var raster = RasterContent(format: .rgba16u)
            raster.editExact16(in: IntRect(size: size)) { point, _ in
                let first = UInt16(point.x + 257)
                let alpha: UInt16 = point.y == 0 ? 0 : 65535
                if mode == .grayscale { return SIMD4(first, first, first, alpha) }
                return SIMD4(first, UInt16(point.y + 1027), 65534, alpha)
            }
            let profile: WorkingColorProfile = mode == .grayscale ? .genericGray() : .adobeRGB
            var document = Document(size: size, resolution: 140, workingProfile: profile, pixelFormat: .rgba16u,
                                    layers: [Layer(name: "Words", content: .pixels(raster))])
            document.colorMode = mode
            document.photoMetadata = try DocumentIO.read(from: original).photoMetadata
            let composite = PixelBuffer(size: size)
            var options = ExportOptions()
            options.sixteenBit = true
            let taggedURL = directory.appendingPathComponent("tagged.\(format.fileExtension)")
            let bareURL = directory.appendingPathComponent("bare.\(format.fileExtension)")
            try DocumentIO.export(document: document, flattened: composite, format: format, options: options, to: taggedURL)
            options.metadata = .none
            try DocumentIO.export(document: document, flattened: composite, format: format, options: options, to: bareURL)
            let tagged = try DocumentIO.read(from: taggedURL), bare = try DocumentIO.read(from: bareURL)
            #expect(tagged.pixelFormat == .rgba16u && bare.pixelFormat == .rgba16u)
            #expect(tagged.colorProfile.bytes == profile.bytes && bare.colorProfile.bytes == profile.bytes)
            let taggedRaster = try #require(tagged.activeLayer?.raster)
            let bareRaster = try #require(bare.activeLayer?.raster)
            #expect(taggedRaster.surface.tiles.count == 1 && bareRaster.surface.tiles.count == 1)
            let taggedWords = try #require(taggedRaster.surface.tiles.values.first).withUnsafeBytes { Data($0) }
            let bareWords = try #require(bareRaster.surface.tiles.values.first).withUnsafeBytes { Data($0) }
            #expect(taggedWords == bareWords)
            let packet = String(decoding: try #require(tagged.photoMetadata).xmpPacket, as: UTF8.self)
            #expect(packet.contains("FixtureCamera") && !packet.contains("GPSLatitude"))
            #expect(bare.photoMetadata == nil)
        }
    }

    @Test(arguments: [ColorMode.lab, .cmyk], [BitDepth.eight, .sixteen])
    func specializedTIFFRetainsMetadataAndSamples(mode: ColorMode, depth: BitDepth) throws {
        try withIOTestDirectory { directory in
            let original = directory.appendingPathComponent("source.jpg")
            try fixture(to: original)
            var document = try DocumentIO.read(from: original)
            let metadata = try #require(document.photoMetadata)
            if mode == .cmyk {
                let format: CMYKFormat = depth == .sixteen ? .cmyk16 : .cmyk8
                document = Document(size: document.size, inkFormat: format, profile: try .generic(), background: .black(format))
            } else {
                document.colorMode = .lab
                document.bitDepth = depth
            }
            document.photoMetadata = metadata
            let composite = document.activeLayer?.raster?.read(documentRect: document.bounds) ?? PixelBuffer(size: document.size)
            let taggedURL = directory.appendingPathComponent("tagged.tiff")
            let bareURL = directory.appendingPathComponent("bare.tiff")
            var options = ExportOptions()
            options.includeLocation = true
            try DocumentIO.export(document: document, flattened: composite, format: .tiff, options: options, to: taggedURL)
            options.metadata = .none
            try DocumentIO.export(document: document, flattened: composite, format: .tiff, options: options, to: bareURL)
            let tagged = try DocumentIO.read(from: taggedURL), bare = try DocumentIO.read(from: bareURL)
            #expect(tagged.colorMode == mode && bare.colorMode == mode)
            #expect(tagged.bitDepth == depth && bare.bitDepth == depth)
            let packet = String(decoding: try #require(tagged.photoMetadata).xmpPacket, as: UTF8.self)
            #expect(packet.contains("FixtureCaption") && packet.contains("GPSLatitude"))
            #expect(bare.photoMetadata == nil)
            if mode == .cmyk {
                let taggedInks = try #require(tagged.activeLayer?.inkRaster)
                let bareInks = try #require(bare.activeLayer?.inkRaster)
                for y in 0..<tagged.size.height {
                    for x in 0..<tagged.size.width {
                        let point = IntPoint(x: x, y: y)
                        #expect(taggedInks.sample(at: point) == bareInks.sample(at: point))
                    }
                }
            } else {
                let taggedPixels = try #require(tagged.activeLayer?.raster).read(documentRect: tagged.bounds)
                let barePixels = try #require(bare.activeLayer?.raster).read(documentRect: bare.bounds)
                #expect(taggedPixels.data == barePixels.data)
            }
            let first = try #require(try RasterICC.read(Data(contentsOf: taggedURL), container: .tiff))
            let second = try #require(try RasterICC.read(Data(contentsOf: bareURL), container: .tiff))
            if mode == .lab {
                #expect(try sameGeneratedLabProfile(first, second))
            } else {
                #expect(first == second)
            }
        }
    }

    private func sameGeneratedLabProfile(_ first: Data, _ second: Data) throws -> Bool {
        guard try ICCProfile(bytes: first).colorModel == .lab,
              try ICCProfile(bytes: second).colorModel == .lab else { return false }
        // Generic Lab is generated at export time. Only the ICC creation date can differ.
        return first.prefix(24) == second.prefix(24) && first.dropFirst(36) == second.dropFirst(36)
    }

    @Test func generatedLabProfileIgnoresOnlyCreationTime() throws {
        let lab = try #require(CGColorSpace(name: CGColorSpace.genericLab)?.copyICCData() as Data?)
        try #require(lab.count >= 132)
        var later = lab
        later[35] = (later[35] + 1) % 60
        #expect(try sameGeneratedLabProfile(lab, later))
        later[67] ^= 1 // Rendering intent.
        #expect(try !sameGeneratedLabProfile(lab, later))
        #expect(throws: Error.self) { try sameGeneratedLabProfile(lab, Data()) }
    }

    @Test(arguments: ["chroma", "psd", "psb"])
    func layeredFilesFollowTheExportChoice(ext: String) throws {
        try withIOTestDirectory { directory in
            let original = directory.appendingPathComponent("source.jpg")
            try fixture(to: original)
            let document = try DocumentIO.read(from: original)
            let pixels = try #require(document.activeLayer?.raster).read(documentRect: document.bounds)
            let url = directory.appendingPathComponent("output.\(ext)")
            let format: ExportFormat = ext == "chroma" ? .chroma : .psd
            for (policy, location) in [(ExportMetadata.none, true), (.copyrightAndContact, true), (.all, false), (.all, true)] {
                var options = ExportOptions()
                options.metadata = policy
                options.includeLocation = location
                try DocumentIO.export(document: document, flattened: pixels, format: format, options: options, to: url)
                let read = try DocumentIO.read(from: url)
                let packet = read.photoMetadata.map { String(decoding: $0.xmpPacket, as: UTF8.self) } ?? ""
                #expect(read.size == document.size && read.layers.count == document.layers.count)
                #expect(packet.contains("FixtureCamera") == (policy == .all))
                #expect(packet.contains("© Léa 著作権") == (policy != .none))
                #expect(packet.contains("GPSLatitude") == (policy == .all && location))
                let bytes = try Data(contentsOf: url)
                #expect((bytes.range(of: Data("GPSLatitude".utf8)) != nil) == (policy == .all && location))
                if format == .chroma {
                    let manifest = try NativeAnnotationsTests.manifest(url)
                    #expect((manifest["photoMetadata"] != nil) == (policy != .none))
                    #expect(manifest["features"] == nil, "readers that don't know the field still open the file")
                }
            }
        }
    }

    @Test func malformedOrOversizedPacketsDoNotBlockAnOpen() throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 3, height: 2)
            let raster = RasterContent(format: .rgba16u)
            let url = directory.appendingPathComponent("bad.png")
            let oversize = Data(("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:tiff="http://ns.adobe.com/tiff/1.0/"><tiff:Make>
            """ + String(repeating: "a", count: PhotoMetadata.maximumByteCount) +
                "</tiff:Make></rdf:Description></rdf:RDF></x:xmpmeta>").utf8)
            let entity = Self.packet("<photoshop:City>&place;</photoshop:City>", before: #"<!DOCTYPE x [<!ENTITY place "Expanded">]>"#)
            #expect(PhotoMetadataIO.read(packet: Self.packet("")) != nil)
            #expect(PhotoMetadataIO.read(packet: entity) == nil, "a packet can't define entities")
            for packet in [Data("<broken".utf8), oversize] {
                #expect(PhotoMetadataIO.read(packet: packet) == nil)
                try FileIO.atomically(to: url) { output in
                    try Exact16PNG.write(raster, size: size, gray: false, profile: nil, resolution: 72, xmpPacket: packet) {
                        try output.write(contentsOf: $0)
                    }
                }
                let read = try DocumentIO.read(from: url)
                #expect(read.size == size && read.pixelFormat == .rgba16u)
                #expect(read.photoMetadata == nil)
            }
        }
    }

    /// Place names are as telling as coordinates.
    @Test func placeNamesLeaveWithTheLocation() throws {
        let metadata = try #require(PhotoMetadataIO.read(packet: Self.packet("""
            <photoshop:City>FixtureCity</photoshop:City><photoshop:Country>FixtureCountry</photoshop:Country>
            <Iptc4xmpCore:Location>FixtureStreet</Iptc4xmpCore:Location>
            <Iptc4xmpExt:LocationCreated><rdf:Bag><rdf:li rdf:parseType="Resource"><Iptc4xmpExt:Sublocation>FixturePlace</Iptc4xmpExt:Sublocation></rdf:li></rdf:Bag></Iptc4xmpExt:LocationCreated>
            """)))
        let places = ["FixtureCity", "FixtureCountry", "FixtureStreet", "FixturePlace"]
        func exported(_ policy: ExportMetadata, location: Bool) -> String {
            var options = ExportOptions()
            options.metadata = policy
            options.includeLocation = location
            return PhotoMetadataIO.export(metadata, options: options).map { String(decoding: $0.xmpPacket, as: UTF8.self) } ?? ""
        }
        let everything = exported(.all, location: true), shared = exported(.all, location: false)
        for place in places { #expect(everything.contains(place) && !shared.contains(place), "\(place)") }
        #expect(shared.contains("FixtureCamera"))
        #expect(!places.contains { exported(.copyrightAndContact, location: true).contains($0) })
    }

    /// Optional data never stands between a person and their document.
    @Test func aDamagedNativeFieldIsLeftBehind() throws {
        for field in [#"17"#, #""<broken""#, #"{"packet": true}"#, #""""#] {
            let read = try JSONDecoder().decode(NativePhotoMetadata.self, from: Data(field.utf8))
            #expect(read.value == nil, "\(field)")
        }
    }

    private static func packet(_ tags: String, before: String = "") -> Data {
        Data((before + """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:tiff="http://ns.adobe.com/tiff/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
              xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/" xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/">
              <tiff:Make>FixtureCamera</tiff:Make>\(tags)
            </rdf:Description></rdf:RDF></x:xmpmeta>
            """).utf8)
    }

    @Test func exactPNGWithoutMetadataHasNoTextChunk() throws {
        let size = IntSize(width: 1, height: 1)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { _, _ in SIMD4(1, 257, 65534, 65535) }
        let document = Document(size: size, workingProfile: .sRGB, pixelFormat: .rgba16u,
                                layers: [Layer(name: "Pixels", content: .pixels(raster))])
        let url = temporary("png")
        defer { remove(url) }
        var options = ExportOptions()
        options.sixteenBit = true
        try DocumentIO.exportExact16(document, format: .png, options: options, to: url)
        #expect(try Data(contentsOf: url).range(of: Data("iTXt".utf8)) == nil)
    }

    @Test func clipboardPNGOmitsTheFileOrientationTag() throws {
        let png = try #require(DocumentIO.encodePNG(PixelBuffer(size: IntSize(width: 4, height: 3)), workingProfile: .sRGB))
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyOrientation] == nil)
    }

    private func fixture(to url: URL) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8,
                                             bytesPerRow: 128, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 17, height: 24))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyDPIWidth: 144,
            kCGImagePropertyDPIHeight: 144,
            kCGImagePropertyTIFFDictionary: ["Make": "FixtureCamera", "Model": "FixtureModel"],
            kCGImagePropertyExifDictionary: ["LensModel": "FixtureLens", "DateTimeOriginal": "2024:01:02 03:04:05"],
            kCGImagePropertyGPSDictionary: ["Latitude": 13.5, "LatitudeRef": "N", "Longitude": 22.25, "LongitudeRef": "E"],
            kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCByline: ["FixtureAuthor"],
                kCGImagePropertyIPTCCaptionAbstract: "FixtureCaption",
                kCGImagePropertyIPTCCopyrightNotice: "© Léa 著作権",
                kCGImagePropertyIPTCCreatorContactInfo: [kCGImagePropertyIPTCContactInfoEmails: "author@example.com"]
            ]
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
    }

    private func xmp(at url: URL) throws -> String {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let packet = CGImageMetadataCreateXMPData(metadata, nil) else { return "" }
        return String(decoding: packet as Data, as: UTF8.self)
    }

    private func temporary(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(ext)")
    }

    private func remove(_ urls: URL...) {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}
