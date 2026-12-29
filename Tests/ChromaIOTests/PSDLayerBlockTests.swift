import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

@Suite struct PSDLayerBlockTests {
    /// A reader advancing by exactly the stored length must reach every subsequent signature.
    @Test(arguments: ["psd", "psb"])
    func layerLengthsIncludePadding(_ ext: String) throws {
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("Gradient." + ext)
            let image = PixelBuffer(width: 8, height: 8)
            for overlay in [false, true] {
                var layer = Layer(name: "Gradient", content: .gradientFill(GradientFill()))
                var style = LayerStyle()
                style.dropShadow = DropShadowEffect()
                if overlay { style.colorOverlay = ColorOverlayEffect() }
                layer.style = style
                layer.layerMaskHidesEffects = true
                try DocumentIO.writePSD(Document(size: image.size, layers: [layer]), flattened: image, to: url)
                let file = try Data(contentsOf: url)
                let first = try #require(file.range(of: Data("8BIMlfx2".utf8)))
                var reader = ByteReader(file)
                try reader.skip(first.lowerBound)
                for key in ["lfx2", "lmgm", "GdFl"] {
                    try #require(try reader.tag() == "8BIM")
                    #expect(try reader.tag() == key)
                    let count = try reader.u32()
                    #expect(count.isMultiple(of: 2))
                    try reader.skip(count)
                }
                let decoded = try DocumentIO.read(from: url)
                let copy = try #require(decoded.layers.first)
                #expect(copy.kind == .gradientFill)
                #expect(copy.layerMaskHidesEffects)
                #expect(copy.style?.dropShadow != nil)
                #expect((copy.style?.colorOverlay != nil) == overlay)
            }
        }
    }

    @Test func legacyLayerPaddingAndGlobalAlignment() throws {
        // Earlier layer writers excluded the final zero. Global records still pad outside their length.
        var bytes = Data("8BIMtest".utf8)
        try bytes.appendSized(Data([7]))
        bytes.append(0)
        try PSDStructure.appendTaggedBlock("Patt", Data([1, 2, 3]), to: &bytes, alignment: 4)
        var reader = ByteReader(bytes)
        let old = try #require(try PSDStructure.nextTaggedBlock(&reader, large: false, alignment: 2))
        #expect(old.1.remaining == 1)
        let global = try #require(try PSDStructure.nextTaggedBlock(&reader, large: false, alignment: 4))
        #expect(global.0 == "Patt")
        #expect(global.1.remaining == 3)
        #expect(reader.remaining == 0)
    }
}
