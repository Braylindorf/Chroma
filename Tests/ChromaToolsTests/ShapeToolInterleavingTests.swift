import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Foundation
import Testing

/// Shape tools with realistic sizes and other commands interleaved with the drag.
@Suite(.serialized) @MainActor struct ShapeToolInterleavingTests {
    func event(_ x: Double, _ y: Double, _ mods: ToolModifiers = []) -> ToolEvent {
        ToolEvent(location: CGPoint(x: x, y: y), viewLocation: CGPoint(x: x, y: y), modifiers: mods)
    }

    /// Lets queued main-queue work (preview deliveries) run until `done` holds.
    func settle(_ done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) }
    }

    func raster(_ ctx: VectorMockContext, _ id: LayerID?) -> RasterContent? {
        guard let id, case .shape(_, let r)? = ctx.document.layer(id)?.content else { return nil }
        return r
    }

    @Test(arguments: [false, true])
    func rejectedPreviewCannotStrandRelease(replaced: Bool) async throws {
        let ctx = VectorMockContext(size: IntSize(width: 640, height: 480))
        ctx.supportsDeferredBrushCommit = true
        let tool = ShapeTool(id: .rectangle)
        var capturedRevision = false
        ctx.onRevisionRead = { capturedRevision = true }
        tool.mouseDown(event(20, 20), ctx)
        tool.mouseDragged(event(420, 320), ctx)
        try #require(capturedRevision)
        let id = try #require(ctx.document.activeLayerID)
        // Deliver the preview against a different format, then restore the format before release.
        ctx.document.pixelFormat = .rgba16u
        let (reads, signal) = AsyncStream<Void>.makeStream()
        ctx.onRevisionRead = { signal.yield() }
        for await _ in reads { break }
        ctx.onRevisionRead = nil
        ctx.document.pixelFormat = .rgba8
        try #require(raster(ctx, id)?.surface.tiles.isEmpty == true)
        if replaced {
            ctx.document.updateLayer(id) { layer in
                if case .shape(var shape, let pixels) = layer.content {
                    shape.rect.origin.x += 1
                    layer.content = .shape(shape, rendered: pixels)
                }
            }
        }
        tool.mouseUp(event(420, 320), ctx)
        #expect(!tool.hasPendingState, "Release waited for a preview that was already discarded")
        tool.commitPending(ctx)
        #expect(!tool.hasPendingState)
        #expect(ctx.commits.count == (replaced ? 0 : 1))
        if replaced { #expect(ctx.document.layer(id)?.shapeContent?.rect.origin.x == 21) }
        else { #expect(raster(ctx, id)?.opaqueBounds() == IntRect(x: 20, y: 20, width: 400, height: 300)) }

        tool.mouseDown(event(30, 30), ctx)
        tool.mouseDragged(event(70, 50), ctx)
        tool.mouseUp(event(70, 50), ctx)
        #expect(ctx.document.activeLayerID != id)
        #expect(raster(ctx, ctx.document.activeLayerID)?.opaqueBounds() == IntRect(x: 30, y: 30, width: 40, height: 20))
        #expect(ctx.commits.count == (replaced ? 1 : 2))
    }

    /// The drag updates the shape's geometry immediately. Rendered pixels arrive from the worker.
    @Test func dragEventsDoNotRasterizeOnTheMainThread() async throws {
        let ctx = VectorMockContext(size: IntSize(width: 3000, height: 2000))
        let tool = try #require(VectorTools.make(.rectangle))
        tool.mouseDown(event(500, 500), ctx)
        tool.mouseDragged(event(2500, 1500), ctx)
        let id = ctx.document.activeLayerID
        guard case .shape(let shape, let pixels)? = ctx.document.activeLayer?.content else { Issue.record("no shape layer"); return }
        #expect(shape.rect == CGRect(x: 500, y: 500, width: 2000, height: 1000))
        #expect(pixels.surface.tiles.isEmpty, "the drag event must not have rendered the shape")
        try await settle { raster(ctx, id)?.surface.tiles.isEmpty == false }
        #expect(raster(ctx, id)?.opaqueBounds() == IntRect(x: 500, y: 500, width: 2000, height: 1000))

        tool.mouseDragged(event(1500, 1500), ctx)
        tool.mouseUp(event(1500, 1500), ctx)
        #expect(ctx.commits == ["Rectangle Tool"])
        let final = try #require(raster(ctx, id))
        #expect(final.opaqueBounds() == IntRect(x: 500, y: 500, width: 1000, height: 1000))
        // A preview still in flight for an earlier event must not land after the commit.
        try await Task.sleep(for: .milliseconds(100))
        #expect(raster(ctx, id)?.opaqueBounds() == IntRect(x: 500, y: 500, width: 1000, height: 1000))
        #expect(ctx.document.layer(try #require(id))?.shapeContent?.rect == CGRect(x: 500, y: 500, width: 1000, height: 1000))
    }

    /// Each render of a canvas-sized ellipse takes longer than an event, and the pixels still follow the drag.
    @Test func pixelsFollowAPointerThatNeverRests() async throws {
        let ctx = VectorMockContext(size: IntSize(width: 6000, height: 6000))
        let tool = try #require(VectorTools.make(.ellipse))
        tool.mouseDown(event(0, 0), ctx)
        var x = 5000.0
        tool.mouseDragged(event(x, 5900), ctx)
        let id = ctx.document.activeLayerID
        for _ in 0..<4000 where raster(ctx, id)?.surface.tiles.isEmpty != false {
            x += 0.25
            tool.mouseDragged(event(x, 5900), ctx)
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(raster(ctx, id)?.surface.tiles.isEmpty == false)
        tool.mouseUp(event(5000, 5900), ctx)
        #expect(raster(ctx, id)?.opaqueBounds() == IntRect(x: 0, y: 0, width: 5000, height: 5900))
    }

    /// Bug: deleting the preview layer mid-drag (a command run during the gesture) left the tool writing
    /// to a missing layer and committing an empty "Rectangle Tool" step on mouse-up.
    @Test func deletingThePreviewLayerMidDragEndsTheGesture() throws {
        let ctx = VectorMockContext()
        let before = ctx.document.layers.count
        let tool = try #require(VectorTools.make(.rectangle))
        tool.mouseDown(event(10, 10), ctx)
        tool.mouseDragged(event(60, 60), ctx)
        let id = try #require(ctx.document.activeLayerID)
        ctx.document.removeLayer(id)
        ctx.commit("Delete Layer")
        tool.mouseDragged(event(80, 80), ctx)
        #expect(!tool.hasPendingState)
        tool.mouseUp(event(90, 90), ctx)
        #expect(ctx.commits == ["Delete Layer"])
        #expect(ctx.document.layers.count == before)
        #expect(ctx.document.layer(id) == nil)
    }

    /// The preview blanks when the drag collapses, so releasing there must not bring the last shape back.
    @Test(arguments: [ToolID.rectangle, .ellipse, .polygon, .line])
    func draggingBackToTheStartCreatesNothing(_ id: ToolID) throws {
        for release in [true, false] {
            let ctx = VectorMockContext()
            let before = ctx.document
            let tool = try #require(VectorTools.make(id))
            tool.mouseDown(event(10, 10), ctx)
            tool.mouseDragged(event(60, 50), ctx)
            #expect(ctx.document.layers.count == before.layers.count + 1)
            tool.mouseDragged(event(10, 10), ctx)
            if release { tool.mouseUp(event(10, 10), ctx) } else { tool.commitPending(ctx) }
            #expect(ctx.commits.isEmpty)
            #expect(ctx.document.layers.map(\.id) == before.layers.map(\.id))
            #expect(ctx.document.activeLayerID == before.activeLayerID)
            #expect(!tool.hasPendingState)
        }
    }

    /// Growing again after a collapse still makes the shape.
    @Test func aDragThatGrowsAgainAfterCollapsingCreatesTheShape() throws {
        let ctx = VectorMockContext()
        let tool = try #require(VectorTools.make(.rectangle))
        tool.mouseDown(event(10, 10), ctx)
        for x in [60.0, 10, 40] { tool.mouseDragged(event(x, x), ctx) }
        tool.mouseUp(event(40, 40), ctx)
        #expect(ctx.commits == ["Rectangle Tool"])
        #expect(raster(ctx, ctx.document.activeLayerID)?.opaqueBounds() == IntRect(x: 10, y: 10, width: 30, height: 30))
    }

    /// Selecting a layer mid-drag records the document without history; Escape still removes the preview.
    @Test func escapeAfterAHistoryFreeChangeStillRemovesThePreview() throws {
        let ctx = VectorMockContext()
        let before = ctx.document.layers.count
        let tool = try #require(VectorTools.make(.ellipse))
        tool.mouseDown(event(10, 10), ctx)
        tool.mouseDragged(event(60, 60), ctx)
        ctx.modifyWithoutHistory { d in d.setActiveLayer(d.layers.first?.id) }
        #expect(tool.keyDown(.escape, modifiers: [], ctx))
        #expect(ctx.document.layers.count == before)
        #expect(ctx.committedDocument.layers.count == before)
        #expect(ctx.commits.isEmpty)
    }

    /// commitPending (what saving or another command runs first) commits the shape with its final pixels.
    @Test func commitPendingRendersTheFinalShape() throws {
        let ctx = VectorMockContext()
        let tool = try #require(VectorTools.make(.rectangle))
        tool.mouseDown(event(10, 10), ctx)
        tool.mouseDragged(event(50, 40), ctx)
        tool.commitPending(ctx)
        #expect(ctx.commits == ["Rectangle Tool"])
        #expect(raster(ctx, ctx.document.activeLayerID)?.opaqueBounds() == IntRect(x: 10, y: 10, width: 40, height: 30))
        #expect(!tool.hasPendingState)
        tool.mouseUp(event(70, 70), ctx)
        #expect(ctx.commits == ["Rectangle Tool"])
    }

    /// Modifier changes mid-drag re-shape the preview; a zero-size drag creates nothing; 16-bit works.
    @Test func modifiersZeroSizeAndSixteenBit() throws {
        let ctx = VectorMockContext()
        ctx.document = Document(size: IntSize(width: 200, height: 200), pixelFormat: .rgba16f, background: .white)
        let tool = try #require(VectorTools.make(.rectangle))
        tool.mouseDown(event(20, 20), ctx)
        tool.mouseDragged(event(80, 50), ctx)
        tool.modifiersChanged([.shift], ctx)
        #expect(ctx.document.activeLayer?.shapeContent?.rect == CGRect(x: 20, y: 20, width: 60, height: 60))
        tool.mouseUp(event(80, 50, [.shift]), ctx)
        let r = try #require(raster(ctx, ctx.document.activeLayerID))
        #expect(r.surface.format == .rgba16f)
        #expect(r.opaqueBounds() == IntRect(x: 20, y: 20, width: 60, height: 60))

        let layers = ctx.document.layers.count
        tool.mouseDown(event(100, 100), ctx)
        tool.mouseDragged(event(100.2, 100.3), ctx)
        tool.mouseUp(event(100.2, 100.3), ctx)
        #expect(ctx.document.layers.count == layers)
        #expect(ctx.commits == ["Rectangle Tool"])
    }
}
