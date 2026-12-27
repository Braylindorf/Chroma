import ChromaCore
@testable import ChromaTools
import CoreGraphics
import Testing

/// A tool context that hosts snapping (the UI's `EditorSession` does the same through `SnapContext`).
@MainActor
final class SnapTestContext: ToolContext, SnapContext {
    var document: Document
    private(set) var committedDocument: Document
    var foregroundColor = RGBA.black
    var backgroundColor = RGBA.white
    var options = ToolOptions()
    var viewport: Viewport
    var viewSize: CGSize
    var paintTarget: PaintTarget = .pixels
    var snapSettings = SnapSettings()
    var guidesVisible = true
    private(set) var commits: [String] = []
    private var tools: [ToolID: any Tool] = [:]

    init(_ document: Document, zoom: Double = 1) {
        self.document = document
        committedDocument = document
        viewport = Viewport(zoom: zoom, center: CGPoint(x: Double(document.size.width) / 2, y: Double(document.size.height) / 2))
        viewSize = document.size.cgSize
    }

    func commit(_ actionName: String) { commits.append(actionName); committedDocument = document }
    func revert() { document = committedDocument }
    func invalidate(_ documentRect: IntRect?) {}
    /// Called on every overlay invalidation, as the canvas redraws then (reads the tool's feedback at that moment).
    var onOverlay: (() -> Void)?
    func invalidateOverlay() { onOverlay?() }
    func compositeImage() -> PixelBuffer { PixelBuffer(size: document.size) }
    func beginTextEditing(layerID: LayerID) {}
    func showMessage(_ text: String) {}
    func selectTool(_ id: ToolID) {}
    func tool(for id: ToolID) -> any Tool {
        if let t = tools[id] { return t }
        let t = ToolFactory.make(id)
        tools[id] = t
        return t
    }
}

@MainActor
private func box(_ name: String, _ rect: IntRect) -> Layer {
    Layer.pixels(name, buffer: PixelBuffer(width: rect.width, height: rect.height, fill: .black), at: rect.origin)
}

/// A 400 × 300 canvas with an empty base layer, a box at (40, 40, 60 × 60) and a box at (250, 120, 50 × 50).
@MainActor
private func twoBoxes() -> (Document, LayerID, LayerID) {
    var doc = Document(size: IntSize(width: 400, height: 300))
    let a = box("A", IntRect(x: 40, y: 40, width: 60, height: 60))
    let b = box("B", IntRect(x: 250, y: 120, width: 50, height: 50))
    doc.insert(a, above: doc.activeLayerID)
    doc.insert(b, above: a.id)
    doc.setActiveLayer(a.id)
    return (doc, a.id, b.id)
}

@MainActor
private func drag(_ tool: any Tool, _ ctx: any ToolContext, from a: CGPoint, to b: CGPoint, mods: ToolModifiers = []) {
    tool.mouseDown(pointer(a.x, a.y, mods), ctx)
    for i in 1...10 {
        let t = Double(i) / 10
        tool.mouseDragged(pointer(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, mods), ctx)
    }
    tool.mouseUp(pointer(b.x, b.y, mods), ctx)
}

@MainActor
@Suite struct SnapperTests {
    @Test func snapsRectEdgesToDocumentWithinThreshold() {
        let doc = Document(size: IntSize(width: 400, height: 300))
        let s = Snapper(document: doc, settings: SnapSettings(), excluding: [], guidesVisible: true)
        // Left edge 4 px from the canvas edge at 100%: pulled onto it.
        #expect(s.offset(for: CGRect(x: 4, y: 100, width: 50, height: 20), zoom: 1) == CGPoint(x: -4, y: 0))
        // 8 px away is outside the 6-pt threshold at 100%…
        #expect(s.offset(for: CGRect(x: 8, y: 100, width: 50, height: 20), zoom: 1).x == 0)
        // …but inside it at 50% zoom, where 6 pt covers 12 document px.
        #expect(s.offset(for: CGRect(x: 8, y: 100, width: 50, height: 20), zoom: 0.5).x == -8)
        // The center snaps to the canvas center.
        #expect(s.offset(for: CGRect(x: 172, y: 100, width: 50, height: 20), zoom: 1).x == 3)
    }

