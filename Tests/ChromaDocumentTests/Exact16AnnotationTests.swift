import ChromaCore
import ChromaTools
import CoreGraphics
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16AnnotationTests {
    @Test func artboardAdoptsAndMovesExactPixelsAndWordMask() throws {
        let session = fixture()
        let id = try #require(session.document.activeLayerID)
        let layer = try #require(session.document.activeLayer)
        let point = IntPoint(x: 34, y: 41)
        let tile = try #require(layer.raster?.surface.tiles[.init(x: 0, y: 0)])
        let words = try #require(layer.mask?.wordBuffer)
        #expect(session.observedToolUnavailableReason(.artboard) == nil)
        session.setActiveTool(.artboard)
        let tool = session.activeTool
        #expect(tool.id == .artboard)
        let start = ToolEvent(location: CGPoint(x: 20, y: 20))
        let end = ToolEvent(location: CGPoint(x: 75, y: 75))
        tool.mouseDown(start, session)
        tool.mouseDragged(end, session)
        tool.mouseUp(end, session)
        let board = try #require(session.document.activeLayer?.artboard)
        #expect(board.rect == IntRect(x: 20, y: 20, width: 55, height: 55))
        #expect(session.document.activeLayer?.children?.map(\.id) == [id])

        let from = ToolEvent(location: CGPoint(x: 45, y: 47))
        let to = ToolEvent(location: CGPoint(x: 60, y: 56))
        tool.mouseDown(from, session)
        tool.mouseDragged(to, session)
        tool.mouseUp(to, session)
        let moved = try #require(session.document.layer(id))
        let shift = IntPoint(x: 15, y: 9)
        #expect(session.document.activeLayer?.artboard?.rect == board.rect.offset(by: shift))
        #expect(moved.raster?.exact16Pixel(at: point + shift) == layer.raster?.exact16Pixel(at: point))
        #expect(moved.raster?.exact16Pixel(at: point + shift + .init(x: 1, y: 0)) == SIMD4(33001, 59003, 61009, 0))
        #expect(moved.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage === tile.storage)
        #expect(moved.raster?.surface.tiles[.init(x: 0, y: 0)]?.version == tile.version)
        #expect(moved.mask?.origin == (layer.mask?.origin ?? .zero) + shift)
        #expect(moved.mask?.wordBuffer == words)
        session.undo()
        #expect(session.document.layer(id)?.raster?.exact16Pixel(at: point) == layer.raster?.exact16Pixel(at: point))
        #expect(session.document.layer(id)?.mask?.origin == layer.mask?.origin)
        session.redo()
        #expect(session.document.layer(id)?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage === tile.storage)
        #expect(session.document.layer(id)?.mask?.wordBuffer == words)
    }

    @Test func sliceCreationAndSelectionKeepNativePlanes() throws {
        let session = fixture()
        let original = try #require(session.document.activeLayer)
        let tile = try #require(original.raster?.surface.tiles[.init(x: 0, y: 0)])
        #expect(session.observedToolUnavailableReason(.slice) == nil)
        #expect(session.observedToolUnavailableReason(.sliceSelect) == nil)
        session.setActiveTool(.slice)
        let from = ToolEvent(location: CGPoint(x: 18, y: 23))
        let to = ToolEvent(location: CGPoint(x: 75, y: 84))
        session.activeTool.mouseDown(from, session)
        session.activeTool.mouseDragged(to, session)
        session.activeTool.mouseUp(to, session)
        let slice = try #require(session.document.slices.first)
        #expect(slice.rect == IntRect(x: 18, y: 23, width: 57, height: 61))
        session.setActiveTool(.sliceSelect)
        let start = ToolEvent(location: CGPoint(x: 45, y: 51))
        let end = ToolEvent(location: CGPoint(x: 51, y: 49))
        session.activeTool.mouseDown(start, session)
        session.activeTool.mouseDragged(end, session)
        session.activeTool.mouseUp(end, session)
        #expect(session.document.slices.first?.rect == slice.rect.offset(by: .init(x: 6, y: -2)))
        session.undo()
        #expect(session.document.slices.first == slice)
        session.undo()
        #expect(session.document.slices.isEmpty)
        session.redo()
        session.redo()
        #expect(session.document.slices.first?.rect == slice.rect.offset(by: .init(x: 6, y: -2)))
        #expect(session.document.activeLayer?.mask?.wordBuffer == original.mask?.wordBuffer)
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.storage === tile.storage)
        #expect(session.document.activeLayer?.raster?.surface.tiles[.init(x: 0, y: 0)]?.version == tile.version)
    }

    private func fixture() -> EditorSession {
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(x: 34, y: 41, width: 2, height: 1)) { point, _ in
            SIMD4(33001, 59003, 61009, point.x == 34 ? 3 : 0)
        }
        var layer = Layer(name: "Native Words", content: .pixels(raster))
        let maskSize = IntSize(width: 2, height: 1)
        var mask = LayerMask(size: .zero, origin: .init(x: 34, y: 41))
        mask.setWordBuffer(GrayMask16(size: maskSize, data: [613, 61271]))
        layer.mask = mask
        let document = Document(size: .init(width: 120, height: 120), pixelFormat: .rgba16f, layers: [layer])
        let session = EditorSession(document: document, name: "Exact Annotations", app: AppModel())
        session.viewport = Viewport(zoom: 1, center: CGPoint(x: 60, y: 60))
        return session
    }
}
