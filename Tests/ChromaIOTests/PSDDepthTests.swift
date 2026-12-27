import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDDepthTests {
    func read(_ data: Data, profile: WorkingColorProfile = .sRGB) throws -> (document: Document, canSaveInPlace: Bool) {
        try PSDReader.readForEditing(data, labProfile: { _ in profile }, labConversion: .init())
    }

    func file(depth: Int, mode: Int, planes: [Data], modeData: Data = Data(),
              resources: Data = Data(), section: Data = Data()) throws -> Data {
        var data = Data("8BPS".utf8)
        data.appendBE(UInt16(1))
        data.append(Data(count: 6))
        data.appendBE(UInt16(planes.count))
        data.appendBE(UInt32(1))
        data.appendBE(UInt32(planes[0].count * 8 / depth))
        data.appendBE(UInt16(depth))
        data.appendBE(UInt16(mode))
        for block in [modeData, resources, section] { try data.appendSized(block) }
        data.appendBE(UInt16(0))
        for plane in planes { data.append(plane) }
        return data
    }

    func save(_ document: Document, ext: String = "psd") throws -> Data {
        var result = Data()
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("copy.\(ext)")
            let image = PixelBuffer(width: document.size.width, height: document.size.height, fill: .white)
            try DocumentIO.writePSD(document, flattened: image, to: url)
            result = try Data(contentsOf: url)
        }
        return result
    }

    @Test(arguments: [1, 3], [8, 16, 32])
    func hdrModeData(mode: Int, depth: Int) throws {
        let original = try file(depth: depth, mode: mode, planes: Array(repeating: Data(count: depth / 8), count: mode))
        let input = try read(original)
        #expect(input.canSaveInPlace)
        for ext in ["psd", "psb"] {
            for empty in [false, true] {
                var document = input.document
                if empty { document.layers = [] }
                var bytes = ByteReader(try save(document, ext: ext))
                try bytes.skip(26)
                var modeData = try bytes.section(bytes.u32())
                if depth != 32 {
                    #expect(modeData.remaining == 0)
                    continue
                }
                try #require(modeData.remaining == (ext == "psb" ? 112 : 74))
                #expect(try modeData.tag() == "hdrt")
                #expect(try modeData.u32() == 3)
                #expect(try modeData.number(UInt32.self) == Float(0.5).bitPattern)
                #expect(try modeData.u32() == 2)
                #expect(try modeData.unicode() == "Default\0")
                for word in [2, 2, 0, 0, 255, 255, 257] { #expect(try modeData.u16() == word) }
                for value: UInt32 in [0, 0, Float(16).bitPattern, 1, 0, Float(1).bitPattern] {
                    #expect(try modeData.number(UInt32.self) == value)
                }
                if ext == "psb" {
                    #expect(try modeData.tag() == "hdra")
                    #expect(try modeData.u32() == 6)
                    for value: Float in [0, 0, 0, 0, 0, 1, 0] {
                        #expect(try modeData.number(UInt32.self) == value.bitPattern)
                    }
                    #expect(try modeData.u16() == 0)
                }
                #expect(modeData.remaining == 0)
                #expect(try read(bytes.data).canSaveInPlace == (ext == "psd"))
            }
        }
    }

    @Test func customToningProtectsTheSource() throws {
        var defaults = Data("hdrt".utf8)
        for value: UInt32 in [3, Float(0.23).bitPattern, 2] { defaults.appendBE(value) }
        defaults.appendUnicode("Default\0")
        for value: UInt16 in [2, 2, 0, 0, 255, 255, 257] { defaults.appendBE(value) }
        for value: UInt32 in [0, 0, Float(16).bitPattern, 1, 0, Float(1).bitPattern] { defaults.appendBE(value) }
        defaults.appendTag("hdra")
        defaults.appendBE(UInt32(6))
        for value: Float in [0, 20, 30, 0, 0, 1, 0] { defaults.appendBE(value.bitPattern) }
        defaults.appendBE(UInt16(0))
        func accepts(_ bytes: Data) throws -> Bool {
            try read(file(depth: 32, mode: 1, planes: [Data(count: 4)], modeData: bytes)).canSaveInPlace
        }
        #expect(defaults.count == 112)
        #expect(try accepts(defaults))
        for index in [8, 42, 66, 70, 82, 94, 102] {
            var custom = defaults
            custom[index] ^= 1
            #expect(try !accepts(custom))
        }
        #expect(try !accepts(defaults.dropLast()))
    }
}
