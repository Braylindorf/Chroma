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
        for entry in [try resource(1006, Data("\u{4}Spot".utf8)), try resource(1045, name),
                      try resource(1007, Data(count: 14)), try resource(1077, display)] {
            try check(entry, alpha: 1)
            try check(entry, marker: true, alpha: 0)
        }
        try check(Data(), alpha: 0)
        try check(resource(1006, Data("\u{c}Transparency".utf8)) + resource(1077, display), alpha: 0)
    }
}
