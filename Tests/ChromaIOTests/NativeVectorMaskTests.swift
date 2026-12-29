import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

@Suite struct NativeVectorMaskTests {
    @Test func emptyMaskCoverageRequiresAnExplicitFeature() throws {
        try withIOTestDirectory { directory in
            let url = directory.appending(path: "Empty.chroma")
            var document = Document(size: IntSize(width: 4, height: 3), background: .white)
            var path = VectorPath(name: "Clip")
            for fill in [nil, true, false] as [Bool?] {
                path.initialFill = fill
                let mask = try #require(VectorMask(path: path))
                document.layers[0].vectorMask = mask
                try DocumentIO.writeNative(document, to: url)
                let manifest = try NativeAnnotationsTests.manifest(url)
                let features = try #require(manifest["features"] as? [String])
                #expect(features.contains("empty-mask-coverage") == (fill == false))
                let opened = try DocumentIO.read(from: url)
                #expect(opened.layers[0].vectorMask?.path.initialFill == fill)
                #expect(CPUComposite(opened).pixel(at: .zero).w == (fill == false ? 0 : 1))
            }

            // Earlier documents can retain a false starting plane after the last contour was deleted.
            var data = try Data(contentsOf: url)
            let name = try #require(data.range(of: Data(#","empty-mask-coverage""#.utf8)))
            data.replaceSubrange(name, with: Data(repeating: 32, count: name.count))
            let legacy = try NativeDocument.read(data)
            #expect(CPUComposite(legacy).pixel(at: .zero).w == 1)
        }
    }

    @Test func featureRoundTripAndValidation() throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 20, height: 12)
            let subpath = Subpath(anchors: [
                PathAnchor(CGPoint(x: 3, y: 3), out: CGPoint(x: 8, y: 1)),
                PathAnchor(CGPoint(x: 13, y: 4)), PathAnchor(CGPoint(x: 4, y: 10))
            ], isClosed: true)
            let initial = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [subpath]), isLinked: false))
            let mask = try #require(initial.applying(CGAffineTransform(translationX: -2, y: 1)))
            var group = Layer.group("Group", children: [.pixels("Child")])
            group.vectorMask = mask
            var document = Document(size: size, layers: [group])
            let url = directory.appendingPathComponent("mask.chroma")
            try DocumentIO.writeNative(document, to: url)
            let manifest = try NativeAnnotationsTests.manifest(url)
            #expect(manifest["features"] as? [String] == ["vector-masks"])
            let result = try DocumentIO.read(from: url)
            #expect(result.layer(group.id)?.vectorMask == mask)

            let bytes = try Data(contentsOf: url)
            var reader = ByteReader(bytes)
            try reader.skip(12)
            let offset = try reader.u64(), length = try reader.u64()
            let original = String(decoding: bytes[offset..<offset + length], as: UTF8.self)
            func file(_ json: String, minor: UInt8 = 9) -> Data {
                var data = Data(bytes.prefix(20))
                data[11] = minor
                data.appendBE(UInt64(json.utf8.count))
                data.append(bytes[28..<offset])
                data.append(contentsOf: json.utf8)
                data.append(bytes[(offset + length)...])
                return data
            }
            let baseline = try #require(manifest["baseVersion"] as? UInt8)
            #expect(throws: IOError.self) { try NativeDocument.read(file(original, minor: baseline)) }
            let missingFeature = original.replacingOccurrences(of: "vector-masks", with: "cubic-shapes")
            #expect(throws: IOError.self) { try NativeDocument.read(file(missingFeature)) }
            let invalid = original.replacingOccurrences(of: #""point":[3,3]"#, with: #""point":["NaN",3]"#)
            #expect(invalid != original)
            #expect(throws: IOError.self) { try NativeDocument.read(file(invalid)) }
            let tooMany = original.replacingOccurrences(of: #""anchors":["#, with: #""anchors":["# + String(repeating: "null,", count: 65_537))
            #expect(throws: IOError.self) { try NativeDocument.read(file(tooMany)) }
            document.updateLayer(group.id) { $0.vectorMask = nil }
            try DocumentIO.writeNative(document, to: url)
            let legacy = try NativeAnnotationsTests.manifest(url)
            #expect(legacy["features"] == nil)
            #expect(legacy["baseVersion"] == nil)
        }
    }

    @Test func psdBakesCombinedMask() throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 8, height: 8)
            var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 8, height: 8, fill: .white))
            layer.mask = LayerMask(size: size, fill: 128)
            var subpath = Subpath(isClosed: true)
            subpath.anchors = [CGPoint(x: 2, y: 1), CGPoint(x: 6, y: 1), CGPoint(x: 6, y: 7), CGPoint(x: 2, y: 7)]
                .map { PathAnchor($0) }
            let mask: VectorMask = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [subpath])))
            layer.vectorMask = mask
            let document = Document(size: size, layers: [layer])
            let url = directory.appendingPathComponent("mask.psd")
            let cpu = CPUComposite(document)
            var flattened = PixelBuffer(width: size.width, height: size.height)
            for y in 0..<size.height {
                for x in 0..<size.width { flattened.setPixel(x, y, cpu.pixel(at: IntPoint(x: x, y: y))) }
            }
            try DocumentIO.writePSD(document, flattened: flattened, to: url)
            let result = try DocumentIO.read(from: url)
            let exportedMask = try #require(result.layers.first?.mask)
            #expect(exportedMask.value(atDocument: IntPoint(x: 3, y: 3)) == 128)
            #expect(exportedMask.value(atDocument: .zero) == 0)
        }
    }
    @Test func exact16ExportWritesTheMaskedComposite() throws {
        try withIOTestDirectory { directory in
            let size = IntSize(width: 8, height: 8)
            let raw = PixelBuffer(width: 8, height: 8, fill: .white)
            var visible = PixelBuffer(width: 8, height: 8)
            for y in 0..<8 { for x in 2..<6 { visible.setPixel(x, y, SIMD4<Float>(repeating: 1)) } }
            var layer = Layer.pixels("Ink", buffer: raw, format: .rgba16u)
            let points = [CGPoint(x: 2, y: 0), CGPoint(x: 6, y: 0), CGPoint(x: 6, y: 8), CGPoint(x: 2, y: 8)]
            let path = VectorPath(name: "Clip", subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
            layer.vectorMask = try #require(VectorMask(path: path))
            let doc = Document(size: size, pixelFormat: .rgba16u, layers: [layer])
            var options = ExportOptions()
            options.sixteenBit = true
            let url = directory.appendingPathComponent("masked.png")
            try DocumentIO.export(document: doc, flattened: visible, format: .png, options: options, to: url)
            let decoded = try DocumentIO.read(from: url)
            let raster = try #require(decoded.activeLayer?.raster)
            #expect(decoded.bitDepth == .sixteen)
            #expect(raster.pixel(atDocument: .zero).w == 0)
            #expect(raster.pixel(atDocument: IntPoint(x: 3, y: 4)).w == 1)
        }
    }
}
