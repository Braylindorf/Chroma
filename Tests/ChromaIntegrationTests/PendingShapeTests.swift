import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct PendingShapeTests {
    private func session(_ tool: ToolID = .rectangle, format: PixelFormat = .rgba8) -> EditorSession {
        let defaults = TestDefaults.make("pending-shape")
        let document = Document(size: .init(width: 640, height: 480), pixelFormat: format)
        let session = EditorSession(document: document, name: "Shapes", app: AppModel(swatchDefaults: defaults),
                                    viewDefaults: defaults)
        session.setActiveTool(tool)
        return session
    }

    private let start = ToolEvent(location: CGPoint(x: 20, y: 20))
    private let end = ToolEvent(location: CGPoint(x: 420, y: 320))

    private func checkPixels(_ document: Document, shape: ShapeContent) throws {
        guard case .shape(let actual, let raster) = document.activeLayer?.content else {
            Issue.record("Missing shape")
            return
        }
        #expect(actual == shape)
        let reference = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: document.pixelFormat)
        #expect(raster.offset == reference.offset)
        #expect(raster.surface.format == reference.surface.format)
        #expect(raster.surface.tiles.keys == reference.surface.tiles.keys)
        for (key, tile) in reference.surface.tiles {
            let other = try #require(raster.surface.tiles[key])
            let identical = tile.withUnsafeBytes { bytes in other.withUnsafeBytes { bytes.elementsEqual($0) } }
            #expect(identical)
        }
    }

    @Test func smallReleaseCommitsInsideMouseUp() {
        let s = session()
        let small = ToolEvent(location: CGPoint(x: 100, y: 100))
        s.activeTool.mouseDown(start, s)
        s.activeTool.mouseDragged(small, s)
        s.activeTool.mouseUp(small, s)
        #expect(!s.activeTool.hasPendingState)
        #expect(s.history.entries.count == 2)
        #expect(s.committedDocument.activeLayer?.raster?.pixel(atDocument: .init(x: 60, y: 60)).w == 1)
    }

    // Holding the main actor across the drag and release prevents even a fast worker from delivering early.
    @Test(arguments: [ToolID.rectangle, .ellipse, .polygon, .line], [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f])
    func largeReleaseWaitsForThePreview(tool: ToolID, format: PixelFormat) async throws {
        let s = session(tool, format: format)
        var invalidations = 0
        let (updates, signal) = AsyncStream<Void>.makeStream()
        s.onInvalidate = { _ in invalidations += 1; signal.yield() }
        s.activeTool.mouseDown(start, s)
        s.activeTool.mouseDragged(end, s)
        guard case .shape(let shape, _) = s.document.activeLayer?.content else { Issue.record("Missing preview"); return }
        s.activeTool.mouseUp(end, s)
        try #require(s.activeTool.hasPendingState, "Mouse-up rasterized and committed before preview delivery")
        #expect(s.history.entries.count == 1)
        #expect(s.activeTool.overlay(s).isEmpty)
        #expect(invalidations == 0)
        for await _ in updates { break }
        #expect(!s.activeTool.hasPendingState)
        #expect(invalidations == 1)
        #expect(s.history.entries.count == 2)
        try checkPixels(s.committedDocument, shape: shape)
        s.undo()
        #expect(s.document.layers.count == 1)
        s.redo()
        try checkPixels(s.document, shape: shape)
    }

    @Test(arguments: [false, true], [false, true])
    func releaseAfterPreviewOrCollapse(delivered: Bool, collapse: Bool) async {
        let s = session()
        let (updates, signal) = AsyncStream<Void>.makeStream()
        var count = 0
        s.onInvalidate = { _ in count += 1; signal.yield() }
        s.activeTool.mouseDown(start, s)
        s.activeTool.mouseDragged(end, s)
        if delivered { for await _ in updates { break } }
        let preview = s.document.activeLayer?.raster?.surface.tiles.mapValues(\.version)
        s.activeTool.mouseUp(collapse ? start : end, s)
        if delivered && !collapse {
            #expect(s.committedDocument.activeLayer?.raster?.surface.tiles.mapValues(\.version) == preview)
        }
        if !delivered && !collapse { s.endPendingToolEdits() }
        #expect(!s.activeTool.hasPendingState)
        #expect(s.document.layers.count == (collapse ? 1 : 2))
        #expect(s.history.entries.count == (collapse ? 1 : 2))
        if !collapse { #expect(count == 1) }
    }

    @Test(arguments: ["layer", "shape", "format", "revision"])
    func staleReleaseCannotOverwriteAnotherEdit(_ change: String) throws {
        let s = session()
        s.activeTool.mouseDown(start, s)
        s.activeTool.mouseUp(end, s)
        try #require(s.activeTool.hasPendingState)
        let id = try #require(s.document.activeLayerID)
        // Bypass command settlement to exercise the worker's independent publication guard.
        switch change {
        case "layer": s.document.removeLayer(id)
        case "shape":
            s.document.updateLayer(id) { layer in
                if case .shape(var shape, let raster) = layer.content {
                    shape.rect.origin.x += 1
                    layer.content = .shape(shape, rendered: raster)
                }
            }
        case "format": s.document.pixelFormat = .rgba16u
        default: s.commit("Replacement")
        }
        let revision = s.documentRevision
        s.endPendingToolEdits()
        #expect(!s.activeTool.hasPendingState)
        #expect(s.documentRevision == revision)
        #expect(!s.history.entries.contains { $0.name == "Rectangle Tool" })
    }

    @Test(arguments: ["undo", "redo", "save", "delete", "escape", "switch", "disclosure", "live disclosure", "press"])
    func commandDuringRelease(_ command: String) async throws {
        let s = session()
        let original = try #require(s.document.activeLayerID)
        s.newGroup()
        let group = try #require(s.document.activeLayerID)
        s.selectLayer(original)
        if command == "redo" { s.newLayer(); s.undo() }
        let tool = s.activeTool
        tool.mouseDown(start, s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 500, y: 420)), s)
        if command == "live disclosure" {
            tool.mouseDragged(end, s)
            s.setGroupDisclosure(group, expanded: false)
        }
        tool.mouseUp(end, s)
        try #require(tool.hasPendingState)
        guard case .shape(let shape, _) = s.document.activeLayer?.content else { Issue.record("Missing preview"); return }
        #expect(shape.rect == CGRect(x: 20, y: 20, width: 400, height: 300))
        let id = try #require(s.document.activeLayerID)
        switch command {
        case "undo":
            s.undo()
            #expect(s.document.layer(id) == nil)
            s.redo()
        case "redo": s.redo()
        case "save": try checkPixels(savedPendingDocument(s), shape: shape)
        case "delete":
            s.deleteLayers([id])
            #expect(s.document.layer(id) == nil)
            s.undo()
        case "escape": #expect(tool.keyDown(.escape, modifiers: [], s))
        case "switch": s.setActiveTool(.brush)
        case "disclosure": s.setGroupDisclosure(group, expanded: false)
        case "live disclosure": s.endPendingToolEdits()
        default:
            tool.mouseDown(start, s)
            #expect(s.history.current.name == "Rectangle Tool")
            tool.mouseUp(end, s)
            s.endPendingToolEdits()
            #expect(s.document.activeLayerID != id)
            s.undo()
        }
        // Deliver callbacks enqueued before the command drained the worker.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(!tool.hasPendingState)
        #expect(s.document.activeLayerID == id)
        #expect(s.history.entries.filter { $0.name == "Rectangle Tool" }.count == (command == "press" ? 2 : 1))
        try checkPixels(s.committedDocument, shape: shape)
    }
}

/// Use the Save snapshot boundary and the native writer without adding a test file to Recent Documents.
@MainActor func savedPendingDocument(_ session: EditorSession) throws -> Document {
    session.endPendingToolEdits()
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
    defer { try? FileManager.default.removeItem(at: url) }
    try DocumentIO.writeNative(session.committedDocument, to: url)
    return try DocumentIO.read(from: url)
}
