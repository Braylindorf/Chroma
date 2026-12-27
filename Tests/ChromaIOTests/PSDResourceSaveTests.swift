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
