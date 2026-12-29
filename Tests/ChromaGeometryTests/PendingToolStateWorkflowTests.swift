import AppKit
@testable import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Observation
import Synchronization
import Testing

/// Commands that change the document while a tool holds pending state built on a snapshot (Free Transform,
/// a move drag, a crop frame). The snapshot must never be written back over the command's change.
@MainActor
@Suite(.serialized) struct PendingToolStateWorkflowTests {
    let app = AppModel()

    func makeSession(_ w: Int = 400, _ h: Int = 300) -> EditorSession {
        app.openWindow = nil
        return app.createDocument(NewDocumentSpec(name: "Test", size: IntSize(width: w, height: h)))
    }

    /// A 50×50 black layer at (100, 100), like a pasted image.
    func addBox(_ s: EditorSession) -> LayerID {
        var l = Layer.pixels("Box", buffer: PixelBuffer(width: 50, height: 50, fill: .black), at: IntPoint(x: 100, y: 100))
        l.id = LayerID()
        s.addLayer(l, name: "Paste")
        return l.id
    }

    func event(_ x: CGFloat, _ y: CGFloat) -> ToolEvent { ToolEvent(location: CGPoint(x: x, y: y)) }

    func press(_ tool: any Tool, _ s: EditorSession, at a: CGPoint, dragTo b: CGPoint, steps: Int = 10) {
        tool.mouseDown(event(a.x, a.y), s)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            tool.mouseDragged(event(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t), s)
        }
    }

    func drag(_ tool: any Tool, _ s: EditorSession, from a: CGPoint, to b: CGPoint) {
        press(tool, s, at: a, dragTo: b)
        tool.mouseUp(event(b.x, b.y), s)
    }

    /// ⌘T, then drags the bottom-right handle so the box previews at 100×100.
    func beginScaledTransform(_ s: EditorSession) -> any Tool {
        SelectionTools.beginFreeTransform(s)
        let move = s.tool(for: .move)
        #expect(move.hasPendingState)
        drag(move, s, from: CGPoint(x: 150, y: 150), to: CGPoint(x: 200, y: 200))
        return move
    }

    func bounds(_ s: EditorSession, _ id: LayerID) -> IntRect? { s.document.layer(id)?.raster?.contentBounds() }
    func flat(_ s: EditorSession) -> PixelBuffer { s.compositor.flatten(s.document) }
    func historyNames(_ s: EditorSession) -> [String] { s.history.entries.map(\.name) }

    /// Free Transform's overlay draws 9 handles (8 + rotation); nothing else does.
    func showsTransformHandles(_ tool: any Tool, _ s: EditorSession) -> Bool {
        tool.overlay(s).contains { if case .handles(let points) = $0 { points.count == 9 } else { false } }
    }

    /// Mouse events after the command: a new drag where the transform used to be.
    func poke(_ tool: any Tool, _ s: EditorSession) {
        drag(tool, s, from: CGPoint(x: 175, y: 175), to: CGPoint(x: 220, y: 230))
        tool.mouseMoved(event(240, 240), s)
        _ = tool.keyDown(.return, modifiers: [], s)
    }

    // MARK: Stale boxes

    /// Nothing is known to change the document under an open box without closing it first, so this commits directly.
    /// Drawing finds the box stale, and SwiftUI may be the one drawing, so what the options bar reads changes after that.
    @Test(arguments: [false, true])
    func drawingAStaleBoxTurnsFreeTransformOffAfterwards(dragged: Bool) async throws {
        let s = makeSession()
        let id = addBox(s)
        if dragged { _ = beginScaledTransform(s) } else { SelectionTools.beginFreeTransform(s) }
        let move = s.activeTool, readout = try #require(SelectionTools.transformReadout(s))
        try #require(s.isFreeTransforming && readout.box != nil && (s.transformPreview != nil) == dragged)
        s.document.updateLayer(id) { $0.opacity = 0.5 }
        s.commit("Elsewhere")

        let changed = Mutex(false)
        withObservationTracking {
            _ = (s.isFreeTransforming, s.freeTransformMode, s.overlayRevision, readout.box, readout.numbers)
        } onChange: { changed.withLock { $0 = true } }
        #expect(!showsTransformHandles(move, s) && s.transformPreview == nil, "a stale box isn't drawn")
        #expect(!changed.withLock { $0 }, "drawing changed what a view observes")

        #expect(await eventually { !s.isFreeTransforming })
        #expect(s.freeTransformMode == nil && readout.box == nil && !move.hasPendingState)
        #expect(s.history.current.name == "Elsewhere" && s.document.layer(id)?.opacity == 0.5)
        #expect(bounds(s, id)?.width == 50)
    }

    enum StaleGesture: CaseIterable { case box, move }

    /// The guides belong to the drag that found them, and a mask outline is hidden only while its layer is being moved.
    @Test(arguments: StaleGesture.allCases)
    func theCanvasDrawsNothingOfAStaleGesture(_ gesture: StaleGesture) async throws {
        _ = NSApplication.shared
        let s = makeSession()
        s.addLayer(Layer.pixels("Neighbor", buffer: PixelBuffer(width: 50, height: 50, fill: .black), at: IntPoint(x: 250, y: 100)),
                   name: "Paste")
        let id = addBox(s)
        let corners = IntRect(x: 105, y: 105, width: 40, height: 40).cgRect.corners
        let clip = try #require(VectorMask(path: VectorPath(name: "Clip", subpaths: [
            Subpath(anchors: corners.map { PathAnchor($0) }, isClosed: true)
        ])))
        s.document.updateLayer(id) { $0.vectorMask = clip }
        s.document.choosesVectorMask = true
        s.commit("Mask")
        s.selectTool(.move)
        let canvas = CanvasNSView(session: s)
        let window = NSWindow(contentRect: CGRect(x: -6000, y: 0, width: 400, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        defer { window.close() }
        s.setViewport(Viewport(zoom: 1, center: CGPoint(x: 200, y: 150)), animated: false)
        func showsMaskOutline() -> Bool {
            canvas.overlay.content.items.contains { if case .pathGeometry = $0 { true } else { false } }
        }

        let move = s.activeTool
        if gesture == .box { SelectionTools.beginFreeTransform(s) }
        press(move, s, at: CGPoint(x: 125, y: 125), dragTo: CGPoint(x: 223, y: 126))
        canvas.refreshOverlay()
        try #require(canvas.overlay.content.snap?.isEmpty == false && !showsMaskOutline() && move.hasPendingState)
        s.document.updateLayer(id) { $0.opacity = 0.5 }
        s.commit("Elsewhere")

        let changed = Mutex(false)
        withObservationTracking { _ = (s.isFreeTransforming, s.overlayRevision) } onChange: { changed.withLock { $0 = true } }
        canvas.refreshOverlay()
        #expect(canvas.overlay.content.snap == nil, "the guides were for the older document")
        #expect(showsMaskOutline(), "nothing is moving the mask")
        #expect(!showsTransformHandles(move, s) && s.transformPreview == nil)
        #expect(move.hasPendingState && !changed.withLock { $0 }, "the gesture ends after the draw")
        #expect(await eventually { !move.hasPendingState })
        canvas.refreshOverlay()
        #expect(canvas.overlay.content.snap == nil && showsMaskOutline() && !s.isFreeTransforming)
        #expect(s.history.current.name == "Elsewhere")
    }

    // MARK: Delete

    @Test func deletingTheTransformedLayerDiscardsTheTransform() throws {
        let s = makeSession()
        let id = addBox(s)
        let move = beginScaledTransform(s)
        // The drag is display-only (GPU preview); the document keeps the untransformed layer until commit.
        #expect(s.transformPreview != nil, "drag published a GPU preview")
        #expect(bounds(s, id)?.width == 50, "preview leaves the document untouched")
        let before = historyNames(s)

        s.deleteSelectedLayers()

        #expect(s.document.layer(id) == nil)
        #expect(!move.hasPendingState, "transform ended")
        #expect(!showsTransformHandles(move, s), "handles gone")
        #expect(s.transformPreview == nil, "GPU preview cleared")
        #expect(historyNames(s) == before + ["Delete Layer"], "no Free Transform step for a deleted layer")
        poke(move, s)
        #expect(s.document.layer(id) == nil, "no resurrection on later mouse events")
        #expect(flat(s).color(175, 175).r > 0.95, "canvas shows no box")
        #expect(s.history.current.name == "Delete Layer")

        s.undo()
        let restored = try #require(bounds(s, id))
        #expect(restored.width == 50 && restored.height == 50, "undo brings the layer back untransformed: \(restored)")
        #expect(!move.hasPendingState)
        s.redo()
        #expect(s.document.layer(id) == nil)
    }

    @Test func deletingAGroupHoldingTheTransformedLayerDiscardsTheTransform() {
        let s = makeSession()
        let id = addBox(s)
        s.groupSelectedLayers()
        let group = try! #require(s.document.parentID(of: id))
        s.selectLayer(id)
        let move = beginScaledTransform(s)
        s.selectLayer(group)  // selecting another layer commits the transform…
        #expect(s.history.current.name == "Free Transform")
        s.undo()              // …so put it back pending, then delete the group via the context-menu path.
        s.selectLayer(id)
        SelectionTools.beginFreeTransform(s)
        #expect(move.hasPendingState)
        s.endPendingToolEdits(removing: [group])
        s.selectLayer(group)
        s.deleteSelectedLayers()
        #expect(!move.hasPendingState)
        #expect(s.document.layer(group) == nil && s.document.layer(id) == nil)
        poke(move, s)
        #expect(s.document.layer(id) == nil)
    }

    @Test func deletingAnotherLayerCommitsTheTransformFirst() throws {
        let s = makeSession()
        let id = addBox(s)
        s.newLayer()
        let other = try #require(s.document.activeLayerID)
        s.selectLayer(id)
        let move = beginScaledTransform(s)
        s.selectLayer(other, extend: false)
        // Selecting committed the transform; Delete then removes only the other layer.
        s.deleteSelectedLayers()
        #expect(s.document.layer(other) == nil)
        #expect(bounds(s, id)?.width == 100, "transform applied")
        #expect(Array(historyNames(s).suffix(2)) == ["Free Transform", "Delete Layer"])
        move.mouseDragged(event(10, 10), s)
        #expect(s.document.layer(other) == nil, "deleted layer stays deleted")
        s.undo()
        #expect(s.document.layer(other) != nil)
        #expect(bounds(s, id)?.width == 100)
        s.undo()
        #expect(bounds(s, id)?.width == 50, "second undo reverts the transform")
    }

    // MARK: Other commands

    @Test func commandsCommitThePendingTransformFirst() throws {
        let commands: [(String, (EditorSession, LayerID) -> Void)] = [
            ("New Layer", { s, _ in s.newLayer() }),
            ("Hide Layer", { s, _ in s.setVisibility(s.document.layers[0].id, false) }),
            ("Opacity", { s, id in s.setOpacity(id, 0.5, commit: true) }),
            ("Fill", { s, _ in s.fillSelection(with: RGBA(r: 1, g: 0, b: 0)) }),
            ("Gaussian Blur", { s, _ in s.applyFilter(.gaussianBlur(radius: 2)) }),
            ("Invert", { s, _ in s.applyAdjustment(.invert) }),
            ("Flip Horizontal", { s, _ in s.flipActiveLayer(horizontal: true) }),
            ("Duplicate Layer", { s, _ in s.duplicateActiveLayer() }),
            ("Select All", { s, _ in s.selectAll() }),
            ("New Guide", { s, _ in s.addGuide(.vertical, at: 10) }),
            ("Rotate 180°", { s, _ in s.rotateCanvas(.half) }),
        ]
        for (name, run) in commands {
            let s = makeSession()
            let id = addBox(s)
            let move = beginScaledTransform(s)
            run(s, id)
            #expect(!move.hasPendingState, "\(name): transform ended")
            #expect(!showsTransformHandles(move, s), "\(name): handles gone")
            #expect(Array(historyNames(s).suffix(2)) == ["Free Transform", name], "\(name): \(historyNames(s))")
            let after = s.document
            poke(move, s)
            #expect(s.history.current.name == name || s.history.current.name == "Move", "\(name): \(s.history.current.name)")
            #expect(s.document.layers.count == after.layers.count, "\(name): later events keep the command's layers")
            #expect(s.document.guides == after.guides && s.document.size == after.size, "\(name): command's edits stay")
            s.undo()
            if s.history.current.name != "Free Transform" { s.undo() }  // a Move from `poke`
            #expect(s.history.current.name == "Free Transform", "\(name): undo reverts the command alone")
        }
    }

    @Test func liveCommandsAfterTransformKeepTheirEdits() throws {
        let s = makeSession()
        let id = addBox(s)
        let move = beginScaledTransform(s)
        s.setOpacity(id, 0.3, commit: false)  // slider drag: no history yet
        #expect(!move.hasPendingState)
        #expect(s.history.current.name == "Free Transform")
        poke(move, s)
        #expect(abs((s.document.layer(id)?.opacity ?? 1) - 0.3) < 1e-6, "slider value survives later events")
    }

    @Test func layerSelectionCommitsTheTransform() throws {
        let s = makeSession()
        let id = addBox(s)
        let background = s.document.layers[0].id
        let move = beginScaledTransform(s)
        s.selectLayer(background)
        #expect(!move.hasPendingState)
        #expect(s.history.current.name == "Free Transform")
        #expect(bounds(s, id)?.width == 100)
        move.mouseDragged(event(10, 10), s)
        #expect(s.document.activeLayerID == background, "a later drag doesn't restore the old active layer")
    }

    // MARK: History

    @Test func undoRedoAndHistoryJumpsCancelThePendingTransform() throws {
        let s = makeSession()
        let id = addBox(s)
        var move = beginScaledTransform(s)
        s.undo()  // cancels the transform, nothing else
        #expect(!move.hasPendingState && bounds(s, id)?.width == 50)
        #expect(s.document.layer(id) != nil)

        s.undo()  // undoes the paste
        #expect(s.document.layer(id) == nil)
        s.redo()
        move = beginScaledTransform(s)
        s.jumpToHistory(0)
        #expect(!move.hasPendingState)
        #expect(s.document.layer(id) == nil, "jump back past the paste")
        poke(move, s)
        #expect(s.document.layer(id) == nil, "no resurrection after a history jump")

        s.redo()
        move = beginScaledTransform(s)
        s.redo()  // nothing to redo, but the transform still ends
        #expect(!move.hasPendingState)
        poke(move, s)
        #expect(bounds(s, id).map { $0.width == 50 || $0.width > 50 } ?? false)
    }

    // MARK: Move gesture

    @Test func moveDragThenDeleteDiscardsTheMove() throws {
        let s = makeSession()
        let id = addBox(s)
        s.setActiveTool(.move)
        let move = s.tool(for: .move)
        press(move, s, at: CGPoint(x: 125, y: 125), dragTo: CGPoint(x: 165, y: 125))
        #expect(bounds(s, id)?.x == 140, "box follows the drag")
        s.deleteSelectedLayers()
        #expect(!move.hasPendingState)
        move.mouseDragged(event(185, 125), s)
        move.mouseUp(event(185, 125), s)
        #expect(s.document.layer(id) == nil, "the drag's snapshot doesn't bring the layer back")
        #expect(s.history.current.name == "Delete Layer")
        s.undo()
        #expect(bounds(s, id)?.x == 100, "undo restores the layer where it was")
    }

    @Test func moveDragThenCommandCommitsTheMove() throws {
        let s = makeSession()
        let id = addBox(s)
        s.setActiveTool(.move)
        let move = s.tool(for: .move)
        press(move, s, at: CGPoint(x: 125, y: 125), dragTo: CGPoint(x: 165, y: 125))
        s.newLayer()
        let added = try #require(s.document.activeLayerID)
        #expect(Array(historyNames(s).suffix(2)) == ["Move", "New Layer"])
        move.mouseDragged(event(185, 125), s)
        move.mouseUp(event(185, 125), s)
        #expect(s.document.layer(added) != nil, "later drag events keep the new layer")
        #expect(bounds(s, id)?.x == 140)
        s.undo()
        #expect(s.document.layer(added) == nil && bounds(s, id)?.x == 140)
        s.undo()
        #expect(bounds(s, id)?.x == 100)
    }

    // MARK: Deferred brush commit

    func paintStroke(_ s: EditorSession) -> any Tool {
        s.newLayer()
        app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
        app.toolOptions.paint.brush.diameter = 40
        app.toolOptions.paint.brush.hardness = 1
        s.setActiveTool(.brush)
        let brush = s.tool(for: .brush)
        drag(brush, s, from: CGPoint(x: 50, y: 150), to: CGPoint(x: 350, y: 150))
        return brush
    }

    @Test func undoRightAfterMouseUpRevertsTheStroke() {
        let s = makeSession()
        #expect(s.supportsDeferredBrushCommit)
        let brush = paintStroke(s)
        s.undo()  // the stroke may still be finishing: it commits, then this same undo reverts it
        #expect(!brush.hasPendingState)
        #expect(flat(s).color(200, 150).g > 0.95, "stroke undone")
        #expect(s.history.redoName?.contains("Brush") == true, "redo offers the stroke: \(String(describing: s.history.redoName))")
        s.redo()
        #expect(flat(s).color(200, 150).g < 0.05)
    }

    @Test func commandRightAfterMouseUpKeepsTheStroke() {
        let s = makeSession()
        let brush = paintStroke(s)
        s.newLayer()
        #expect(!brush.hasPendingState)
        #expect(Array(historyNames(s).suffix(2)).first?.contains("Brush") == true, "\(historyNames(s))")
        #expect(s.history.current.name == "New Layer")
        #expect(flat(s).color(200, 150).r > 0.95, "stroke kept under the new layer")
    }

    @Test func clippingAnAdjustmentCommitsPendingPaintAndTransformFirst() throws {
        // This canvas is large enough for the brush to defer its commit after mouse-up.
        let s = makeSession(1_200, 900)
        let base = addBox(s)
        s.addAdjustmentLayer(.invert)
        let adjustment = try #require(s.document.activeLayerID)
        s.selectLayer(base)
        app.foregroundColor = RGBA(r: 1, g: 0, b: 0)
        app.toolOptions.paint.brush.diameter = 20
        s.setActiveTool(.brush)
        let brush = s.tool(for: .brush)
        drag(brush, s, from: CGPoint(x: 60, y: 150), to: CGPoint(x: 90, y: 150))
        try #require(brush.hasPendingState)
        s.toggleClippingMask(adjustment)
        #expect(!brush.hasPendingState)
        #expect(s.history.current.name == "Clipping Mask")
        let names = historyNames(s)
        #expect(names.dropLast().last?.contains("Brush") == true)
        #expect(s.document.layer(base)?.raster?.pixel(atDocument: IntPoint(x: 75, y: 150)).x ?? 0 > 0.9)
        #expect(s.document.layer(adjustment)?.isClippingMask == true)
        s.undo()
        #expect(s.document.layer(adjustment)?.isClippingMask == false)

        // Use a fresh box so the transform fixture's 50×50 handles stay at known locations.
        let transformSession = makeSession()
        let box = addBox(transformSession)
        transformSession.addAdjustmentLayer(.invert)
        let top = try #require(transformSession.document.activeLayerID)
        transformSession.selectLayer(box)
        let move = beginScaledTransform(transformSession)
        transformSession.toggleClippingMask(top)
        #expect(!move.hasPendingState)
        #expect(bounds(transformSession, box)?.width == 100)
        #expect(transformSession.document.layer(top)?.isClippingMask == true)
        #expect(Array(historyNames(transformSession).suffix(2)) == ["Free Transform", "Clipping Mask"])
        transformSession.undo()
        #expect(transformSession.document.layer(top)?.isClippingMask == false)
        #expect(bounds(transformSession, box)?.width == 100)
    }

    // MARK: Safety net and other paths

    @Test func transformEndsItselfWhenTheDocumentChangesBehindIt() {
        let s = makeSession()
        let id = addBox(s)
        let move = beginScaledTransform(s)
        // A path that forgets the barrier: changes and commits the document directly.
        s.document.removeLayer(id)
        s.commit("Raw Delete")
        #expect(!showsTransformHandles(move, s), "stale transform draws nothing")
        #expect(s.transformPreview == nil, "stale transform's GPU preview cleared")
        poke(move, s)
        #expect(s.document.layer(id) == nil, "stale transform can't write its snapshot back")
        #expect(!move.hasPendingState)
    }

    @Test func switchingToolsInAnotherDocumentEndsThisDocumentsTransform() {
        let a = makeSession()
        let id = addBox(a)
        let move = beginScaledTransform(a)
        let b = makeSession()
        b.setActiveTool(.brush)
        #expect(!move.hasPendingState)
        #expect(a.history.current.name == "Free Transform")
        #expect(a.document.layer(id)?.raster?.contentBounds()?.width == 100)
    }

    @Test func cropFrameSurvivesLayerCommandsAndResetsWhenTheCanvasResizes() throws {
        let s = makeSession()
        _ = addBox(s)
        s.setActiveTool(.crop)
        let crop = s.tool(for: .crop)
        drag(crop, s, from: CGPoint(x: 400, y: 300), to: CGPoint(x: 300, y: 200))  // bottom-right handle in
        #expect(crop.hasPendingState)
        s.setVisibility(s.document.layers[0].id, false)
        #expect(crop.hasPendingState, "crop frame holds no snapshot; layer commands leave it")
        #expect(s.document.size == IntSize(width: 400, height: 300))
        s.transformDocument("Canvas Size") { ImageOps.resizeCanvas($0, to: IntSize(width: 500, height: 500), anchor: .center, fill: nil) }
        crop.commitPending(s)
        #expect(s.document.size == IntSize(width: 500, height: 500), "stale frame reset instead of cropping")
        #expect(s.history.current.name == "Canvas Size")
    }
}
