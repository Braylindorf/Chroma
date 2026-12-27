import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite struct GrayCommitTests {
    @Test func exactEditProjectsVisibleAndHiddenWordsAndKeepsTheUntouchedTile() throws {
        let size = IntSize(width: 520, height: 2)
        let visible = IntPoint(x: 4, y: 1)
        let hidden = IntPoint(x: 5, y: 1)
        let untouched = IntPoint(x: 300, y: 1)
        let neutral = SIMD4<UInt16>(29341, 29341, 29341, 65535)
        let input = SIMD4<UInt16>(65535, 173, 903, 65535)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { _, _ in neutral }
        let layer = Layer(name: "Gray", content: .pixels(raster))
        let session = makeSession(size: size, format: .rgba16u, layer: layer)
        let profileGray = session.document.constrainColor(RGBA(r: 1, g: Float(input.y) / 65535, b: Float(input.z) / 65535)).r
        let gray = UInt16((profileGray * 65535).rounded())
        session.perform("Write carrier codes") { document in
            document.updateLayer(layer.id) { layer in
                layer.withPixels { raster in
                    raster.editExact16(in: IntRect(x: 4, y: 1, width: 2, height: 1)) { point, _ in
                        point == hidden ? SIMD4(input.x, input.y, input.z, 0) : input
                    }
                }
            }
        }
        let committed = try #require(session.document.activeLayer?.raster)
        #expect(committed.exact16Pixel(at: visible) == SIMD4(gray, gray, gray, .max))
        #expect(committed.exact16Pixel(at: hidden) == SIMD4(gray, gray, gray, 0))
        #expect(committed.exact16Pixel(at: untouched) == neutral)
        let coord = TileCoord(x: 1, y: 0)
        #expect(committed.surface.tiles[coord]?.storage === raster.surface.tiles[coord]?.storage)
        #expect(committed.surface.tiles[coord]?.version == raster.surface.tiles[coord]?.version)
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: visible) == neutral)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: visible) == SIMD4(gray, gray, gray, .max))
        try checkOutput(session, at: visible, gray: Float(gray) / 65535)
    }

    /// A tile of one color is checked by its one word. Exact samples stay exact in a document that adds half floats.
    @Test(arguments: [PixelFormat.rgba16u, .rgba16f])
    func aTileOfOneColorIsProjectedAndKeepsItsFormat(format: PixelFormat) throws {
        let size = IntSize(width: Tile.size, height: Tile.size)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { _, _ in SIMD4(900, 900, 900, .max) }
        let layer = Layer(name: "Gray", content: .pixels(raster))
        let session = makeSession(size: size, format: format, layer: layer)
        let input = SIMD4<UInt16>(65535, 173, 903, 65535)
        let gray = UInt16((session.document.constrainColor(RGBA(r: 1, g: Float(input.y) / 65535, b: Float(input.z) / 65535)).r * 65535).rounded())
        session.perform("Fill") { document in
            document.updateLayer(layer.id) { layer in
                layer.withPixels { $0.editExact16(in: IntRect(size: size)) { _, _ in input } }
            }
        }
        let committed = try #require(session.document.activeLayer?.raster)
        #expect(committed.surface.format == .rgba16u)
        #expect(committed.surface.tiles.values.allSatisfy { $0.uniformPixelBits != nil })
        #expect(committed.exact16Pixel(at: IntPoint(x: 7, y: 9)) == SIMD4(gray, gray, gray, .max))
    }

    @Test func aChangedBoardColorUsesTheWorkingProfile() throws {
        let size = IntSize(width: 16, height: 16)
        let board = Artboard(rect: IntRect(size: size), background: .white)
        let layer = Layer.artboard("Board", board)
        let session = makeSession(size: size, format: .rgba8, layer: layer)
        let red = RGBA(r: 1, g: 0, b: 0)
        let expected = session.document.constrainColor(red)
        session.perform("Background") { document in
            document.updateLayer(layer.id) { $0.artboard?.background = .color(red) }
        }
        #expect(session.document.activeLayer?.artboard?.background == .color(expected))
        try checkOutput(session, at: IntPoint(x: 7, y: 7), gray: expected.r)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u], [false, true])
    func grayLayerColorsUseTheWorkingProfile(format: PixelFormat, adjustment: Bool) throws {
        let size = IntSize(width: 16, height: 16)
        let layer = Layer.pixels("Gray", buffer: PixelBuffer(width: 16, height: 16, fill: .white), format: format)
        let session = makeSession(size: size, format: format, layer: layer)
        let red = RGBA(r: 1, g: 0, b: 0)
        let expected = session.document.constrainColor(red)
        if adjustment {
            var map = GradientMapParams()
            map.gradient = .twoColor(red, red)
            session.addAdjustmentLayer(.gradientMap(map))
            guard case .adjustment(.gradientMap(let edited))? = session.document.activeLayer?.content else {
                Issue.record("Expected a Gradient Map adjustment.")
                return
            }
            #expect(edited.gradient.stops.map(\.color) == [expected, expected])
        } else {
            var overlay = ColorOverlayEffect()
            overlay.color = red
            var style = LayerStyle()
            style.colorOverlay = overlay
            session.setLayerStyle(layer.id, style, commit: "Color Overlay")
            #expect(session.document.activeLayer?.style?.colorOverlay?.color == expected)
        }
        try checkOutput(session, at: IntPoint(x: 7, y: 7), gray: expected.r)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u])
    func photoFilterProjectsItsTintAndColorizeKeepsOnlyTonalOutput(format: PixelFormat) throws {
        let size = IntSize(width: 3, height: 3)
        let layer = Layer.pixels("Gray", buffer: PixelBuffer(width: 3, height: 3, fill: .white), format: format)
        let session = makeSession(size: size, format: format, layer: layer)
        var filter = PhotoFilterParams()
        filter.color = RGBA(r: 0, g: 0.5, b: 1)
        filter.preserveLuminosity = false
        filter.density = 100
        let expected = session.document.constrainColor(filter.color)
        session.addAdjustmentLayer(.photoFilter(filter))
        let id = try #require(session.document.activeLayerID)
        guard case .adjustment(.photoFilter(let adjusted))? = session.document.layer(id)?.content else {
            Issue.record("Expected a Photo Filter adjustment.")
            return
        }
        #expect(adjusted.color == expected)
        try checkOutput(session, at: .zero, gray: expected.r)

        var colorize = HueSaturationParams()
        colorize.colorize = true
        colorize.hue = 210
        colorize.saturation = 83
        colorize.lightness = -21
        session.updateAdjustment(id, .hueSaturation(colorize), commit: true)
        #expect(session.document.layer(id)?.kind == .adjustment)
        let sample = try #require(try Compositor().samplePrecise(session.document, in: IntRect(size: size)).colors.first)
        #expect(sample.x < 1)
        try checkOutput(session, at: .zero, gray: sample.x)
    }

    private func makeSession(size: IntSize, format: PixelFormat, layer: Layer) -> EditorSession {
        var doc = Document(size: size, pixelFormat: format, layers: [layer])
        doc.colorMode = .grayscale
        doc.colorProfile = .genericGray()
        doc.setActiveLayer(layer.id)
        let defaults = TestDefaults.make(#function)
        return EditorSession(document: doc, name: "Gray", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    }

    private func checkOutput(_ session: EditorSession, at point: IntPoint, gray: Float) throws {
        let document = session.document
        let rect = IntRect(origin: point, size: IntSize(width: 1, height: 1))
        let sample = try #require(try Compositor().samplePrecise(document, in: rect).colors.first)
        #expect(sample.x == sample.y && sample.y == sample.z)
        #expect(abs(sample.x - gray) <= (document.bitDepth == .sixteen ? 2.0 / 65535 : 2.0 / 255))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.sixteenBit = document.bitDepth == .sixteen
        try DocumentActions.exportDocument(document, format: .png, options: options, to: url)
        let exported = try DocumentIO.read(from: url)
        #expect(exported.colorMode == .grayscale && exported.bitDepth == document.bitDepth)
        let pixel = try #require(exported.activeLayer?.raster?.pixel(atDocument: point))
        #expect(pixel.x == pixel.y && pixel.y == pixel.z)
        #expect(abs(pixel.x - gray) <= (document.bitDepth == .sixteen ? 2.0 / 65535 : 2.0 / 255))
    }
}