    @Test func layersAndGuidesAreTargetsOnlyWhenAllowed() {
        var (doc, a, _) = twoBoxes()
        doc.guides = [Guide(orientation: .vertical, position: 150)]
        let all = Snapper(document: doc, settings: SnapSettings(), excluding: [a], guidesVisible: true)
        #expect(all.xs.contains { $0.source == .guide && $0.value == 150 })
        #expect(all.xs.contains { $0.source == .layer && $0.value == 275 }, "B's center")
        #expect(!all.xs.contains { $0.source == .layer && $0.value == 40 }, "the moving layer A is excluded")
        let hiddenGuides = Snapper(document: doc, settings: SnapSettings(), excluding: [a], guidesVisible: false)
        #expect(!hiddenGuides.xs.contains { $0.source == .guide })
        var noLayers = SnapSettings(); noLayers.toLayers = false
        #expect(!Snapper(document: doc, settings: noLayers, excluding: [a], guidesVisible: true).xs.contains { $0.source == .layer })
        doc.updateLayer(doc.layers.last!.id) { $0.isVisible = false }
        let hiddenLayer = Snapper(document: doc, settings: SnapSettings(), excluding: [a], guidesVisible: true)
        #expect(!hiddenLayer.xs.contains { $0.source == .layer && $0.value == 275 }, "hidden layers don't attract")
    }

    @Test func layersThatAreNotDrawnAreNotTargets() {
        func targets(_ change: (inout Layer) -> Void, group: ((inout Layer) -> Void)? = nil, clippedTo: ((inout Layer) -> Void)? = nil) -> Bool {
            var doc = Document(size: IntSize(width: 200, height: 200), background: nil)
            var layer = box("Target", IntRect(x: 60, y: 60, width: 20, height: 20))
            change(&layer)
            if let clippedTo {
                var base = box("Base", IntRect(x: 100, y: 100, width: 20, height: 20))
                clippedTo(&base)
                layer.isClippingMask = true
                doc.layers = [base, layer]
            } else if let group {
                var parent = Layer.group("Group", children: [layer])
                group(&parent)
                doc.layers = [parent]
            } else {
                doc.layers = [layer]
            }
            let snapper = Snapper(document: doc, settings: SnapSettings(), excluding: [], guidesVisible: false)
            return snapper.offset(for: CGRect(x: 62, y: 150, width: 1, height: 1), zoom: 1).x == -2
        }
        var stroke = LayerStyle()
        stroke.stroke = StrokeEffect()
        stroke.stroke?.isEnabled = true
        #expect(targets { _ in })
        #expect(!targets { $0.opacity = 0 })
        #expect(!targets { $0.fillOpacity = 0 })
        #expect(targets { $0.fillOpacity = 0; $0.style = stroke }, "its effect is drawn")
        #expect(targets({ _ in }, group: { _ in }))
        #expect(!targets({ _ in }, group: { $0.opacity = 0 }))
        #expect(!targets({ _ in }, group: { $0.fillOpacity = 0 }))
        #expect(targets({ _ in }, clippedTo: { _ in }))
        #expect(!targets({ _ in }, clippedTo: { $0.isVisible = false }))
        #expect(!targets({ _ in }, clippedTo: { $0.fillOpacity = 0 }))
        #expect(targets({ _ in }, clippedTo: { $0.fillOpacity = 0; $0.blendsClippedLayersAsGroup = false }), "its clips don't take its Fill")
    }

    @Test func snapOffSnapsNothingButSmartGuidesStillMarkExactAlignment() {
        let (doc, a, _) = twoBoxes()
        var settings = SnapSettings(); settings.isEnabled = false
        let s = Snapper(document: doc, settings: settings, excluding: [a], guidesVisible: true)
        #expect(s.offset(for: CGRect(x: 248, y: 0, width: 10, height: 10), zoom: 1) == .zero)
        #expect(s.snap(CGPoint(x: 251, y: 3), zoom: 1) == CGPoint(x: 251, y: 3))
        let aligned = s.feedback(for: CGRect(x: 250, y: 10, width: 20, height: 20))
        #expect(aligned.lines.contains { $0.from.x == 250 && $0.to.x == 250 }, "left edges line up with B")
    }

