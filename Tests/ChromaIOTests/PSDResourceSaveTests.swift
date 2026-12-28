import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDResourceSaveTests {
    @Test(arguments: [false, true])
    func documentNotes(large: Bool) throws {
        func notes(_ texts: [String]) throws -> Data {
            var result = words(0x00020001, UInt32(texts.count))
            for text in texts {
                var content = Data([0xfe, 0xff])
                for unit in text.utf16 { content.appendBE(unit) }
                var record = Data("txtA".utf8) + Data([1, 28, 0, 1]) + Data(count: 48)
                record.appendBE(UInt32(12 + content.count))
                record.appendTag("txtC")
                try record.appendSized(content)
                result.appendBE(UInt32(record.count + 4))
                result.append(record)
            }
            return result
        }
        let empty = try notes([])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent(large ? "notes.psb" : "notes.psd")
            for block in [empty, try notes(["訂正 🖊"]), try notes(["First", "次"]), Data(), empty.dropLast(),
                          words(0x00030001, 0), empty + Data([1])] {
                var section = Data(count: large ? 12 : 8)
                section.appendTag("8BIMAnno")
                try section.appendSized(block)
                let bytes = try file(section: section, large: large)
                try bytes.write(to: url)
                let input = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
                #expect(input.canSaveInPlace == (block == empty))
                #expect(input.document.layers.count == 1)
                #expect(try Data(contentsOf: url) == bytes)
            }
        }
    }

    @Test func layerLinksIncludeDividerSlots() throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("links.psd")
            let image = PixelBuffer(width: 4, height: 4, fill: .white)
            let group = Layer.group("Group", children: [.pixels("A", buffer: image), .pixels("B", buffer: image)])
            let document = Document(size: image.size, layers: [group, .pixels("C", buffer: image)])
            try DocumentIO.writePSD(document, flattened: image, to: url)
            let original = try Data(contentsOf: url)
            let unlinked = resource(1026, Data(count: 10))
            let links = resource(1026, Data([0, 2, 0, 0, 0, 2, 0, 1, 0, 1]))
            for flags in [Data(), resource(1072, Data(repeating: 1, count: 5)), resource(1072, Data(count: 5))] {
                #expect(try read(flags + unlinked, in: original).canSaveInPlace)
                #expect(try !read(flags + links, in: original).canSaveInPlace)
            }
            #expect(try !read(resource(1026, Data(count: 9)), in: original).canSaveInPlace)
            #expect(try !read(unlinked + resource(1072, Data([1, 1, 1, 1, 2])), in: original).canSaveInPlace)
            #expect(try !read(resource(1026, Data([0, 0, 0, 0, 0, 0, 0, 0, 1, 0])), in: original).canSaveInPlace)
        }
    }

    private func resource(_ id: UInt16, _ body: Data, name: String = "") -> Data {
        var result = Data("8BIM".utf8)
        result.appendBE(id)
        result.append(UInt8(name.utf8.count))
        result.append(contentsOf: name.utf8)
        if name.utf8.count.isMultiple(of: 2) { result.append(0) }
        result.appendBE(UInt32(body.count))
        result.append(body)
        if !body.count.isMultiple(of: 2) { result.append(0) }
        return result
    }

    private func read(_ resources: Data, in original: Data? = nil) throws -> (document: Document, canSaveInPlace: Bool) {
        var bytes = try original ?? file()
        var header = ByteReader(bytes)
        try header.skip(26)
        try header.skip(header.u32())
        let start = header.offset
        let length = try header.u32()
        bytes.replaceSubrange(start..<header.offset, with: words(UInt32(length + resources.count)) + resources)
        return try PSDReader.readForEditing(bytes, labProfile: { _ in .sRGB }, labConversion: .init())
    }

    @Test(arguments: [UInt32(6), 7, 8])
    func sliceWebFields(version: UInt32) throws {
        let keys = ["url", "null", "Msge", "altTag", "cellText"]
        let bounds = PSDDescriptor(type: "Rct1", entries: [
            ("Left", .number(1)), ("Top ", .number(0)), ("Rght", .number(3)), ("Btom", .number(4))
        ])
        func payload(user: Bool, field: String?) -> Data {
            let name = user ? "Banner" : ""
            var data = words(version)
            if version == 6 {
                data.append(words(0, 0, 4, 4, 0, 1, 1, 0, user ? 2 : 0))
                data.appendUnicode(name)
                data.append(words(1, 1, 0, 3, 4))
                for key in keys {
                    if key == "cellText" { data.append(1) }
                    data.appendUnicode(field == key ? "訪問 🌍" : "\0")
                }
                data.append(words(0, 0, 0))
            } else {
                var fields: [(String, PSDDescriptor.Value)] = [
                    ("origin", .enumeration("ESliceOrigin", user ? "userGenerated" : "autoGenerated")),
                    ("Nm  ", .text(name)), ("bounds", .object(bounds))
                ]
                for key in keys { fields.append((key, .text(field == key ? "訪問 🌍" : ""))) }
                let slice = PSDDescriptor(type: "slice", entries: fields)
                data.append(PSDDescriptor(type: "null", entries: [("slices", .list([.object(slice)]))]).versionedBytes())
            }
            return data
        }
        for user in [true, false] {
            let plain = payload(user: user, field: nil)
            #expect(try read(resource(1050, plain)).canSaveInPlace)
            #expect(try !read(resource(1050, plain.dropLast())).canSaveInPlace)
            for key in keys {
                let input = try read(resource(1050, payload(user: user, field: key)))
                #expect(!input.canSaveInPlace, "lost \(key)")
                #expect(input.document.slices.map(\.name) == (user ? ["Banner"] : []))
                #expect(input.document.slices.map(\.rect) == (user ? [IntRect(x: 1, y: 0, width: 2, height: 4)] : []))
            }
        }
    }

    @Test func automaticSliceTrailerPadding() throws {
        let entry = PSDDescriptor(type: "slice", entries: [("origin", .enumeration("ESliceOrigin", "autoGenerated"))])
        let trailer = PSDDescriptor(type: "null", entries: [("slices", .list([.object(entry)]))]).versionedBytes()
        let legacy = words(6, 0, 0, 4, 4, 0, 1, 1, 0, 0, 0, 1, 0, 0, 4, 4) + Data(count: 33)
        for record in [legacy + trailer, words(7) + trailer, words(8) + trailer] {
            #expect(try read(resource(1050, record)).canSaveInPlace)
            #expect(try read(resource(1050, record + Data([0]))).canSaveInPlace)
            #expect(try !read(resource(1050, record + Data([1]))).canSaveInPlace)
            #expect(try !read(resource(1050, record + Data(count: 4))).canSaveInPlace)
        }
    }

    @Test func sliceTrailerAndURLList() throws {
        let slice = Slice(rect: IntRect(x: 0, y: 0, width: 3, height: 4), name: "Link")
        let plain = try PSDAnnotationResources.writeSlices([slice], canvas: slice.rect)
        let entry = PSDDescriptor(type: "slice", entries: [("url", .text("example.org"))])
        let trailer = PSDDescriptor(type: "null", entries: [("slices", .list([.object(entry)]))]).versionedBytes()
        for suffix in [trailer, trailer.dropLast()] {
            let input = try read(resource(1050, plain + suffix))
            #expect(!input.canSaveInPlace)
            #expect(input.document.slices.first?.name == "Link")
        }
        #expect(try read(resource(1054, words(0))).canSaveInPlace)
        var urls = words(1, 0, 1)
        urls.appendUnicode("example.org")
        #expect(try !read(resource(1054, urls)).canSaveInPlace)
        #expect(try !read(resource(1054, Data())).canSaveInPlace)
    }

    @Test func inactiveTimelineAndTracks() throws {
        let duration = PSDDescriptor(type: "null", entries: [("numerator", .number(6000)), ("denominator", .number(600))])
        let inactive: [(String, PSDDescriptor.Value)] = [
            ("Vrsn", .number(1)), ("frameRate", .number(30)), ("duration", .object(duration)),
            ("globalTrackList", .list([])), ("hasMotion", .boolean(false))
        ]
        func timeline(_ fields: [(String, PSDDescriptor.Value)]) -> Data {
            resource(1075, PSDDescriptor(type: "null", entries: fields).versionedBytes())
        }
        #expect(try read(timeline([]) + timeline(inactive)).canSaveInPlace)
        let track = PSDDescriptor.Value.object(PSDDescriptor(type: "animationTrack", entries: []))
        let audio = PSDDescriptor(type: "null", entries: [("audioClipGroupList", .list([track]))])
        let changes: [(String, PSDDescriptor.Value)] = [
            ("enab", .boolean(true)), ("hasMotion", .boolean(true)), ("globalTrackList", .list([track])),
            ("audioClipGroupList", .object(audio)), ("globalTrackList", .number(0)), ("other", .text("track"))
        ]
        for change in changes {
            let fields = inactive.filter { $0.0 != change.0 } + [change]
            #expect(try !read(timeline(fields) + timeline(inactive)).canSaveInPlace, "\(change.0)")
        }
        #expect(try !read(resource(1075, words(16))).canSaveInPlace)
    }

    @Test func plugInSettingsAndAnimation() throws {
        func frames(_ ids: [Double], light: Double? = nil, delay: Double = 1000, loops: Double = 0) -> Data {
            let frames = ids.map { id in
                var fields: [(String, PSDDescriptor.Value)] = [("FrID", .number(id))]
                if let light { fields += [("FrDl", .number(delay)), ("FrGA", .double(light)), ("FrGL", .double(40))] }
                return PSDDescriptor.Value.object(.init(type: "null", entries: fields))
            }
            let state = PSDDescriptor(type: "null", entries: [
                ("FsID", .number(0)), ("AFrm", .number(0)), ("FsFr", .list(ids.map { .number($0) })), ("LCnt", .number(loops))
            ])
            var desc = PSDDescriptor(type: "null", entries: [
                ("AFSt", .number(0)), ("FrIn", .list(frames)), ("FSts", .list([.object(state)]))
            ]).versionedBytes()
            while !desc.count.isMultiple(of: 4) { desc.append(0) }
            let chunk = Data("8BIMAnDs".utf8) + words(UInt32(desc.count)) + desc + Data("8BIMRoll".utf8) + words(8, 0, 0)
            return Data("maniIRFR".utf8) + words(UInt32(chunk.count)) + chunk
        }
        let output = PSDDescriptor(type: "null", entries: [("Version", .number(0))])
        let settings = resource(4000, Data("mset".utf8) + output.versionedBytes())
            + resource(4002, Data("ms4w".utf8) + words(2))
        let target = PSDDescriptor(type: "TargetSettings", entries: []).versionedBytes()
        let options = Data("mopt".utf8) + words(3, 1) + Data(count: 1138) + words(UInt32(target.count)) + target
        #expect(try read(resource(4000, options)).canSaveInPlace)
        #expect(try !read(resource(4000, options.dropLast())).canSaveInPlace)
        for count: UInt32 in [0, 2, 7] {
            var body = Data("mopt".utf8) + words(3, count)
            for _ in 0..<count { body.append(options.dropFirst(12)) }
            #expect(try read(resource(4000, body)).canSaveInPlace)
            #expect(try !read(resource(4000, body.dropLast())).canSaveInPlace)
            #expect(try !read(resource(4000, body + Data([0]))).canSaveInPlace)
        }
        let web = Data("ms4w".utf8) + words(.max)
        #expect(try read(resource(4000, web)).canSaveInPlace)
        #expect(try !read(resource(4000, web.dropLast())).canSaveInPlace)
        let info = Data("mfri".utf8) + words(2, 16, 1, 0, 1, 0)
        #expect(try read(settings + resource(4003, frames([9])) + resource(4004, info)).canSaveInPlace)
        let lighting = resource(1037, words(90)) + resource(1049, words(40))
        #expect(try read(resource(4000, frames([9], light: 90)) + lighting).canSaveInPlace)
        #expect(try !read(lighting + resource(4000, frames([9], light: 30))).canSaveInPlace)
        for (delay, loops) in [(0.0, 1.0), (500, 3), (1000, 7), (-1, 0), (500, -1)] {
            let still = frames([9], light: 90, delay: delay, loops: loops)
            #expect(try read(lighting + resource(4000, still)).canSaveInPlace == (delay >= 0 && loops >= 0))
        }
        for block in [frames([9, 15]), frames([9]).dropLast(), Data("mfri".utf8) + words(2, 16, 2, 0, 1, 0),
                      Data("mset".utf8), Data("mopt".utf8), Data("other".utf8), Data()] {
            #expect(try !read(resource(4999, block) + settings).canSaveInPlace)
        }
    }

    @Test func clippingPathIsSeparateFromActivePath() throws {
        let points = [CGPoint.zero, CGPoint(x: 3, y: 0), CGPoint(x: 3, y: 1), CGPoint(x: 0, y: 1)]
        let path = VectorPath(name: "Cut", subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
        let saved = resource(2000, try PSDPathResources.write(path, size: .init(width: 4, height: 4)), name: path.name)
        #expect(try read(saved).canSaveInPlace)
        let assignment = Data([3, 67, 117, 116, 0, 0, 0, 0, 0, 8])
        let input = try read(saved + resource(2999, assignment))
        #expect(!input.canSaveInPlace)
        #expect(input.document.paths.first?.name == "Cut")
        #expect(input.document.activePathID == nil)
        #expect(try !read(resource(2999, Data([3, 67]))).canSaveInPlace)
        #expect(try read(resource(2999, Data([0]))).canSaveInPlace)
    }

    @Test func protectSourceSettingsAndPreviews() throws {
        for id: UInt16 in [1001, 1009, 1011, 1012, 1013, 1014, 1015, 1016, 1017, 1019, 1024, 1033, 1036,
                           1043, 1062, 1069, 1071, 1082, 1083, 1084, 1085, 10000] {
            #expect(try !read(resource(id, words(1))).canSaveInPlace)
        }
    }

    @Test func unrepresentedDocumentData() throws {
        let empty = PSDDescriptor(type: "null", entries: []).versionedBytes()
        let iptc = Data([0x1c, 2, 0, 0, 2, 0, 2])
        #expect(try read(resource(1028, iptc)).canSaveInPlace)
        for block in [resource(1028, iptc + Data([0x1c, 2, 5, 0, 1, 65])), resource(1034, Data([1])),
                      resource(1035, Data("example.org".utf8)), resource(1058, Data([1])), resource(1080, words(16)),
                      resource(7000, Data([1])), resource(3999, words(42))] {
            #expect(try !read(block).canSaveInPlace)
        }
        func global(_ key: String, _ body: Data) throws -> Bool {
            var section = words(0, 0)
            try PSDStructure.appendTaggedBlock(key, body, to: &section, alignment: 4)
            return try read(Data(), in: file(section: section)).canSaveInPlace
        }
        #expect(try global("cinf", empty))
        let idle = PSDDescriptor(type: "timelapseData", entries: [
            ("timelapseRecordingState", .number(0)), ("timelapseSegments", .list([]))
        ])
        #expect(try global("TlpD", idle.versionedBytes()))
        let recording = PSDDescriptor(type: idle.type, entries: [("timelapseSegments", .list([.number(1)]))])
        #expect(try !global("TlpD", recording.versionedBytes()))
        #expect(try !global("zzzz", words(42)))
    }

    @Test func matchingGuideLists() throws {
        let guide = resource(1032, words(1, 576, 576, 1, 32) + Data([0]))
        let colored = resource(1092, words(2, 576, 576, 1, 32) + Data([0, 0, 74, 255, 255]))
        #expect(try read(colored + guide).canSaveInPlace)
        #expect(try !read(colored).canSaveInPlace)
    }

    @Test func protectedInEveryLayeredMode() throws {
        for (mode, channels, depths) in [(3, 3, [8, 16, 32]), (1, 1, [8, 16, 32]), (9, 3, [8, 16]), (4, 4, [8, 16])] {
            for depth in depths {
                var bytes = Data("8BPS".utf8)
                bytes.appendBE(UInt16(1))
                bytes.append(Data(count: 6))
                bytes.appendBE(UInt16(channels))
                bytes.append(words(4, 4, UInt32(depth << 16 | mode), 0, 0, 0))
                bytes.append(Data(count: 2 + 16 * channels * (depth / 8)))
                if mode == 9 {
                    // Keep the control in gamut. Neutral Lab has a and b centered at 128.
                    for i in 1...32 { bytes[bytes.count - i * (depth / 8)] = 128 }
                }
                #expect(try read(resource(1026, words(0)), in: bytes).canSaveInPlace)
                #expect(try !read(resource(4000, Data("data".utf8)), in: bytes).canSaveInPlace)
            }
        }
    }

    @Test func standaloneMetadataIsProtectedEvenWithXMP() throws {
        let packet = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:tiff="http://ns.adobe.com/tiff/1.0/">
            <tiff:Make>Camera</tiff:Make></rdf:Description></rdf:RDF></x:xmpmeta>
            """.utf8)
        let xmp = resource(1060, packet)
        #expect(try read(xmp).canSaveInPlace)
        let other = resource(1060, Data(String(decoding: packet, as: UTF8.self).replacingOccurrences(of: "Camera", with: "Other").utf8))
        #expect(try !read(xmp + other).canSaveInPlace)
        // A big-endian TIFF with a single camera make field.
        let exif = Data([77, 77, 0, 42]) + words(8) + Data([0, 1, 1, 15, 0, 2]) + words(7, 26, 0) + Data("Other!\0".utf8)
        for copy in [resource(1028, Data([0x1c, 2, 5, 0, 1, 65])), resource(1034, Data([1])),
                     resource(1035, Data("example.org".utf8)), resource(1058, exif), resource(1059, exif)] {
            #expect(try !read(copy).canSaveInPlace)
            for pair in [copy + xmp, xmp + copy] {
                let input = try read(pair)
                #expect(!input.canSaveInPlace)
                #expect(input.document.photoMetadata?.xmpPacket.range(of: Data("Camera".utf8)) != nil)
            }
        }
        for bad in [Data("invalid".utf8), packet + Data(count: PhotoMetadata.maximumByteCount)] {
            let broken = resource(1060, bad)
            #expect(try !read(broken).canSaveInPlace)
            for pair in [broken + xmp, xmp + broken] {
                let input = try read(pair)
                #expect(!input.canSaveInPlace)
                #expect(input.document.photoMetadata != nil)
            }
        }
    }

    @Test func unreadableResourcesProtectOriginal() throws {
        for id: UInt16 in [1025, 1032, 1038, 1073, 2000] {
            #expect(try !read(resource(id, words(1))).canSaveInPlace, "truncated \(id)")
        }
        #expect(try !read(resource(1032, words(1, 576, 576, 1, 32) + Data([2]))).canSaveInPlace)
        let first = resource(2000, Data(), name: "First")
        let second = resource(2000, Data(), name: "Second")
        #expect(try read(first).canSaveInPlace)
        let duplicate = try read(first + second)
        #expect(!duplicate.canSaveInPlace)
        #expect(duplicate.document.paths.map(\.name) == ["First"])
        let work = resource(1025, Data())
        let broken = resource(1025, words(1))
        for pair in [work + broken, broken + work] {
            let input = try read(pair)
            #expect(!input.canSaveInPlace)
            #expect(input.document.workPath != nil)
        }
    }

    @Test func legacyXMPIdentifiers() throws {
        func packet(_ content: String, attributes: String = "") -> Data {
            Data("""
                <x:xapmeta xmlns:x='adobe:ns:meta/' x:xaptk='2.8'>
                <rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'>
                <rdf:Description about='uuid:1' xmlns:mm='http://ns.adobe.com/xap/1.0/mm/' \(attributes)>
                \(content)</rdf:Description></rdf:RDF></x:xapmeta>
                """.utf8)
        }
        let id = "<mm:DocumentID>doc:1</mm:DocumentID>"
        for data in [packet(id), packet(id + "<mm:InstanceID>2</mm:InstanceID>", attributes: "mm:VersionID='3'")] {
            let input = try read(resource(1060, data))
            #expect(input.document.photoMetadata == nil)
            #expect(input.canSaveInPlace)
        }
        for data in [packet(id + "<mm:History>edit</mm:History>"), packet(id, attributes: "mm:Other='a'"),
                     packet("<other:DocumentID xmlns:other='urn:other'>title</other:DocumentID>"),
                     packet(id).dropLast(), packet(id) + Data(repeating: 32, count: PhotoMetadata.maximumByteCount)] {
            #expect(try !read(resource(1060, data)).canSaveInPlace)
        }
    }

    @Test func importedResourceLimits() throws {
        func guide(_ x: UInt32) -> Data { resource(1032, words(1, 576, 576, 1, x * 32) + Data([0])) }
        #expect(try read(guide(1) + guide(1)).canSaveInPlace)
        let conflict = try read(guide(1) + guide(2))
        #expect(!conflict.canSaveInPlace)
        #expect(conflict.document.guides.map(\.position) == [2])
        let damaged = try read(resource(2000, Data(count: 25)) + guide(2))
        #expect(!damaged.canSaveInPlace)
        #expect(damaged.document.paths.isEmpty && damaged.document.guides.count == 1)
        for id: UInt16 in [1038, 1073] {
            for count in [ColorSampler.limit, ColorSampler.limit + 1] {
                var points = words(1, UInt32(count))
                for i in 0..<count { points.append(words(8, UInt32(i)) + Data(count: 2)) }
                let input = try read(resource(id, points))
                #expect(input.canSaveInPlace == (count == ColorSampler.limit))
                #expect(input.document.colorSamplers.count == ColorSampler.limit)
            }
        }
    }

    @Test func standardResourceDefaults() throws {
        let empty = PSDDescriptor(type: "null", entries: []).versionedBytes()
        let populated = PSDDescriptor(type: "null", entries: [("amount", .number(2))]).versionedBytes()
        for id: UInt16 in [1000, 1002, 1003, 1010, 1020, 1021, 1022, 1023, 1027, 1029,
                           1030, 1052, 1086, 1087, 7002, 7003, 7004, 7005, 7006] {
            #expect(try read(resource(id, words(1))).canSaveInPlace, "setting \(id)")
        }
        for (id, blank, content): (UInt16, Data, Data) in [
            (1008, Data([0]), Data([1, 65])), (1040, Data([0]), Data([1])),
            (1051, words(0), words(1) + Data([0, 65])), (1070, empty, populated), (1074, empty, populated)
        ] {
            #expect(try read(resource(id, blank)).canSaveInPlace, "empty \(id)")
            #expect(try !read(resource(id, content)).canSaveInPlace)
            #expect(try !read(resource(id, Data())).canSaveInPlace)
        }
        for id: UInt16 in [1018, 1079, 1081, 7000, 7001, 8000] {
            #expect(try !read(resource(id, words(1))).canSaveInPlace)
        }
        for (key, blank, content) in [("anFX", empty, populated), ("PxSc", empty, populated),
                                      ("PxSD", words(0, 0), words(0, 4, 42)), ("sn2P", words(0), words(1))] {
            for body in [blank, content] {
                var section = words(0, 0)
                try PSDStructure.appendTaggedBlock(key, body, to: &section, alignment: 4)
                #expect(try read(Data(), in: file(section: section)).canSaveInPlace == (body == blank))
            }
        }
    }

    private func words(_ fields: UInt32...) -> Data {
        var data = Data()
        for field in fields { data.appendBE(field) }
        return data
    }

    private func file(section: Data = Data(), large: Bool = false) throws -> Data {
        var bytes = Data("8BPS".utf8)
        bytes.appendBE(UInt16(large ? 2 : 1))
        bytes.append(Data(count: 6))
        bytes.appendBE(UInt16(3))
        bytes.append(words(4, 4, 0x00080003, 0))
        bytes.appendBE(UInt32(0))
        if large { bytes.appendBE(UInt32(0)) }
        try bytes.appendSized(section)
        bytes.append(Data(count: 2 + 4 * 4 * 3))
        return bytes
    }
}
