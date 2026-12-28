import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

extension PSDLayerRecordTests {
    /// Black right up to the canvas boundary, with white outside the mask.
    private func edgeMask(depth: UInt16, sigma: Double, large: Bool = false) throws -> Document {
        var mask = Data(count: 8)
        mask.appendBE(Int32(size.height))
        mask.appendBE(Int32(size.width))
        mask.append(contentsOf: [255, 16, 2])
        mask.appendBE(sigma.bitPattern)
        mask.append(0)
        let plane = Data(count: 2 + size.area * Int(depth / 8))
        return try open(large: large, depth: depth, mask: mask, channels: [(-2, plane)]).document
    }

    @Test(arguments: [8, 16, 32] as [UInt16], [3.0, 21.0])
    func featherRepeatsCanvasEdges(depth: UInt16, sigma: Double) throws {
        let input = try edgeMask(depth: depth, sigma: sigma)
        let layer = try #require(input.layers.first)
        #expect(layer.mask?.defaultValue == 255)
        let coverage = LayerCoverage(layer)
        #expect(coverage.value(at: .zero, word: depth > 8) == 0)
        #expect(coverage.value(at: IntPoint(x: 15, y: 15), word: depth > 8) == 0)
    }

    @Test(arguments: ["psd", "psb"], [false, true])
    func inactiveEdgeFeatherSurvivesSave(ext: String, moved: Bool) throws {
        var doc = try edgeMask(depth: 8, sigma: 3)
        if moved { doc.layers[0].mask?.origin = IntPoint(x: 3, y: 4) }
        else { doc.layers[0].mask?.adjustments = .standard }
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("mask.\(ext)")
            try DocumentIO.writePSD(doc, flattened: PixelBuffer(size: size), to: url)
            let (copy, canSave) = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
            #expect(canSave)
            var layer = try #require(copy.layers.first)
            #expect(layer.mask?.origin == doc.layers[0].mask?.origin)
            #expect(layer.mask?.adjustments == doc.layers[0].mask?.adjustments)
            if moved { layer.mask?.origin = .zero }
            else { layer.mask?.adjustments = MaskAdjustments(feather: 6) }
            #expect(LayerCoverage(layer).value(at: .zero, word: false) == 0)
        }
    }

    @Test func edgeFeatherSurvivesSaveWithoutChangingOtherMasks() throws {
        var doc = try edgeMask(depth: 8, sigma: 3, large: true)
        var native = Layer.pixels("Native", buffer: PixelBuffer(width: 16, height: 16, fill: .white))
        native.mask = LayerMask(size: size, fill: 0)
        native.mask?.defaultValue = 255
        native.mask?.adjustments = MaskAdjustments(feather: 6)
        doc.layers.append(native)
        let expected = LayerCoverage(native).value(at: .zero, word: false)
        #expect(expected > 0.5)
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("mask.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let copy = try DocumentIO.read(from: url)
            #expect(LayerCoverage(copy.layers[0]).value(at: .zero, word: false) == 0)
            #expect(LayerCoverage(copy.layers[1]).value(at: .zero, word: false) == expected)
            #expect(PSDMaskParameters.edgeMetadata.count.isMultiple(of: 4))
            for ext in ["psd", "psb"] {
                let layered = directory.appendingPathComponent("mask.\(ext)")
                try DocumentIO.writePSD(doc, flattened: PixelBuffer(width: 16, height: 16), to: layered)
                let (reopened, canSave) = try DocumentIO.readForEditing(from: layered, labProfile: { _ in .sRGB }, labConversion: .init())
                #expect(canSave)
                #expect(LayerCoverage(reopened.layers[0]).value(at: .zero, word: false) == 0)
                #expect(LayerCoverage(reopened.layers[1]).value(at: .zero, word: false) == expected)
            }
            var bytes = try Data(contentsOf: url)
            let name = Data("\"mask-feather-edges\"".utf8)
            bytes.replaceSubrange(try #require(bytes.range(of: name)), with: Data("  \"pattern-overlays\"".utf8))
            #expect(throws: IOError.self) { try NativeDocument.read(bytes) }
        }
    }
}
