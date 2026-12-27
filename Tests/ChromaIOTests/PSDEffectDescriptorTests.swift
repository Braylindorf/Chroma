import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

extension PSDLayerRecordTests {
    private func readEffect(_ key: String, _ fields: [PSDEffects.Entry], block: String = "lfx2",
                            depth: UInt16 = 16, mode: UInt16 = 3, large: Bool = false) throws -> (LayerStyle, Bool) {
        let effect = PSDDescriptor(type: key, entries: [("enab", .boolean(true))] + fields)
        let root = PSDDescriptor(type: "null", entries: [(key, .object(effect))])
        let plane = Data(count: 2 + 256 * Int(depth / 8))
        let result = try open(large: large, depth: depth, mode: mode, bottom: 16, channels: [(0, plane)],
                              blocks: [(block, Data(count: 4) + root.versionedBytes())])
        return (try #require(result.document.layers.first?.style), result.canSaveInPlace)
    }

    private func rewritten(_ style: LayerStyle, _ key: String) throws -> PSDDescriptor {
        var bytes = ByteReader(PSDEffects.write(style))
        try bytes.skip(4)
        return try #require(PSDDescriptor.readVersioned(&bytes).object(key))
    }

    @Test func gradientEffectOffsetsProtectTheSource() throws {
        for key in ["GrFl", "FrFX"] {
            for axis in ["Hrzn", "Vrtc"] {
                for value in [0.0, 25, -12.5] {
                    let point = PSDDescriptor(type: "Pnt ", entries: [(axis, .unit("#Prc", value))])
                    let (style, save) = try readEffect(key, [("Grad", Gradient.blackWhite.descriptorValue),
                                                            ("Ofst", .object(point))])
                    #expect(save == (value == 0))
                    #expect(try rewritten(style, key).object("Ofst")?.scalar(axis) == 0)
                }
            }
        }
    }
}
