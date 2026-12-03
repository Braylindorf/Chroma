import ChromaCore
import CoreGraphics
import Foundation
import Testing
@testable import ChromaIO

struct NativeTextRunTests {
    private static let configurations: [(ColorMode, BitDepth)] = [ColorMode.rgb, .grayscale, .lab]
        .flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    private func fixture(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                         withCubicShape: Bool = false) throws -> (Document, TextContent) {
        var document = Document(size: .init(width: 180, height: 100), background: .clear)
        document.convertColorMode(to: mode, depth: depth)
        #expect(document.colorMode == mode && document.bitDepth == depth)
        let text = TextContent(string: "A😀H", fontSize: 38)
            .applyingCharacterStyle(.init(fontSize: 45, color: RGBA(r: 0.2, g: 0.6, b: 0.8),
                                           isStrikethrough: true, baselineShift: -3),
                                    to: NSRange(location: 1, length: 2))
            .mappingColors(document.constrainColor)
        let raster = TextRenderer.render(text, colorSpace: document.colorSpace, format: document.pixelFormat)
        var layer = Layer(name: "Styled", content: .text(text, rendered: raster))
        if depth == .sixteen {
            var mask = LayerMask(size: document.size)
            mask.promoteTo16Bit()
            layer.mask = mask
        }
        var children = [document.constrainedLayer(layer)]
        if withCubicShape {
            let subpath = Subpath(anchors: [PathAnchor(.zero), PathAnchor(CGPoint(x: 24, y: 0)),
                                            PathAnchor(CGPoint(x: 10, y: 24))], isClosed: true)
            let outline = try #require(CubicOutline(subpaths: [subpath]))
            let shape = ShapeContent(kind: .cubicPath(outline), rect: .zero, fill: .white, stroke: nil, strokeWidth: 0)
            children.append(Layer(name: "Cubic", content: .shape(shape, rendered: .init(format: document.pixelFormat))))
        }
        document.layers = [Layer(name: "Group", content: .group(GroupContent(children: children)))]
        document.setActiveLayer(layer.id)
        return (document, text)
    }

    @Test(arguments: configurations) func roundTripWithCubicShape(mode: ColorMode, depth: BitDepth) throws {
        try withIOTestDirectory { directory in
            let (document, text) = try fixture(mode: mode, depth: depth, withCubicShape: true)
            let url = directory.appendingPathComponent("mixed.chroma")
            try DocumentIO.writeNative(document, to: url)
            let manifest = try NativeAnnotationsTests.manifest(url)
            #expect(manifest["features"] as? [String] == ["cubic-shapes", "text-runs"])
            let loaded = try DocumentIO.read(from: url)
            guard case .text(let restored, let raster)? = loaded.activeLayer?.content else {
                Issue.record("The document did not reopen its editable text")
                return
            }
            #expect(restored == text)
            #expect(loaded.activeLayer?.mask?.is16Bit == document.activeLayer?.mask?.is16Bit)
            #expect(raster.surface.format == document.activeLayer?.raster?.surface.format)
            #expect(raster.contentBounds() == document.activeLayer?.raster?.contentBounds())
            #expect(loaded.allLayers.contains { $0.name == "Cubic" })
        }
    }

    @Test func textRunsRequireTheFeatureAndCanonicalBoundedValues() throws {
        try withIOTestDirectory { directory in
            var (document, text) = try fixture()
            let layer = try #require(document.activeLayer)
            document.layers = [layer]
            let url = directory.appendingPathComponent("mixed.chroma")
            try DocumentIO.writeNative(document, to: url)
            let data = try Data(contentsOf: url)
            var reader = ByteReader(data)
            try reader.skip(12)
            let offset = try reader.u64(), size = try reader.u64()
            let manifest = try NativeAnnotationsTests.manifest(url)
            let base = try #require(manifest["baseVersion"] as? UInt8)
            func replacingManifest(_ manifest: [String: Any], minor: UInt8 = 9) throws -> Data {
                let json = try JSONSerialization.data(withJSONObject: manifest)
                var result = Data(data.prefix(20))
                result[11] = minor
                result.appendBE(UInt64(json.count))
                result.append(data[28..<offset])
                result.append(json)
                result.append(data[(offset + size)...])
                return result
            }
            #expect(throws: IOError.self) { try NativeDocument.read(replacingManifest(manifest, minor: base)) }
            let layers = try #require(manifest["layers"] as? [[String: Any]])
            var stored = try #require(layers.first)
            var content = try #require(stored["content"] as? [String: Any])
            var fields = try #require(content["text"] as? [String: Any])
            var model = try #require(fields["_0"] as? [String: Any])
            var runs = try #require(model["runs"] as? [[String: Any]])
            let valid = try #require(runs.first)

            for invalid in [
                ["range": [2, 1], "style": ["fontSize": 45]],
                ["range": [1, 9], "style": ["fontSize": 45]],
                ["range": [1, 2], "style": ["fontSize": "NaN"]],
                ["range": [1, 2], "style": ["baselineShift": 1e20]],
                ["range": [1, 2], "style": ["fontSize": text.fontSize]]
            ] as [[String: Any]] {
                runs[0] = valid.merging(invalid) { _, invalid in invalid }
                model["runs"] = runs
                fields["_0"] = model
                content["text"] = fields
                stored["content"] = content
                var edited = manifest
                edited["layers"] = [stored]
                #expect(throws: IOError.self) { try NativeDocument.read(replacingManifest(edited)) }
            }

            text = text.withRuns([])
            let raster = RasterContent(format: document.pixelFormat)
            document.updateLayer(layer.id) { $0.content = .text(text, rendered: raster) }
            try DocumentIO.writeNative(document, to: url)
            let plain = try NativeAnnotationsTests.manifest(url)
            #expect(plain["features"] == nil && plain["baseVersion"] == nil)
            #expect(try Data(contentsOf: url)[11] == base)
        }
    }
}
