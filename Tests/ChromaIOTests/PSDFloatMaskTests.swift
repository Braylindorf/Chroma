import ChromaCore
import Foundation
import Testing
@testable import ChromaIO

extension PSDDepthTests {
    func floats(_ samples: [Float]) -> Data {
        var data = Data()
        for sample in samples { data.appendBE(sample.bitPattern) }
        return data
    }

    @Test(arguments: [1, 3], [true, false])
    func floatMasksKeepCoverage(mode: Int, byteExact: Bool) throws {
        let values: [Float] = byteExact ? [0, 1 / 255, 127 / 255, 1] : [0.001, 0.5, 0.123456, 1]
        let codes = values.map { UInt16((Double($0) * 65535).rounded()) }
        var mask = Data()
        try PSDStructure.appendRect(IntRect(x: -1, y: 0, width: 4, height: 1), to: &mask)
        mask.append(contentsOf: [255, 16, 1, 128])
        let white = floats([1, 1, 1, 1])
        var channels = (0..<mode).map { (Int16($0), white) }
        channels.append((-2, floats(values)))
        let bytes = try layerFile(depth: 32, mode: mode, channels: channels, mask: mask)
        let opened = try PSDReader.$bandBytes.withValue(1) { try read(bytes) }
        #expect(opened.canSaveInPlace)
        func check(_ document: Document) throws {
            let retained = try #require(document.activeLayer?.mask)
            #expect(retained.is16Bit == !byteExact)
            #expect(retained.origin.x == -1)
            #expect(retained.defaultValue == 255)
            #expect(abs(retained.adjustments.density - 128.0 / 255) < 0.00001)
            for i in codes.indices {
                #expect(retained.code(atDocument: IntPoint(x: i - 1, y: 0)) == codes[i])
            }
            #expect(document.exact16BitEditingUnavailableReason == nil)
        }
        try check(opened.document)
        let native = try NativeDamageTests().reading(from: opened.document) { manifest in
            let features = manifest["features"] as? [String] ?? []
            #expect(features.contains("deep-document-word-masks") == !byteExact)
            if !byteExact { #expect(manifest["baseVersion"] as? Int == 8) }
        }
        try check(native)
        for ext in ["psd", "psb"] { try check(read(save(native, ext: ext)).document) }
        if !byteExact {
            #expect(throws: IOError.self) {
                try NativeDamageTests().reading(from: opened.document) { $0["features"] = ["mask-adjustments"] }
            }
        }
    }

    @Test func editedFloatMasksUseOnlyTheRequiredStorage() throws {
        let size = IntSize(width: 1, height: 1)
        var mask = LayerMask(size: size, fill: 23)
        mask.promoteTo16Bit()
        var layer = Layer.pixels("Child", format: .rgba32f)
        layer.mask = mask
        var document = Document(size: size, pixelFormat: .rgba32f, layers: [.group("Group", children: [layer])])
        let reopened = try NativeDamageTests().reading(from: document) { manifest in
            #expect(manifest["features"] == nil)
        }
        #expect(reopened.layer(layer.id)?.mask?.is16Bit == false)
        #expect(reopened.layer(layer.id)?.mask?.defaultValue == 23)
        document.convertPixelFormat(to: .rgba8)
        document.updateLayer(layer.id) { $0.mask?.promoteTo16Bit() }
        #expect(throws: IOError.self) { try NativeDamageTests().reading(from: document) { _ in } }
    }

    @Test func floatVectorPreviewKeepsWordMask() throws {
        let size = IntSize(width: 4, height: 4)
        var layer = Layer.pixels("Clip", buffer: PixelBuffer(width: 4, height: 4, fill: .white), format: .rgba32f)
        var mask = LayerMask(size: size)
        mask.setWordBuffer(GrayMask16(size: size, value: 12345))
        layer.mask = mask
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 4, y: 0), CGPoint(x: 0, y: 4)]
        let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
        layer.vectorMask = VectorMask(path: path)
        var document = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        let expected = try #require(try LayerCoverage(layer).rasterized(word: true))
        #expect(expected.code(atDocument: .zero) == 12345)
        let reopened = try read(save(document)).document
        #expect(reopened.activeLayer?.mask?.wordBuffer == expected.wordBuffer)
        try document.rasterizeVectorMask(for: layer.id)
        #expect(document.activeLayer?.mask?.wordBuffer == expected.wordBuffer)
    }
}
