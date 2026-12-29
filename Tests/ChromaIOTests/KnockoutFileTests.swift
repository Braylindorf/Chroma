import ChromaCore
import Foundation
import simd
import Testing
@testable import ChromaIO

/// Knockouts in `.chroma` and PSD files.
@Suite struct KnockoutFileTests {
    private static func paint(_ name: String, _ color: RGBA, _ knockout: LayerKnockout = .none) -> Layer {
        var buffer = PixelBuffer(width: 4, height: 2)
        buffer.fill(color)
        var layer = Layer.pixels(name, buffer: buffer, format: .rgba8)
        layer.knockout = knockout
        return layer
    }

    private static func document(_ knockout: LayerKnockout, nested: Bool = true) -> Document {
        var background = paint("Background", .white)
        background.locks = .position
        var blue = paint("Blue", RGBA(r: 0, g: 0, b: 1), knockout)
        blue.fillOpacity = 0.4
        let green = paint("Green", RGBA(r: 0, g: 1, b: 0))
        return Document(size: IntSize(width: 4, height: 2), pixelFormat: .rgba8,
                        layers: [background, paint("Red", RGBA(r: 1, g: 0, b: 0))] + (nested ? [.group("Group", children: [green, blue])] : [green, blue]))
    }

    private static func color(_ document: Document) -> SIMD4<Float> { CPUComposite(document).pixel(at: IntPoint(x: 1, y: 1)) }