    @Test func feedbackSpansAlignedObjectsAndMeasuresNeighbors() {
        let (doc, a, _) = twoBoxes()
        let s = Snapper(document: doc, settings: SnapSettings(), excluding: [a], guidesVisible: true)
        // A moved so its top edge lines up with B's top (y = 120), 100 px to B's left.
        let moving = CGRect(x: 90, y: 120, width: 60, height: 60)
        let f = s.feedback(for: moving)
        let top = f.lines.first { $0.from.y == 120 && $0.to.y == 120 }
        #expect(top != nil)
        #expect(top?.from.x == 90 && top?.to.x == 300, "the line runs from A's left edge to B's right edge")
        let gap = f.measurements.first { $0.from.y == $0.to.y }
        #expect(gap?.length == 100 && gap?.label == "100 px")
        #expect(gap?.from.x == 150 && gap?.to.x == 250)
    }

    @Test func boundsReadOnlyTheOutermostTiles() {
        // 6 × 6 tiles of content: the bounds come from the 20 perimeter tiles, not all 36.
        let full = box("Photo", IntRect(x: 0, y: 0, width: 1536, height: 1536))
        let before = SnapBoundsCache.scans
        #expect(SnapBoundsCache.bounds(of: full.raster!) == IntRect(x: 0, y: 0, width: 1536, height: 1536))
        #expect(SnapBoundsCache.scans - before == 20)
        // Sparse content: an empty-looking outer column must not decide the edge.
        var sparse = Layer.pixels("Sparse", buffer: PixelBuffer(width: 4, height: 4, fill: .black), at: IntPoint(x: 600, y: 10))
        sparse.withPixels { $0.write(PixelBuffer(width: 3, height: 3, fill: .black), atDocument: IntPoint(x: 20, y: 700)) }
        // An allocated but fully transparent tile far out (painted, then erased).
        sparse.withPixels { $0.write(PixelBuffer(width: 1, height: 1, fill: .black), atDocument: IntPoint(x: 1000, y: 1000)) }
        sparse.withPixels { $0.write(PixelBuffer(width: 1, height: 1, fill: .clear), atDocument: IntPoint(x: 1000, y: 1000)) }
        #expect(sparse.raster!.surface.tiles.count == 3)
        #expect(SnapBoundsCache.bounds(of: sparse.raster!) == IntRect(x: 20, y: 10, width: 584, height: 693))
    }

    @Test func boundsCacheScansEachTileVersionOnce() {
        let layer = box("Big", IntRect(x: 10, y: 20, width: 600, height: 300))
        let first = SnapBoundsCache.bounds(of: layer.raster!)
        #expect(first == IntRect(x: 10, y: 20, width: 600, height: 300))
        let scans = SnapBoundsCache.scans
        #expect(SnapBoundsCache.bounds(of: layer.raster!) == first)
        #expect(SnapBoundsCache.scans == scans, "a second query reads cached tile bounds")
        var edited = layer
        edited.withPixels { $0.write(PixelBuffer(width: 2, height: 2, fill: .black), atDocument: IntPoint(x: 700, y: 30)) }
        #expect(SnapBoundsCache.bounds(of: edited.raster!) == IntRect(x: 10, y: 20, width: 692, height: 300))
        #expect(SnapBoundsCache.scans > scans && SnapBoundsCache.scans <= scans + 2, "only the edited tiles are rescanned")
    }
}

@MainActor
@Suite struct SnapToolTests {
    @Test func moveToolSnapsLayerEdgeToNeighborAndControlDisables() {
        let (doc, a, _) = twoBoxes()
        let ctx = SnapTestContext(doc)
        let move = ctx.tool(for: .move)
        // A's right edge (100) dragged to 247, 3 px short of B's left edge (250).
        drag(move, ctx, from: CGPoint(x: 70, y: 70), to: CGPoint(x: 217, y: 70))
        #expect(ctx.document.layer(a)?.raster?.contentBounds()?.maxX == 250)
        #expect(ctx.commits == ["Move"])

        let ctx2 = SnapTestContext(doc)
        drag(ctx2.tool(for: .move), ctx2, from: CGPoint(x: 70, y: 70), to: CGPoint(x: 217, y: 70), mods: .control)
        #expect(ctx2.document.layer(a)?.raster?.contentBounds()?.maxX == 247, "⌃ turns snapping off")
    }

