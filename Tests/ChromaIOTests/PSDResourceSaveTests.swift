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
                #expect(input.canSaveInPlace == (!large && block == empty))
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

    private func words(_ fields: UInt32...) -> Data {
        var data = Data()
        for field in fields { data.appendBE(field) }
        return data
    }

    private func file(resources: Data = Data(), section: Data = Data(), large: Bool = false) throws -> Data {
        var bytes = Data("8BPS".utf8)
        bytes.appendBE(UInt16(large ? 2 : 1))
        bytes.append(Data(count: 6))
        bytes.appendBE(UInt16(3))
        bytes.append(words(4, 4, 0x00080003, 0))
        try bytes.appendSized(resources)
        if large { bytes.appendBE(UInt32(0)) }
        try bytes.appendSized(section)
        bytes.append(Data(count: 2 + 4 * 4 * 3))
        return bytes
    }
}