    @Test(arguments: [LayerKnockout.none, .shallow, .deep], [ExportFormat.chroma, .psd])
    func knockoutsReopen(_ knockout: LayerKnockout, _ format: ExportFormat) throws {
        for nested in [false, true] {
            let document = Self.document(knockout, nested: nested)
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent("cut.\(format == .psd ? "psd" : "chroma")")
                if format == .psd { try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url) }
                else { try NativeDocument.write(document, to: url) }
                let reopened = try DocumentIO.read(from: url)
                #expect(reopened.allLayers.map(\.knockout) == document.allLayers.map(\.knockout))
                #expect(simd_reduce_max(simd_abs(Self.color(reopened) - Self.color(document))) < 1e-6)
                if format == .chroma {
                    let features = try NativeAnnotationsTests.manifest(url)["features"] as? [String]
                    #expect(features == (knockout == .none ? nil : ["knockout"]))
                }
            }
        }
    }

    /// Only the first byte of the record is the knockout, and a CMYK document can't have one.
    @Test(arguments: ["psd", "psb"], [CMYKFormat.cmyk8, .cmyk16])
    func paddingIsNoKnockoutInACMYKFile(_ type: String, _ format: CMYKFormat) throws {
        var document = Document(size: IntSize(width: 4, height: 2), inkFormat: format, profile: try .generic())
        document.layers[0].fillOpacity = 0.5
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("inks.\(type)")
            try PSDWriter.writeCMYK(document, options: ExportOptions(), to: url)
            let file = try Data(contentsOf: url)
            // The Fill record has the same size, so a knockout can take its place.
            let fill = try #require(file.range(of: Data("8BIMiOpa".utf8) + [0, 0, 0, 4]))
            func opened(_ value: [UInt8]) throws -> (document: Document, canSaveInPlace: Bool) {
                var changed = file
                changed.replaceSubrange((fill.lowerBound + 4)..<(fill.lowerBound + 8), with: Data("knko".utf8))
                changed.replaceSubrange(fill.upperBound..<(fill.upperBound + 4), with: value)
                try changed.write(to: url)
                return try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
            }
            for value in [[0, 0, 0, 0], [0, 1, 0, 0], [0, 2, 0, 0], [0, 3, 0, 0], [0, 0, 0, 1]] as [[UInt8]] {
                let result = try opened(value)
                #expect(result.document.allLayers.allSatisfy { $0.knockout == .none } && result.document.layers.count == 1)
                #expect(result.canSaveInPlace == (value == [0, 0, 0, 0]), "\(value)")
            }
            for value in [[1, 0, 0, 0], [2, 0, 0, 0]] as [[UInt8]] { #expect(throws: IOError.self) { try opened(value) } }
        }
    }

    /// The transparency belongs to the shape that cuts, not to the Fill inside it.
    @Test func aTranslucentSolidColorCutsTheSameInAPSD() throws {
        var document = Self.document(.shallow)
        let blue = try #require(document.layers.last?.children?.last?.id)
        document.updateLayer(blue) { $0.content = .solidColor(RGBA(r: 0, g: 0, b: 1, a: 0.5)) }
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("cut.psd")
            try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
            let difference = simd_abs(Self.color(try DocumentIO.read(from: url)) - Self.color(document))
            #expect(simd_reduce_max(difference) <= 1.5 / 255, "\(difference)")
        }
    }

    /// The file's own merged image depends on which layer it calls the Background.
    @Test func onlyAPlainShallowKnockoutInAGroupMayBeSavedInPlace() throws {
        func mayReplace(_ document: Document) throws -> Bool {
            var allowed = false
            try withIOTestDirectory { directory in
                let url = directory.appendingPathComponent("cut.psd")
                try DocumentIO.writePSD(document, flattened: PixelBuffer(size: document.size), to: url)
                allowed = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init()).canSaveInPlace
            }
            return allowed
        }
        #expect(try mayReplace(Self.document(.none)))
        #expect(try mayReplace(Self.document(.shallow)))
        #expect(try !mayReplace(Self.document(.shallow, nested: false)))
        #expect(try !mayReplace(Self.document(.deep)))
        for change in [{ $0.isClippingMask = true }, { $0.style = LayerStyle(); $0.style?.dropShadow = DropShadowEffect() }] as [(inout Layer) -> Void] {
            var document = Self.document(.shallow)
            let blue = try #require(document.layers.last?.children?.last?.id)
            document.updateLayer(blue, change)
            #expect(try !mayReplace(document))
        }
    }

    /// A PSD layer keeps the colors of its transparent pixels, and a file with a knockout or a reduced Fill never shows them.
    @Test(arguments: [BlendMode.normal, .dissolve, .colorBurn, .vividLight], [LayerKnockout.none, .shallow, .deep])
    func hiddenColorsReopenUnseen(_ mode: BlendMode, _ knockout: LayerKnockout) throws {
        func document(_ hidden: [UInt8]) throws -> Document {
            let bytes = (0..<Tile.size * Tile.size).flatMap { ($0 % Tile.size) % 2 == 0 ? hidden + [0] : [40, 200, 90, 128] as [UInt8] }
            var surface = TiledSurface(format: .rgba8)
            surface.setTile(bytes.withUnsafeBytes { Tile(format: .rgba8, bytes: $0) }, at: TileCoord(x: 0, y: 0))
            var document = Self.document(knockout)
            let blue = try #require(document.layers.last?.children?.last?.id)
            document.updateLayer(blue) {
                $0.content = .pixels(RasterContent(surface: surface, offset: .zero))
                $0.blendMode = mode
            }
            return document
        }
        let stored = try document([250, 10, 160]), clear = try document([0, 0, 0])
        try withIOTestDirectory { directory in
            let url = directory.appendingPathComponent("hidden.psd")
            try DocumentIO.writePSD(stored, flattened: PixelBuffer(size: stored.size), to: url)
            let reopened = try DocumentIO.read(from: url)
            let raster = try #require(reopened.layers.last?.children?.last?.raster)
            #expect(LabFileSamples.straightPixel(raster, x: 0, y: 0).simd == SIMD4<Float>(250, 10, 160, 0) / 255)
            for x in [0, 2] {
                let point = IntPoint(x: x, y: 1), color = CPUComposite(reopened).pixel(at: point)
                #expect(color == SIMD4(0, 1, 0, 1), "\(color)")
                #expect(color == CPUComposite(clear).pixel(at: point))
            }
        }
    }
}