    @Test func moveToolReportsSmartGuidesWhileDragging() throws {
        let (doc, _, _) = twoBoxes()
        let ctx = SnapTestContext(doc)
        let move = ctx.tool(for: .move)
        move.mouseDown(pointer(70, 70), ctx)
        move.mouseDragged(pointer(70, 151), ctx)   // A's top (40 + 81 = 121) snaps to B's top (120)
        let feedback = try #require((move as? any SnapFeedbackProviding)?.snapFeedback)
        #expect(feedback.lines.contains { $0.from.y == 120 && $0.to.y == 120 })
        #expect(feedback.measurements.contains { $0.label == "150 px" }, "A (40…100) to B (250)")
        move.mouseUp(pointer(70, 151), ctx)
        #expect((move as? any SnapFeedbackProviding)?.snapFeedback == nil, "guides clear when the drag ends")
    }

    @Test func overlayRedrawSeesTheCurrentEventsGuides() {
        let (doc, _, _) = twoBoxes()
        let ctx = SnapTestContext(doc)
        let move = ctx.tool(for: .move)
        var drawn: SnapFeedback?
        ctx.onOverlay = { drawn = (move as? any SnapFeedbackProviding)?.snapFeedback }
        move.mouseDown(pointer(70, 70), ctx)
        move.mouseDragged(pointer(217, 70), ctx)   // snapped: A's right edge on B's left (250)
        #expect(drawn?.lines.contains { $0.from.x == 250 } == true, "the redraw for this event shows its alignment")
        move.mouseDragged(pointer(217, 70, .control), ctx)   // ⌃: unsnapped, edge at 247
        #expect(drawn?.lines.contains { $0.from.x == 250 } == false, "no stale line from the previous event")
        move.mouseUp(pointer(217, 70, .control), ctx)
    }

    @Test func freeTransformHandleSnapsToGuide() {
        var (doc, a, _) = twoBoxes()
        doc.guides = [Guide(orientation: .vertical, position: 160)]
        let ctx = SnapTestContext(doc)
        ctx.options.selection.interpolation = .nearestNeighbor
        SelectionTools.beginFreeTransform(ctx)
        let move = ctx.tool(for: .move)
        // Right-edge handle (100, 70) dragged to 157: lands on the guide at 160.
        drag(move, ctx, from: CGPoint(x: 100, y: 70), to: CGPoint(x: 157, y: 70))
        move.commitPending(ctx)
        #expect(ctx.document.layer(a)?.raster?.contentBounds()?.maxX == 160)
    }

    @Test func cropBoxEdgeSnapsToLayerEdge() {
        let (doc, _, _) = twoBoxes()
        let ctx = SnapTestContext(doc)
        ctx.options.selection.deleteCroppedPixels = false
        let crop = ctx.tool(for: .crop)
        // Drag the crop's right-edge handle (400, 150) to 302: snaps to B's right edge at 300.
        drag(crop, ctx, from: CGPoint(x: 400, y: 150), to: CGPoint(x: 302, y: 150))
        crop.commitPending(ctx)
        #expect(ctx.document.size.width == 300)
    }

    @Test func marqueeAndShapeCornersSnap() {
        let (doc, _, _) = twoBoxes()
        let ctx = SnapTestContext(doc)
        drag(ctx.tool(for: .rectangularMarquee), ctx, from: CGPoint(x: 42, y: 38), to: CGPoint(x: 297, y: 172))
        #expect(ctx.document.selection?.bounds == IntRect(x: 40, y: 40, width: 260, height: 130))

        let ctx2 = SnapTestContext(doc)
        drag(ctx2.tool(for: .rectangle), ctx2, from: CGPoint(x: 203, y: 4), to: CGPoint(x: 248, y: 118))
        guard case .shape(let shape, _)? = ctx2.document.activeLayer?.content else { Issue.record("no shape"); return }
        #expect(shape.rect == CGRect(x: 200, y: 0, width: 50, height: 120), "center line, canvas top, B's left and top")
    }

    @Test func contextsWithoutSnappingNeverSnap() {
        let (doc, a, _) = twoBoxes()
        let ctx = SelectionTestContext(doc)
        drag(ctx.tool(for: .move), ctx, from: CGPoint(x: 70, y: 70), to: CGPoint(x: 217, y: 70))
        #expect(ctx.document.layer(a)?.raster?.contentBounds()?.maxX == 247)
    }
}
