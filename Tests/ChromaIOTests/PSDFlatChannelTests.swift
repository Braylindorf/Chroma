import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

extension PSDDepthTests {
    func resource(_ id: UInt16, _ body: Data) throws -> Data {
        var bytes = Data("8BIM".utf8)
        bytes.appendBE(id)
        bytes.appendBE(UInt16(0))
        try bytes.appendSized(body)
        if !body.count.isMultiple(of: 2) { bytes.append(0) }
        return bytes
    }

    @Test(arguments: [8, 16, 32], [1, 3, 9])
    func savedChannelsAreNotOpacity(depth: Int, mode: Int) throws {
        if mode == 9 && depth == 32 { return }
        let sample = Data(count: depth / 8)
        var planes = Array(repeating: sample, count: mode == 1 ? 1 : 3)
        if mode == 9 {
            planes[1][0] = 128
            planes[2][0] = 128
        }
        planes.append(sample)
        func check(_ resources: Data, marker: Bool = false, alpha: Float) throws {
            var section = Data()
            if marker {
                section = Data(count: 8)
                section.appendTag("8BIM" + PSDStructure.transparencyKey(depth: depth))
                section.appendBE(UInt32(0))
            }
            let result = try read(file(depth: depth, mode: mode, planes: planes, resources: resources, section: section))
            #expect(result.document.layers.first?.raster?.pixel(atDocument: .zero).w == alpha)
            #expect(result.canSaveInPlace == marker)
        }
        var name = Data()
        name.appendUnicode("Spot\0")
        var display = Data()
        display.appendBE(UInt32(1))
        display.append(Data(count: 13))
        let opacity = try resource(1053, Data([0, 0, 0, 0, 0, 0, 0, 5]))
        let selection = try resource(1053, Data([0, 0, 0, 4, 0, 0, 0, 0]))
        let reserved = try resource(1006, Data("\u{c}Transparency".utf8))
        var localized = Data()
        localized.appendUnicode("透明部分\0")
        for entry in [try resource(1006, Data("\u{4}Spot".utf8)), try resource(1045, name), try resource(1045, localized)] {
            try check(entry, alpha: 1)
            try check(entry, marker: true, alpha: 0)
            try check(entry + opacity, alpha: 0)
            try check(opacity + entry, alpha: 0)
        }
        for entry in [Data(), reserved, try resource(1007, Data(count: 14)), try resource(1077, display)] {
            try check(entry, alpha: 0)
            try check(entry + selection, alpha: 1)
            try check(selection + entry, alpha: 1)
            try check(selection + entry, marker: true, alpha: 0)
        }
        for body in [Data(), Data([0, 0, 1])] {
            let short = try resource(1053, body)
            try check(short, alpha: 0)
            try check(short + resource(1045, name), alpha: 1)
            try check(short + selection + short, alpha: 1)
        }
        try check(selection + selection, alpha: 1)
        try check(opacity + selection, alpha: 0)
        try check(selection + opacity, alpha: 0)
    }
}
