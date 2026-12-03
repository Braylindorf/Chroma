import ChromaCore
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16VectorRasterTests {
    private let color = RGBA(r: 0.94137, g: 0.58373, b: 0.12723, a: 0.02349)
    private let second = RGBA(r: 0.13111, g: 0.95741, b: 0.67319, a: 0.48113)

    @Test func textAuthoringAndEditingKeepExactCacheWords() throws {
        let session = makeSession()
        #expect(session.observedToolUnavailableReason(.text) == nil)
        session.setActiveTool(.text)
        let e = ToolEvent(location: CGPoint(x: 12, y: 8))
        session.activeTool.mouseDown(e, session)
        session.activeTool.mouseUp(e, session)
        let id = try #require(session.textEditingLayerID)
        guard case .text(var text, _)? = session.document.layer(id)?.content else {
            Issue.record("The Type tool did not create a text layer.")
            return
        }
        text.fontName = "HelveticaNeue-Bold"
        text.fontSize = 44
        text.string = "H"
        text.color = color
        text.antialiased = false
        session.updateText(id, text, commit: "Type Layer")
        session.endTextEditing(commit: true)
        let original = try #require(session.document.layer(id)?.raster)
        let bounds = try #require(original.contentBounds())
        let visiblePoint = (bounds.minY..<bounds.maxY).lazy.compactMap { y in
            (bounds.minX..<bounds.maxX).first { x in
                (original.exact16Pixel(at: .init(x: x, y: y))?.w ?? 0) > 0
            }.map { IntPoint(x: $0, y: y) }
        }.first
        let visible = try #require(visiblePoint)
        try verify(original, at: visible, color: color)
        #expect(original.exact16Pixel(at: .init(x: bounds.minX - 1, y: bounds.minY)) == .zero)
        let tile = TileCoord(x: 0, y: 0)
        var recolored = text
        recolored.color = second
        session.updateTextLive(id, recolored)
        try verify(try #require(session.document.layer(id)?.raster), at: visible, color: second)
        session.updateTextLive(id, text)
        #expect(session.document.layer(id)?.raster?.surface.tiles[tile]?.storage === original.surface.tiles[tile]?.storage)
        #expect(session.document.layer(id)?.raster?.surface.tiles[tile]?.version == original.surface.tiles[tile]?.version)
        session.updateText(id, recolored, commit: "Type Color")
        let after = try #require(session.document.layer(id)?.raster)
        try verify(after, at: visible, color: second)
        session.undo()
        #expect(session.document.layer(id)?.raster?.surface.tiles[tile]?.storage === original.surface.tiles[tile]?.storage)
        session.redo()
        #expect(session.document.layer(id)?.raster?.surface.tiles[tile]?.storage === after.surface.tiles[tile]?.storage)
    }

    @Test func shapeToolAndEditedFillEncodeStraightColorOnce() throws {
        let session = makeSession()
        session.options.vector.fillEnabled = true
        session.options.vector.fillColor = color
        session.options.vector.strokeEnabled = false
        let start = ToolEvent(location: CGPoint(x: 14, y: 10), modifiers: .control)
        let end = ToolEvent(location: CGPoint(x: 72, y: 49), modifiers: .control)
        #expect(session.observedToolUnavailableReason(.rectangle) == nil)
        session.setActiveTool(.rectangle)
        session.activeTool.mouseDown(start, session)
        session.activeTool.mouseDragged(end, session)
        session.activeTool.mouseUp(end, session)
        let layer = try #require(session.document.activeLayer)
        let original = try #require(layer.raster)
        guard case .shape(var shape, _) = layer.content else {
            Issue.record("The Rectangle tool did not create a shape layer.")
            return
        }
        let point = IntPoint(x: 20, y: 18)
        try verify(original, at: point, color: color)
        #expect(original.exact16Pixel(at: .init(x: 13, y: 18)) == .zero)
        shape.fill = second
        session.updateShape(layer.id, shape, commit: nil)
        try verify(try #require(session.document.activeLayer?.raster), at: point, color: second)
        shape.fill = color
        session.updateShape(layer.id, shape, commit: nil)
        let tile = TileCoord(x: 0, y: 0)
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === original.surface.tiles[tile]?.storage)
        shape.fill = second
        session.updateShape(layer.id, shape, commit: "Shape Fill")
        let after = try #require(session.document.activeLayer?.raster)
        session.undo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === original.surface.tiles[tile]?.storage)
        session.redo()
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === after.surface.tiles[tile]?.storage)
        #expect(session.availability.rasterize == nil)
        session.rasterizeLayer(layer.id)
        #expect(session.document.activeLayer?.kind == .pixels)
        #expect(session.document.activeLayer?.raster?.surface.tiles[tile]?.storage === after.surface.tiles[tile]?.storage)
        session.undo()
        #expect(session.document.activeLayer?.kind == .shape)
    }

    private func verify(_ raster: RasterContent, at point: IntPoint, color: RGBA) throws {
        #expect(raster.surface.format == .rgba16u)
        let actual = try #require(raster.exact16Pixel(at: point))
        let expected = SIMD4<Double>(color.simd)
        for c in 0..<4 {
            #expect(abs(Int(actual[c]) - Int(Exact16ResamplingReference.code(expected[c]))) <= 1, "\(point), channel \(c)")
        }
    }

    private func makeSession() -> EditorSession {
        let document = Document(size: .init(width: 160, height: 110), pixelFormat: .rgba16u)
        return EditorSession(document: document, name: "Exact Vector", app: AppModel())
    }
}
