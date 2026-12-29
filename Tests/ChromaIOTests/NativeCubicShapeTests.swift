import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

@Suite struct NativeCubicShapeTests {
    private static let configurations: [(ColorMode, BitDepth)] = ColorMode.allCases
        .filter { $0 != .cmyk }.flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    private func fixture(mode: ColorMode = .rgb, depth: BitDepth = .eight) throws -> (Document, Layer) {
        let subpath = Subpath(anchors: [
            PathAnchor(CGPoint(x: 3, y: 3), out: CGPoint(x: 7, y: 2)),
            PathAnchor(CGPoint(x: 24, y: 3), in: CGPoint(x: 17, y: 2)),
            PathAnchor(CGPoint(x: 24, y: 24)), PathAnchor(CGPoint(x: 3, y: 24))
        ], isClosed: true)
        let outline = try #require(CubicOutline(subpaths: [subpath]))
        var doc = Document(size: IntSize(width: 32, height: 32), background: .clear)
        doc.convertColorMode(to: mode, depth: depth)
        #expect(doc.colorMode == mode && doc.bitDepth == depth)
        let shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: .white, stroke: .black, strokeWidth: 1)
        let raster = ShapeRenderer.render(shape, colorSpace: doc.colorSpace, format: doc.pixelFormat)
        var layer = Layer(name: "Shape 1", content: .shape(shape, rendered: raster))
        if depth == .sixteen {
            var mask = LayerMask(size: doc.size)
            mask.promoteTo16Bit()
            layer.mask = mask
        }
        // Nested shapes also require the feature.
        doc.layers = [Layer(name: "Group", content: .group(GroupContent(children: [layer])))]
        doc.setActiveLayer(layer.id)
        return (doc, layer)
    }

    @Test func cubicShapeAnchorsNeedRoomBelowTheLastGroup() throws {
        var (document, layer) = try fixture()
        for _ in 0..<124 { layer = .group("Group", children: [layer]) }
        document.layers = [layer]
        try withIOTestDirectory { directory in
            let url = directory.appending(path: "Nested.chroma")
            #expect(DocumentIO.fitsNativeGroupDepth(document))
            try DocumentIO.writeNative(document, to: url)
            let previous = try Data(contentsOf: url)
            document.layers = [.group("Outer", children: [layer])]
            #expect(!DocumentIO.fitsNativeGroupDepth(document))
            do {
                try DocumentIO.writeNative(document, to: url)
                Issue.record("Saved a cubic shape past the manifest depth limit")
            } catch IOError.writeFailed(let reason) {
                #expect(reason.contains("Shape 1") && reason.contains("group"))
            }
            #expect(try Data(contentsOf: url) == previous)
            #expect(try DocumentIO.read(from: url).allLayers.last?.kind == .shape)
        }
    }

    @Test(arguments: configurations) func roundTrip(mode: ColorMode, depth: BitDepth) throws {
        try withIOTestDirectory { directory in
            let (doc, layer) = try fixture(mode: mode, depth: depth)
            let url = directory.appendingPathComponent("shape.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let data = try Data(contentsOf: url)
            #expect(data[11] == 9)
            let manifest = try NativeAnnotationsTests.manifest(url)
            #expect(manifest["features"] as? [String] == ["cubic-shapes"])
            if depth == .sixteen { #expect(manifest["baseVersion"] as? Int == 8) }
            let result = try DocumentIO.read(from: url)
            #expect(result.colorMode == mode && result.bitDepth == depth)
            #expect(result.activeLayerID == layer.id)
            guard case .shape(let shape, let raster)? = result.activeLayer?.content,
                  case .shape(let original, let initialRaster) = layer.content else {
                Issue.record("Expected an editable shape"); return
            }
            #expect(shape == original)
            #expect(raster.surface.format == initialRaster.surface.format)
            #expect(raster.pixel(atDocument: IntPoint(x: 10, y: 10)) == initialRaster.pixel(atDocument: IntPoint(x: 10, y: 10)))
            #expect(result.activeLayer?.mask?.is16Bit == layer.mask?.is16Bit)

            var legacy = doc
            legacy.layers = []
            let legacyURL = directory.appendingPathComponent("plain.chroma")
            try DocumentIO.writeNative(legacy, to: legacyURL)
            let legacyManifest = try NativeAnnotationsTests.manifest(legacyURL)
            #expect(legacyManifest["features"] == nil && legacyManifest["baseVersion"] == nil)
            #expect(try Data(contentsOf: legacyURL)[11] < 9)
        }
    }

    @Test func psdUsesTheRenderedShapePixels() throws {
        try withIOTestDirectory { directory in
            let (doc, layer) = try fixture()
            let url = directory.appendingPathComponent("shape.psd")
            let original = try #require(layer.raster)
            try DocumentIO.writePSD(doc, flattened: original.read(documentRect: doc.bounds), to: url)
            let loaded = try DocumentIO.read(from: url)
            let exported = try #require(loaded.allLayers.first { $0.name == layer.name }?.raster)
            for point in [IntPoint(x: 1, y: 1), IntPoint(x: 10, y: 10), IntPoint(x: 3, y: 10)] {
                #expect(exported.pixel(atDocument: point) == original.pixel(atDocument: point))
            }
        }
    }

    @Test func invalidManifestReportsUsefulErrors() throws {
        try withIOTestDirectory { directory in
            let (doc, _) = try fixture()
            let url = directory.appendingPathComponent("shape.chroma")
            try DocumentIO.writeNative(doc, to: url)
            let bytes = try Data(contentsOf: url)
            var reader = ByteReader(bytes)
            try reader.skip(12)
            let offset = try reader.u64(), length = try reader.u64()
            let original = String(decoding: bytes[offset..<offset + length], as: UTF8.self)
            func replacingManifest(_ manifest: String, minor: UInt8 = 9) -> Data {
                var data = Data(bytes.prefix(20))
                data[11] = minor
                data.appendBE(UInt64(manifest.utf8.count))
                data.append(bytes[28..<offset])
                data.append(contentsOf: manifest.utf8)
                data.append(bytes[(offset + length)...])
                return data
            }
            func rejects(_ manifest: String, mentioning reason: String, minor: UInt8 = 9) {
                do {
                    _ = try NativeDocument.read(replacingManifest(manifest, minor: minor))
                    Issue.record("Read invalid manifest")
                } catch {
                    #expect(error.localizedDescription.contains(reason), "\\(error)")
                }
            }

            rejects(original.replacingOccurrences(of: "cubic-shapes", with: "future-shapes"), mentioning: "future-shapes")
            let baseVersion = try #require(try NativeAnnotationsTests.manifest(url)["baseVersion"] as? UInt8)
            rejects(original, mentioning: "require the cubic-shapes feature", minor: baseVersion)
            let invalidCoordinate = original.replacingOccurrences(of: #""point":[3,3]"#, with: #""point":["NaN",3]"#)
            rejects(invalidCoordinate, mentioning: "invalid cubic shape coordinates")
            let oversized = original.replacingOccurrences(of: #""anchors":["#, with: #""anchors":["# + String(repeating: "null,", count: 1_000_000))
            rejects(oversized, mentioning: "too many cubic shape anchors")
            #expect(throws: IOError.self) { try NativeDocument.read(Data(bytes.prefix(offset + length / 2))) }
        }
    }
}
