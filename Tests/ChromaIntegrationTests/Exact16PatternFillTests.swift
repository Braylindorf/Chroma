import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
import Foundation
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16PatternFillTests {
    @Test func patternUsesNativeSamplesAndSelectionCoverage() throws {
        let size = IntSize(width: 300, height: 12)
        let original = SIMD4<UInt16>(57123, 14951, 43777, 3)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(size: size)) { point, _ in
            SIMD4(original.x, original.y, original.z, point.x == 2 ? 0 : original.w)
        }
        var document = Document(size: size, pixelFormat: .rgba16f,
                                layers: [Layer(name: "Pattern Target", content: .pixels(raster))])
        var selection = GrayBuffer(size: size)
        selection[2, 4] = 197
        selection[3, 4] = 141
        document.selection = Selection(mask: selection)
        let session = EditorSession(document: document, name: "Exact Pattern", app: AppModel())
        let bytes: [UInt8] = [211, 151, 67, 137, 19, 243, 141, 0]
        let pattern = ChromaCore.Pattern(name: "Two Colors", width: 2, height: 1, rgba8: Data(bytes))
        let opacity: Float = 0.5713
        #expect(session.inkReason(.patternFill) == nil)
        #expect(session.inkReason(.pattern) == nil)
        session.fillSelection(with: pattern, origin: .init(x: 4, y: 0), opacity: opacity)
        let result = try #require(session.document.activeLayer?.raster)
        let a = (Double(bytes[3]) / 255) * (197.0 / 255) * Double(opacity)
        let expected = SIMD4(UInt16(bytes[0]) * 257, UInt16(bytes[1]) * 257, UInt16(bytes[2]) * 257,
                             Exact16ResamplingReference.code(a))
        let actual = try #require(result.exact16Pixel(at: .init(x: 2, y: 4)))
        for c in 0..<4 { #expect(abs(Int(expected[c]) - Int(actual[c])) <= 1) }
        #expect(result.exact16Pixel(at: .init(x: 3, y: 4)) == original)
        #expect(result.exact16Pixel(at: .init(x: 2, y: 5)) == SIMD4(original.x, original.y, original.z, 0))
        let distant = TileCoord(x: 1, y: 0)
        #expect(result.surface.tiles[distant]?.storage === raster.surface.tiles[distant]?.storage)
        #expect(result.surface.tiles[distant]?.version == raster.surface.tiles[distant]?.version)
        let changed = TileCoord(x: 0, y: 0)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[changed]?.storage === raster.surface.tiles[changed]?.storage)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[changed]?.storage === result.surface.tiles[changed]?.storage)
    }

    @Test func definePatternPersistsWordsAndFillsWithoutByteRounding() throws {
        struct LegacyPreset: Codable {
            var id: UUID
            var name: String
            var width: Int
            var height: Int
            var rgba8: Data
        }
        let size = IntSize(width: 3, height: 1)
        let source = SIMD4<UInt16>(53523, 5137, 29023, 41287)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(x: 1, y: 0, width: 1, height: 1)) { _, _ in source }
        let editor = EditorSession(document: Document(size: size, pixelFormat: .rgba16u,
                                   layers: [Layer(name: "Source", content: .pixels(raster))]), name: "Define", app: AppModel())
        var coverage = GrayBuffer(size: size)
        coverage[1, 0] = 123
        editor.setSelection(Selection(mask: coverage), name: "Select")
        let defaults = TestDefaults.make("tests.exactPattern")
        let pattern = try #require(editor.definePattern(named: "Words", into: PatternPresetStore(defaults: defaults)))
        let persisted = try #require(PatternPresetStore(defaults: defaults).selectedPattern)
        #expect(pattern == persisted)
        let legacy = try JSONDecoder().decode(LegacyPreset.self, from: JSONEncoder().encode(pattern))
        #expect(legacy.rgba8 == pattern.rgba8)
        let legacyRoundTrip = try JSONDecoder().decode(Pattern.self, from: JSONEncoder().encode(legacy))
        #expect(legacyRoundTrip.rgba16 == nil)

        let target = EditorSession(document: Document(size: size, pixelFormat: .rgba16u, background: nil), name: "Fill", app: AppModel())
        target.fillSelection(with: persisted, opacity: 0.632)
        let alpha = (Double(source.w) * 123 / 255).rounded() / 65535
        let expected = SIMD4(source.x, source.y, source.z, Exact16ResamplingReference.code(alpha * Double(Float(0.632))))
        let actual = try #require(target.document.activeLayer?.raster?.exact16Pixel(at: .zero))
        for c in 0..<4 { #expect(abs(Int(actual[c]) - Int(expected[c])) <= 1) }
        target.undo()
        #expect(target.document.activeLayer?.raster?.exact16Pixel(at: .zero) == .zero)
        target.redo()
        #expect(target.document.activeLayer?.raster?.exact16Pixel(at: .zero) == actual)
    }

    @Test func stampWorkerDrainsBeforeTrimAndUndoKeepsBothActions() throws {
        let size = IntSize(width: 24, height: 24)
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba16u, background: nil), name: "Stamp", app: AppModel())
        session.setActiveTool(.patternStamp)
        session.options.paint.patternStamp = BrushSettings(diameter: 6, hardness: 1)
        session.options.paint.patternStamp.opacity = 0.623
        session.options.paint.patternStampAligned = false
        let preset = try #require(session.paintPattern)
        let event = ToolEvent(location: CGPoint(x: 11.5, y: 10.5))
        session.activeTool.mouseDown(event, session)
        session.activeTool.mouseUp(event, session)
        session.trimTransparent()
        #expect(session.history.current.name == "Trim")
        #expect(session.document.size.width < size.width)
        session.undo()
        #expect(session.document.size == size)
        let color = preset.exactPremultipliedPixel(atX: 0, y: 0)
        let expected = Exact16ResamplingReference.encoded(SIMD4<Double>(color) * Double(Float(0.623)))
        let point = IntPoint(x: 11, y: 10)
        let actual = try #require(session.document.activeLayer?.raster?.exact16Pixel(at: point))
        for c in 0..<4 { #expect(abs(Int(actual[c]) - Int(expected[c])) <= 1) }
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: point) == .zero)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: point) == actual)
        session.redo()
        #expect(session.history.current.name == "Trim")
    }

}
