import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDAnnotationTests {
    @Test(arguments: ["psd", "psb"])
    func preservesPrintResolutionUntilEdited(ext: String) throws {
        try withIOTestDirectory { directory in
            let url = directory.appending(path: "Print.\(ext)")
            let native = directory.appending(path: "Print.chroma")
            func writeResolution(_ document: Document) throws -> Data {
                try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
                var record = try #require(resources(at: url)[1005]?.bytes)
                return Data(try record.bytes(record.remaining))
            }
            for vertical in [UInt32(150 << 16) + 1, 300 << 16, 0] {
                let source = binary(UInt32(300 << 16)) + binary(UInt16(1), 2)
                    + binary(vertical) + binary(UInt16(2), 5)
                let doc = try readPSD(resources: irb(1005, source))
                #expect(doc.resolution == 300)
                #expect(try writeResolution(doc) == source)
                try DocumentIO.writeNative(doc, to: native)
                var reopened = try DocumentIO.read(from: native)
                #expect(try writeResolution(reopened) == source)
                reopened.resolution = 120
                let axis = binary(UInt32(120 << 16)) + binary(UInt16(1), 1)
                #expect(try writeResolution(reopened) == axis + axis)
            }
        }
    }

    @Test(arguments: [UInt16(8), 16], [false, true])
    func preservesCMYKProfilePolicy(depth: UInt16, tagged: Bool) throws {
        try withIOTestDirectory { directory in
            let url = directory.appending(path: "Plates.psd")
            let native = directory.appending(path: "Plates.chroma")
            let profile = try CMYKProfile.generic()
            for untagged in [true, false] {
                var file = Data("8BPS".utf8) + binary(UInt16(1)) + Data(count: 6)
                file.append(binary(UInt16(4)) + binary(UInt32(1), 1) + binary(depth, 4))
                file.appendBE(UInt32(0))
                var fields = tagged ? irb(1039, profile.bytes) : Data()
                if untagged { fields.append(irb(1041, Data([1]))) }
                try file.appendSized(fields)
                file.appendBE(UInt32(0))
                file.appendBE(UInt16(0))
                file.append(depth == 8 ? Data([10, 21, 32, 43]) : binary(UInt16(10), 321, 1322, 60443))
                let opened = try PSDReader.readForEditing(file, labProfile: { _ in .sRGB }, labConversion: .init())
                try #require(opened.canSaveInPlace)
                var doc = opened.document
                doc.layers[0].name = "Renamed"
                let sample = try #require(doc.activeLayer?.inkRaster?.sample(at: .zero))
                try DocumentIO.writeNative(doc, to: native)
                for copy in [doc, try DocumentIO.read(from: native)] {
                    let embed = tagged || !untagged
                    #expect(ExportFormat.psd.fixedProfileSetting(for: copy) == embed)
                    #expect(ExportFormat.tiff.fixedProfileSetting(for: copy) == true)
                    var options = ExportOptions()
                    options.embedColorProfile = ExportFormat.psd.fixedProfileSetting(for: copy) ?? true
                    try DocumentIO.exportInks(copy, format: .psd, options: options, to: url)
                    let output = try resources(at: url)
                    var flag = output[1041]?.bytes
                    #expect(try flag?.u8() == (untagged ? 1 : nil))
                    #expect((output[1039] != nil) == (tagged || !untagged))
                    let reopened = try DocumentIO.read(from: url)
                    #expect(reopened.cmykProfile?.bytes == profile.bytes)
                    #expect(reopened.activeLayer?.inkRaster?.sample(at: .zero) == sample)
                }
            }
        }
    }

    @Test(arguments: ["psd", "psb"], [ColorMode.rgb, .cmyk])
    func roundTripDocumentAnnotations(ext: String, mode: ColorMode) throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 73, height: 49)
            let preview = PixelBuffer(width: size.width, height: size.height, fill: .white)
            var doc = mode == .cmyk ? Document(size: size, inkFormat: .cmyk16, profile: try .generic())
                : Document(size: size, layers: [.pixels("Paint", buffer: preview)])
            let smooth = PathAnchor(CGPoint(x: 3.125, y: 48.3), in: CGPoint(x: -11.2, y: 13.3),
                                    out: CGPoint(x: 77.1, y: 51.6), kind: .smooth)
            let corner = PathAnchor(CGPoint(x: 13, y: 31.23), out: CGPoint(x: 17.7, y: 29))
            let closed = Subpath(anchors: [smooth, corner, PathAnchor(CGPoint(x: 33, y: 17))], isClosed: true)
            let open = Subpath(anchors: [corner, smooth])
            doc.workPath = VectorPath(name: "Work Path", subpaths: [closed])
            let unicode = "Détourage 🖋 " + String(repeating: "東", count: 260)
            doc.paths = [VectorPath(name: "Outline", subpaths: [closed, open]),
                         VectorPath(name: unicode, subpaths: [open]), VectorPath(name: "")]
            doc.activePathID = mode == .rgb ? doc.paths[1].id : doc.workPath?.id
            doc.slices = [Slice(rect: IntRect(x: 12, y: 8, width: 30, height: 25), name: "バナー 🌈"),
                          Slice(rect: IntRect(x: 2, y: 3, width: 24, height: 15))]
            doc.colorSamplers = [ColorSampler(at: CGPoint(x: 72.5, y: 6.5)),
                                 ColorSampler(at: CGPoint(x: 2.5, y: 48.5))]
            let url = directory.appendingPathComponent("annotations.\(ext)")
            try DocumentIO.writePSD(doc, flattened: preview, to: url)
            let read = try DocumentIO.read(from: url)
            #expect(read.colorMode == doc.colorMode)
            #expect(read.bitDepth == doc.bitDepth)
            #expect(read.cmykProfile?.bytes == doc.cmykProfile?.bytes)
            #expect(read.activePath?.name == doc.activePath?.name)
            #expect(read.slices.map(\.rect) == doc.slices.map(\.rect))
            #expect(read.slices.map(\.name) == doc.slices.map(\.name))
            #expect(read.colorSamplers.map(\.location) == doc.colorSamplers.map(\.location))
            expectPath(try #require(read.workPath), try #require(doc.workPath), size: size)
            try #require(read.paths.count == doc.paths.count)
            for (actual, expected) in zip(read.paths, doc.paths) { expectPath(actual, expected, size: size) }

            let resource = try resources(at: url)
            #expect(resource[2000]?.name == Data("Outline".utf8))
            #expect(resource[2001]?.name.count == 255)
            #expect(resource[2999] == nil)
            #expect(resource[1077] == nil)
            var sampler = try #require(resource[1073]?.bytes)
            #expect(try sampler.u32() == 3)
            #expect(try sampler.u32() == 2)
            #expect(try sampler.u32() == 1)
            #expect(try sampler.i32() == 104) // Vertical, in sixteenths of a pixel.
            #expect(try sampler.i32() == 1160)
            #expect(try sampler.i16() == (mode == .cmyk ? 2 : 0))
            #expect(try sampler.u16() == 1)
            #expect(sampler.remaining == 16)

            var slice = try #require(resource[1050]?.bytes)
            #expect(try slice.u32() == 6)
            for edge in [3, 2, 33, 42] { #expect(try slice.i32() == edge) }
            #expect(try slice.unicode().isEmpty)
            #expect(try slice.u32() == 2)
            try slice.skip(8)
            #expect(try slice.u32() == 2)
            #expect(try slice.unicode() == doc.slices.first?.name)
            #expect(try slice.u32() == 1)
            for edge in [12, 8, 42, 33] { #expect(try slice.i32() == edge) }
        }
    }

    @Test func unicodePathsWithNoLayerRecords() throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 4, height: 3)
            let url = directory.appendingPathComponent("no-layers.psb")
            var doc = Document(size: size)
            doc.layers = []
            doc.setActiveLayer(nil)
            doc.paths = [VectorPath(name: "輪郭")]
            for fill in [RGBA.clear, .white] {
                let preview = PixelBuffer(width: size.width, height: size.height, fill: fill)
                try DocumentIO.writePSD(doc, flattened: preview, to: url)
                let loaded = try DocumentIO.read(from: url)
                #expect(loaded.paths.map(\.name) == ["輪郭"])
                #expect(loaded.activePathID == nil)
                if fill == .clear { #expect(loaded.layers.isEmpty) }
            }
        }
    }

    @Test(arguments: [7, 8])
    func readsDescriptorSlices(version: UInt32) throws {
        let userName = "Résumé 📎"
        let blocks: [PSDDescriptor.Value] = [
            sliceDescriptor(origin: "autoGenerated", name: "skip"),
            sliceDescriptor(origin: "layer", name: "skip"),
            sliceDescriptor(origin: "userGenerated", name: userName),
            sliceDescriptor(origin: "userGenerated", name: "", left: 50)
        ]
        var body = binary(version)
        body.append(PSDDescriptor(type: "null", entries: [("slices", .list(blocks))]).versionedBytes())
        let read = try readPSD(resources: irb(1050, body) + irb(1050, body))
        #expect(read.slices.map(\.name) == [userName, userName])
        #expect(read.slices.map(\.rect) == Array(repeating: IntRect(x: 0, y: 4, width: 12, height: 15), count: 2))
    }

    @Test func readsLegacySlicesAlongsideOtherResources() throws {
        var sliceBlock = binary(UInt32(6))
        for edge: Int32 in [0, 0, 20, 32] { sliceBlock.appendBE(edge) }
        sliceBlock.appendUnicode("Slice group")
        sliceBlock.appendBE(UInt32(4))
        sliceBlock.append(legacySlice(id: 1, origin: 0))
        // Keep both a real trailing descriptor and a subsequent slice whose ID looks like a version marker.
        sliceBlock.append(PSDDescriptor(type: "null", entries: []).versionedBytes())
        sliceBlock.append(legacySlice(id: 12, origin: 1))
        sliceBlock.append(legacySlice(id: 16, origin: 2))
        sliceBlock.append(legacySlice(id: 17, origin: 2, name: "One more\0"))
        sliceBlock.append(PSDDescriptor(type: "null", entries: []).versionedBytes())
        let resources = irb(1050, sliceBlock) + irb(4000, Data([9])) + irb(1038, fixedSampler(version: 1))
        let read = try readPSD(resources: resources)
        #expect(read.slices.map(\.name) == [nil, "One more"])
        #expect(read.slices.map(\.rect) == Array(repeating: IntRect(x: 2, y: 4, width: 8, height: 13), count: 2))
        #expect(read.colorSamplers.map(\.location) == [CGPoint(x: 18.5, y: 5.5)])
    }

    @Test func readsModernAndLegacySamplersWithoutTreatingDisplayInfoAsPoints() throws {
        let legacy = irb(1038, fixedSampler(version: 1))
        let originalV3 = irb(1073, fixedSampler(version: 3))
        #expect(try readPSD(resources: originalV3).colorSamplers.map(\.location) == [CGPoint(x: 18.5, y: 5.5)])
        let modern = binary(UInt32(2), 1, Float(7.25).bitPattern, Float(21.125).bitPattern)
            + binary(UInt16(0), 3)
        // 1077 describes alpha channel display. Even sampler-shaped contents there are ignored.
        let display = irb(1077, modern)
        #expect(try readPSD(resources: display).colorSamplers.isEmpty)
        let nan = binary(UInt32(2), 1, Float.nan.bitPattern, Float(21.125).bitPattern) + binary(UInt16(0), 1)
        #expect(try readPSD(resources: irb(1073, nan)).colorSamplers.isEmpty)
        for payload in [irb(1073, modern) + legacy + display, legacy + display + irb(1073, modern)] {
            #expect(try readPSD(resources: payload).colorSamplers.map(\.location) == [CGPoint(x: 21.125, y: 7.25)])
        }

        var many = binary(UInt32(3), UInt32(12))
        for index in 0..<12 {
            many.append(binary(UInt32(2), Float(5.5).bitPattern, Float(index == 0 ? -1 : Double(index) + 0.5).bitPattern))
            many.append(binary(UInt16(0), 1))
        }
        let limited = try readPSD(resources: irb(1073, many))
        #expect(limited.colorSamplers.map(\.x) == (1...10).map { Double($0) + 0.5 })
    }

    @Test func readsIndependentPathRecordsAndSelection() throws {
        var body = binary(UInt16(6)) + Data(count: 24)
        body.append(binary(UInt16(47)) + Data(count: 24)) // Skip unused standalone records.
        body.append(binary(UInt16(3), 2) + Data(count: 22))
        // Path record order is incoming, anchor, outgoing. Positions are signed normalized y, x.
        body.append(binary(UInt16(5)) + binary(Int32(-0x00400000), 0x00400000, 0x00800000, 0x01000000, 0x01000000, 0x01800000))
        body.append(binary(UInt16(4)) + binary(Int32(0), 0x00100000, 0, 0x00100000, 0, 0x00100000))
        let saved = irb(2000, body, name: Data([0x8e])) // MacRoman é.
        let work = irb(1025, body)
        let selection = PSDDescriptor(type: "null", entries: [
            ("null", .reference([.property(type: "Path", key: "WrPt")]))
        ]).versionedBytes()
        let payload = irb(1088, selection) + irb(2001, body, signature: "MeSa") + saved + work
        let read = try readPSD(resources: payload)
        #expect(read.paths.map(\.name) == ["é"])
        let subpath = try #require(read.paths.first?.subpaths.first)
        #expect(!subpath.isClosed)
        #expect(subpath.anchors.count == 2)
        #expect(subpath.anchors.first == PathAnchor(CGPoint(x: 32, y: 10), in: CGPoint(x: 8, y: -5),
                                                   out: CGPoint(x: 48, y: 20)))
        #expect(subpath.anchors.last?.kind == .smooth)
        #expect(read.activePathID == read.workPath?.id)
    }

    @Test(arguments: [UInt16(1005), 1037, 1041, 1042, 1049])
    func shortFixedResourcePreservesDefaultsAndNextResource(id: UInt16) throws {
        let length = id == 1005 ? 10 : (id == 1041 || id == 1042 ? 0 : 2)
        let resources = irb(id, Data(repeating: 255, count: length)) + irb(1038, fixedSampler(version: 1))
        let document = try readPSD(resources: resources)
        #expect(document.resolution == 72)
        #expect(document.globalLight == GlobalLight())
        #expect(document.colorSamplers.count == 1)
        #expect(document.activeLayer?.raster != nil)
    }

    @Test func missingFinalTagPaddingDoesNotHideTheComposite() throws {
        // Empty layer info and global mask, then an odd-sized block without its alignment bytes.
        let header = binary(UInt32(0), 0) + Data("8BIMtest".utf8) + binary(UInt32(1))
        let document = try readPSD(resources: Data(), layerSection: header + Data([42]))
        #expect(document.activeLayer?.raster != nil)
        // The body itself must still fit inside the layer section.
        #expect(throws: IOError.self) { try readPSD(resources: Data(), layerSection: header) }
    }

    @Test func ignoresDamagedOptionalResourcePayloads() throws {
        let length = binary(UInt16(0), 1) + Data(count: 22)
        let knot = binary(UInt16(2)) + Data(count: 24)
        let sliceBlock = binary(UInt32(6)) + Data(count: 20) + binary(UInt32(1))
            + legacySlice(id: 1, origin: 2, name: "Fuzz α")
        let encoded = [(2000, length + knot), (1025, length + knot),
                       (1050, sliceBlock), (1073, fixedSampler(version: 3))]
        for (id, payload) in encoded {
            let sentinel = id == 1073 ? irb(2001, length + knot, name: Data("Intact".utf8)) : irb(1038, fixedSampler(version: 1))
            for end in 1..<payload.count {
                let read = try readPSD(resources: irb(UInt16(id), Data(payload.prefix(end))) + sentinel)
                if id == 1073 { #expect(read.paths.first?.name == "Intact" && read.colorSamplers.isEmpty) }
                else { #expect(read.colorSamplers.count == 1 && read.paths.isEmpty && read.workPath == nil && read.slices.isEmpty) }
            }
            var state = UInt64(0x4db9a7c3)
            for _ in 0..<100 {
                state = state &* 6_364_136_223_846_793_005 &+ 1
                var altered = payload
                altered[Int((state >> 32) % UInt64(payload.count))] ^= UInt8(truncatingIfNeeded: state >> 24)
                let read = try readPSD(resources: irb(UInt16(id), altered) + sentinel)
                if id == 1073 { #expect(read.paths.first?.name == "Intact") }
                else { #expect(read.colorSamplers.count == 1) }
            }
        }
        // Framing damage is a file-level error: the reader cannot locate the next resource reliably.
        var malformed = irb(1050, Data())
        malformed.replaceSubrange(8..<12, with: binary(UInt32.max))
        #expect(throws: IOError.self) { try readPSD(resources: malformed) }
    }

    @Test func invalidPathFailsBeforeReplacingDestination() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("existing.psd")
            let previous = Data([1, 2, 3])
            try previous.write(to: url)
            let size = IntSize(width: 10, height: 10)
            let preview = PixelBuffer(size: size)
            var doc = Document(size: size)
            for coordinate in [Double.nan, 1280] {
                doc.workPath = VectorPath(name: "Work Path", subpaths: [
                    Subpath(anchors: [PathAnchor(CGPoint(x: coordinate, y: 0))])
                ])
                #expect(throws: IOError.self) { try DocumentIO.writePSD(doc, flattened: preview, to: url) }
                #expect(try Data(contentsOf: url) == previous)
            }
        }
    }

    /// The save question and the writer have to agree on what a PSD can hold, down to the encoder's rounding.
    @Test(arguments: [ColorMode.rgb, .cmyk])
    func pathsBeyondThePSDRangeAreReportedAndRefused(mode: ColorMode) throws {
        // Signed 8.24 fractions of a 12-pixel side reach from -128 up to one step short of 128.
        let step = 12 / 16_777_216.0
        let cases: [(coordinate: Double, fits: Bool)] = [
            (1536, false), (1536 - 0.4 * step, false), (1536 - 0.6 * step, true),
            (-1536, true), (-1536 - 0.4 * step, true), (-1536 - 0.6 * step, false), (1e300, false),
        ]
        let near = CGPoint(x: 5, y: 5)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("existing.psd")
            let previous = Data([1, 2, 3])
            for (coordinate, fits) in cases {
                for vertical in [false, true] {
                    let size = vertical ? IntSize(width: 32, height: 12) : IntSize(width: 12, height: 32)
                    let far = vertical ? CGPoint(x: 5, y: coordinate) : CGPoint(x: coordinate, y: 5)
                    let anchors = [PathAnchor(far), PathAnchor(near, in: far, out: near), PathAnchor(near, in: near, out: far)]
                    for (index, anchor) in anchors.enumerated() {
                        var doc = mode == .cmyk ? Document(size: size, inkFormat: .cmyk8, profile: try .generic())
                            : Document(size: size)
                        let path = VectorPath(name: "Outline", subpaths: [Subpath(anchors: [PathAnchor(near), anchor])])
                        if index == 0 { doc.workPath = path } else { doc.paths = [VectorPath(name: "Near"), path] }
                        try previous.write(to: url)
                        let label = Comment(rawValue: "\(coordinate), vertical: \(vertical), anchor \(index)")
                        #expect(DocumentIO.psdSaveLosses(in: doc).isEmpty == fits, label)
                        let preview = PixelBuffer(size: size)
                        if fits {
                            try DocumentIO.writePSD(doc, flattened: preview, to: url)
                            let read = try DocumentIO.read(from: url)
                            expectPath(try #require(index == 0 ? read.workPath : read.paths.last),
                                       index == 0 ? VectorPath(name: "Work Path", subpaths: path.subpaths) : path, size: size)
                        } else {
                            let error = #expect(throws: IOError.self, label) {
                                try DocumentIO.writePSD(doc, flattened: preview, to: url)
                            }
                            #expect(error?.description.contains("“Outline”") == true, label)
                            #expect(try Data(contentsOf: url) == previous, label)
                        }
                    }
                }
            }
        }
    }

    /// A Bitmap file holds one image, and still carries the document's paths.
    @Test func bitmapReportsPathsBeyondThePSDRange() {
        var doc = Document(size: IntSize(width: 12, height: 32), layers: [.pixels("Background")])
        doc.colorMode = .bitmap
        doc.paths = [VectorPath(name: "", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 1536, y: 10))])])]
        #expect(DocumentIO.psdSaveLosses(in: doc).count == 1)
        doc.layers.append(.pixels("Second"))
        #expect(DocumentIO.psdSaveLosses(in: doc).count == 2)
    }

    /// Leaving out a damaged path is not a choice to offer. The writer refuses it by name.
    @Test func pathsWithoutAPositionAreRefusedRatherThanReported() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("damaged.psd")
            for value in [Double.nan, .infinity, -.infinity] {
                var doc = Document(size: IntSize(width: 12, height: 32))
                doc.paths = [VectorPath(name: "Outline", subpaths: [
                    Subpath(anchors: [PathAnchor(CGPoint(x: 1536, y: 10)), PathAnchor(CGPoint(x: 5, y: value))])
                ])]
                #expect(DocumentIO.psdSaveLosses(in: doc).isEmpty)
                let error = #expect(throws: IOError.self) {
                    try DocumentIO.writePSD(doc, flattened: PixelBuffer(size: doc.size), to: url)
                }
                #expect(error?.description.contains("“Outline”") == true)
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    private func expectPath(_ actual: VectorPath, _ expected: VectorPath, size: IntSize) {
        #expect(actual.name == expected.name)
        #expect(actual.subpaths.count == expected.subpaths.count)
        for (actualSubpath, expectedSubpath) in zip(actual.subpaths, expected.subpaths) {
            #expect(actualSubpath.isClosed == expectedSubpath.isClosed)
            #expect(actualSubpath.anchors.count == expectedSubpath.anchors.count)
            for (actualAnchor, expectedAnchor) in zip(actualSubpath.anchors, expectedSubpath.anchors) {
                #expect(actualAnchor.kind == expectedAnchor.kind)
                let actualPoints = [actualAnchor.inHandle, actualAnchor.point, actualAnchor.outHandle]
                let expectedPoints = [expectedAnchor.inHandle, expectedAnchor.point, expectedAnchor.outHandle]
                for (point, target) in zip(actualPoints, expectedPoints) {
                    #expect(abs(point.x - target.x) <= Double(size.width) / (2 * 16_777_216))
                    #expect(abs(point.y - target.y) <= Double(size.height) / (2 * 16_777_216))
                }
            }
        }
    }

    private func sliceDescriptor(origin: String, name: String, left: Double = -2) -> PSDDescriptor.Value {
        let bounds = PSDDescriptor(type: "Rct1", entries: [
            ("Left", .number(left)), ("Top ", .number(4)), ("Rght", .number(12)), ("Btom", .number(19))
        ])
        return .object(PSDDescriptor(type: "slice", entries: [
            ("origin", .enumeration("ESliceOrigin", origin)), ("bounds", .object(bounds)), ("Nm  ", .text(name))
        ]))
    }

    private func legacySlice(id: UInt32, origin: UInt32, name: String = "") -> Data {
        var record = binary(id, UInt32(0), origin)
        if origin == 1 { record.appendBE(UInt32(25)) }
        record.appendUnicode(name)
        record.append(binary(UInt32(1), 2, 4, 10, 17))
        record.append(Data(count: 33))
        return record
    }

    private func fixedSampler(version: UInt32) -> Data {
        var body = binary(version, UInt32(1))
        if version == 3 { body.appendBE(UInt32(1)) }
        body.append(binary(Int32(88), 296))
        body.appendBE(UInt16(0))
        return body
    }

    private func resources(at url: URL) throws -> [Int: (name: Data, bytes: ByteReader)] {
        var file = ByteReader(try Data(contentsOf: url))
        try file.skip(26)
        try file.skip(file.u32())
        var resources = try file.section(file.u32())
        var fields: [Int: (Data, ByteReader)] = [:]
        while resources.remaining > 0 {
            #expect(try resources.tag() == "8BIM")
            let id = try resources.u16()
            let count = Int(try resources.u8())
            let name = try resources.bytes(count)
            try resources.skip((count + 1) % 2)
            let length = try resources.u32()
            fields[id] = (name, try resources.section(length))
            try resources.skip(length % 2)
        }
        return fields
    }

    private func readPSD(resources: Data, layerSection: Data = Data()) throws -> Document {
        var file = Data("8BPS".utf8) + binary(UInt16(1)) + Data(count: 6)
        file.append(binary(UInt16(3)))
        file.append(binary(UInt32(20), 32))
        file.append(binary(UInt16(8), 3))
        file.appendBE(UInt32(0))
        try file.appendSized(resources)
        try file.appendSized(layerSection)
        file.appendBE(UInt16(0)) // Uncompressed RGB composite.
        file.append(Data(count: 20 * 32 * 3))
        return try PSDReader.read(file)
    }

    private func irb(_ id: UInt16, _ body: Data, name: Data = Data(), signature: String = "8BIM") -> Data {
        var resource = Data(signature.utf8) + binary(id) + Data([UInt8(name.count)]) + name
        if name.count % 2 == 0 { resource.append(0) }
        resource.appendBE(UInt32(body.count))
        resource.append(body)
        if body.count % 2 != 0 { resource.append(0) }
        return resource
    }

    private func binary<T: FixedWidthInteger>(_ fields: T...) -> Data {
        var data = Data()
        for field in fields { data.appendBE(field) }
        return data
    }
}
