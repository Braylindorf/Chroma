import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

/// Selection, crop and navigation tools with other commands run during a gesture or while the tool holds
/// pending state, through `EditorSession`.
@MainActor
@Suite(.serialized) struct SelectionToolInterleavingTests {
    let app = AppModel()

    /// A 400×300 document whose only layer is red on the left half and blue on the right.
    func makeSession(format: PixelFormat = .rgba8) -> EditorSession {
        var buffer = PixelBuffer(width: 400, height: 300, fill: RGBA(r: 0, g: 0, b: 1))
        buffer.paste(PixelBuffer(width: 200, height: 300, fill: RGBA(r: 1, g: 0, b: 0)), at: .zero)
        let layer = Layer.pixels("Halves", buffer: buffer, format: format)
        var doc = Document(size: IntSize(width: 400, height: 300), pixelFormat: format, layers: [layer])
        doc.setActiveLayer(layer.id)
        app.toolOptions.selection = SelectionOptions()
        return EditorSession(document: doc, name: "Selection", app: app)
    }

    func event(_ x: Double, _ y: Double, _ mods: ToolModifiers = [], clicks: Int = 1) -> ToolEvent {
        ToolEvent(location: CGPoint(x: x, y: y), viewLocation: CGPoint(x: x, y: y), modifiers: mods, clickCount: clicks)
    }

    func coverage(_ s: EditorSession, _ x: Int, _ y: Int) -> Float { s.document.selection?.coverage(x, y) ?? 0 }

    // MARK: Quick Selection

    /// Bug: the stroke kept the selection from mouse-down as its base, so Deselect (or Select All, paste…)
    /// during the stroke was undone by the next drag event, which wrote the old selection back. Commands now
    /// commit the stroke first, so Deselect applies after it and later events of the gesture can't bring it back.
    @Test func deselectMidStrokeCommitsTheStrokeAndSticks() {
        let s = makeSession()
        s.setSelection(Selection(rect: IntRect(x: 300, y: 100, width: 50, height: 50), canvas: s.document.size), name: "Rectangular Marquee")
        s.selectTool(.quickSelection)
        let tool = s.activeTool
        tool.mouseDown(event(50, 150), s)
        #expect(coverage(s, 50, 150) == 1 && coverage(s, 320, 120) == 1)
        s.deselect()
        #expect(Array(s.history.entries.map(\.name).suffix(2)) == ["Quick Selection", "Deselect"])
        tool.mouseDragged(event(80, 150), s)
        tool.mouseUp(event(80, 150), s)
        #expect(coverage(s, 320, 120) == 0, "the deselected rectangle came back")
        #expect(coverage(s, 250, 150) == 0)
        s.undo()
        #expect(coverage(s, 320, 120) == 1 && coverage(s, 50, 150) == 1, "undoing Deselect restores the committed stroke")
        s.redo()
        #expect(s.committedDocument.selection?.mask == s.document.selection?.mask)
    }

    /// The keys its mode buttons name work in every mode. New adds, so a selection can be built from several strokes.
    @Test(arguments: SelectionMode.allCases, [[], .shift, .option, [.shift, .option]] as [ToolModifiers])
    func quickSelectionFollowsTheSelectionModifiers(_ setting: SelectionMode, _ held: ToolModifiers) {
        let s = makeSession()
        s.setSelection(Selection(rect: IntRect(x: 100, y: 0, width: 200, height: 300), canvas: s.document.size), name: "Rectangular Marquee")
        s.selectTool(.quickSelection)
        s.options.selection.mode = setting
        s.activeTool.mouseDown(event(50, 150, held), s)   // red: everything left of 200
        s.activeTool.mouseUp(event(50, 150, held), s)
        let mode: SelectionMode = held == .shift ? .add : held == .option ? .subtract : held.isEmpty ? (setting == .replace ? .add : setting) : .intersect
        let expected: [Float] = mode == .subtract ? [0, 0, 1] : mode == .intersect ? [0, 1, 0] : [1, 1, 1]
        #expect([50, 150, 250].map { coverage(s, $0, 150) } == expected, "\(setting) with keys \(held.rawValue) should act as \(mode)")
    }

    /// Bug: a canvas size change during the stroke combined masks of different sizes (a precondition crash).
    @Test func quickSelectionEndsWhenTheCanvasChangesSize() {
        let s = makeSession()
        s.selectTool(.quickSelection)
        let tool = s.activeTool
        tool.mouseDown(event(50, 150), s)
        s.transformDocument("Canvas Size") { ImageOps.resizeCanvas($0, to: IntSize(width: 500, height: 300), anchor: .center, fill: nil) }
        tool.mouseDragged(event(300, 150), s)
        tool.mouseUp(event(300, 150), s)
        #expect(!tool.hasPendingState)
        #expect(s.document.selection.map { $0.size == s.document.size } ?? true)
        #expect(s.history.entries.last?.name == "Canvas Size")
    }

    /// Undo mid-stroke cancels the stroke and restores the selection it started from.
    @Test func quickSelectionUndoMidStrokeRestoresTheSelection() {
        let s = makeSession()
        let start = Selection(rect: IntRect(x: 300, y: 100, width: 50, height: 50), canvas: s.document.size)
        s.setSelection(start, name: "Rectangular Marquee")
        s.selectTool(.quickSelection)
        let tool = s.activeTool
        tool.mouseDown(event(50, 150), s)
        s.undo()
        #expect(s.document.selection?.mask == start.mask)
        tool.mouseDragged(event(80, 150), s)
        tool.mouseUp(event(80, 150), s)
        #expect(s.document.selection?.mask == start.mask)
        #expect(s.history.entries.last?.name == "Rectangular Marquee")
    }

    /// Option subtracts; the selection's bounds stay tight as the brush removes its outermost pixels.
    @Test func quickSelectionSubtractKeepsTightBounds() {
        let s = makeSession()
        s.setSelection(.all(s.document.size), name: "Select All")
        s.selectTool(.quickSelection)
        let tool = s.activeTool
        tool.mouseDown(event(50, 150, [.option]), s)
        tool.mouseUp(event(50, 150, [.option]), s)
        #expect(coverage(s, 50, 150) == 0 && coverage(s, 300, 150) == 1)
        #expect(s.document.selection?.bounds == IntRect(x: 200, y: 0, width: 200, height: 300))
        #expect(s.document.selection?.bounds == s.document.selection?.mask.nonZeroBounds())
    }

    // MARK: Magic Wand

    @Test func wandIsTheSameIn8And16BitAndContiguousDiffersFromGlobal() throws {
        var masks: [GrayBuffer] = []
        for format in [PixelFormat.rgba8, .rgba16f] {
            let s = makeSession(format: format)
            s.selectTool(.magicWand)
            s.activeTool.mouseDown(event(50, 50), s)
            s.activeTool.mouseUp(event(50, 50), s)
            masks.append(try #require(s.document.selection?.mask))
            #expect(s.document.selection?.bounds == IntRect(x: 0, y: 0, width: 200, height: 300))
        }
        #expect(masks[0] == masks[1])

        // Two red areas split by blue: contiguous finds one, global both.
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        s.document.updateLayer(id) { $0.withPixels { $0.write(PixelBuffer(width: 50, height: 50, fill: RGBA(r: 1, g: 0, b: 0)), atDocument: IntPoint(x: 300, y: 100)) } }
        s.commit("Paint")
        s.selectTool(.magicWand)
        s.activeTool.mouseDown(event(50, 50), s)
        #expect(coverage(s, 320, 120) == 0)
        s.options.selection.wandContiguous = false
        s.activeTool.mouseDown(event(50, 50), s)
        #expect(coverage(s, 320, 120) == 1 && coverage(s, 50, 50) == 1 && coverage(s, 250, 50) == 0)
    }

    /// A group has no pixels of its own: the wand says so instead of silently doing nothing.
    @Test func wandOnAGroupExplainsAndKeepsTheSelection() {
        let s = makeSession()
        s.newGroup()
        s.selectTool(.magicWand)
        s.activeTool.mouseDown(event(50, 50), s)
        #expect(s.document.selection == nil)
        #expect(s.statusMessage?.contains("no pixels to sample") == true)
    }

    // MARK: Crop

    /// Bug: a crop box drawn before a canvas size change was applied to the resized canvas in old coordinates.
    @Test func pendingCropIsDroppedWhenTheCanvasChangesSize() {
        let s = makeSession()
        s.selectTool(.crop)
        let crop = s.activeTool
        crop.mouseDown(event(400, 300), s)
        crop.mouseDragged(event(300, 200), s)
        crop.mouseUp(event(300, 200), s)
        #expect(crop.hasPendingState)
        s.transformDocument("Canvas Size") { ImageOps.resizeCanvas($0, to: IntSize(width: 600, height: 400), anchor: .center, fill: nil) }
        crop.commitPending(s)
        #expect(s.document.size == IntSize(width: 600, height: 400))
        #expect(s.history.entries.last?.name == "Canvas Size")
        #expect(!crop.hasPendingState)
    }

    /// Undo during a crop drag cancels it; the rest of the drag does nothing.
    @Test func undoDuringACropDragCancelsIt() {
        let s = makeSession()
        s.selectTool(.crop)
        let crop = s.activeTool
        crop.mouseDown(event(400, 300), s)
        crop.mouseDragged(event(300, 200), s)
        s.undo()
        #expect(!crop.hasPendingState)
        crop.mouseDragged(event(250, 150), s)
        crop.mouseUp(event(250, 150), s)
        crop.commitPending(s)
        #expect(s.document.size == IntSize(width: 400, height: 300))
        #expect(s.history.entries.count == 1)
    }

    /// A rotated crop keeps the box's size and content: a 60×40 box over a red square, turned 90°.
    @Test func rotatedCropKeepsSizeAndContent() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        s.document.updateLayer(id) { $0.withPixels { r in
            r.write(PixelBuffer(width: 400, height: 300, fill: .white), atDocument: .zero)
            r.write(PixelBuffer(width: 20, height: 20, fill: RGBA(r: 1, g: 0, b: 0)), atDocument: IntPoint(x: 90, y: 40))
        } }
        s.commit("Paint")
        s.selectTool(.crop)
        let crop = s.activeTool
        // Bottom-right handle to (130, 70), then top-left handle to (70, 30): a 60×40 box centered on (100, 50).
        crop.mouseDown(event(400, 300), s); crop.mouseDragged(event(130, 70), s); crop.mouseUp(event(130, 70), s)
        crop.mouseDown(event(0, 0), s); crop.mouseDragged(event(70, 30), s); crop.mouseUp(event(70, 30), s)
        // Outside the box rotates it: from 3 o'clock to 6 o'clock around its center is +90°.
        crop.mouseDown(event(200, 50), s); crop.mouseDragged(event(100, 150), s); crop.mouseUp(event(100, 150), s)
        _ = crop.keyDown(.return, modifiers: [], s)
        #expect(s.document.size == IntSize(width: 60, height: 40))
        let flat = s.compositor.flatten(s.document)
        #expect(flat.color(30, 20).r > 0.9 && flat.color(30, 20).g < 0.1)
        #expect(flat.color(2, 2).g > 0.9)
    }

    // MARK: Lasso, marquee, navigation

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee])
    func escapeAndUndoCancelAPendingFixedSizeClick(_ id: ToolID) {
        let s = makeSession()
        let marquee = fixedSizeMarquee(id, in: s)
        let base = Selection(rect: IntRect(x: 100, y: 100, width: 30, height: 40), canvas: s.document.size)
        s.setSelection(base, name: "Initial Selection")
        let click = event(10, 10, [.control])

        marquee.mouseDown(click, s)
        #expect(marquee.keyDown(.escape, modifiers: [], s))
        marquee.mouseUp(click, s)
        #expect(s.document.selection?.mask == base.mask)
        #expect(!marquee.hasPendingState)

        marquee.mouseDown(click, s)
        s.undo()
        marquee.mouseUp(click, s)
        #expect(s.document.selection?.mask == base.mask)
        #expect(s.history.current.name == "Initial Selection")
        #expect(s.history.entries.count == 2)
        #expect(!marquee.hasPendingState)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee])
    func fixedSizeClickCommitsBeforeDeselect(_ id: ToolID) {
        let s = makeSession()
        let marquee = fixedSizeMarquee(id, in: s)
        let click = event(10, 10, [.control])
        marquee.mouseDown(click, s)
        s.deselect()
        #expect(s.history.entries.map(\.name) == ["Open", id.displayName, "Deselect"])
        #expect(!marquee.hasPendingState)
        marquee.mouseUp(click, s)
        #expect(s.document.selection == nil)
        #expect(s.history.current.name == "Deselect")
        s.undo()
        #expect(s.document.selection?.bounds == IntRect(x: 10, y: 10, width: 20, height: 16))
        s.redo()
        #expect(s.document.selection == nil)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee])
    func fixedSizeClickCommitsOnToolAndLayerSwitch(_ id: ToolID) throws {
        let s = makeSession()
        let originalLayer = try #require(s.document.activeLayerID)
        s.newLayer()
        let marquee = fixedSizeMarquee(id, in: s)
        let first = event(10, 10, [.control])
        marquee.mouseDown(first, s)
        s.selectLayer(originalLayer)
        #expect(s.document.activeLayerID == originalLayer)
        #expect(!marquee.hasPendingState)
        marquee.mouseUp(first, s)
        #expect(s.document.selection?.bounds == IntRect(x: 10, y: 10, width: 20, height: 16))
        #expect(s.history.entries.count == 3)

        let second = event(50, 40, [.control])
        marquee.mouseDown(second, s)
        s.selectTool(.lasso)
        #expect(s.activeToolID == .lasso)
        #expect(!marquee.hasPendingState)
        marquee.mouseUp(second, s)
        #expect(s.document.selection?.bounds == IntRect(x: 50, y: 40, width: 20, height: 16))
        #expect(s.history.entries.map(\.name) == ["Open", "New Layer", id.displayName, id.displayName])
    }

    private func fixedSizeMarquee(_ id: ToolID, in s: EditorSession) -> any Tool {
        s.selectTool(id)
        s.options.selection.marqueeStyle = .fixedSize
        s.options.selection.fixedWidth = 20
        s.options.selection.fixedHeight = 16
        return s.activeTool
    }

    /// The polygonal lasso: Delete removes the last vertex, undo cancels the pending polygon, a double click closes.
    @Test func polygonalLassoPendingStateAndUndo() {
        let s = makeSession()
        s.selectTool(.polygonalLasso)
        let lasso = s.activeTool
        for p in [(10.0, 10.0), (100.0, 10.0), (100.0, 100.0)] { lasso.mouseDown(event(p.0, p.1), s); lasso.mouseUp(event(p.0, p.1), s) }
        #expect(lasso.hasPendingState)
        s.undo()
        #expect(!lasso.hasPendingState)
        #expect(s.history.entries.count == 1)
        for p in [(10.0, 10.0), (100.0, 10.0), (150.0, 150.0)] { lasso.mouseDown(event(p.0, p.1), s); lasso.mouseUp(event(p.0, p.1), s) }
        _ = lasso.keyDown(.delete, modifiers: [], s)
        lasso.mouseDown(event(100, 100), s); lasso.mouseUp(event(100, 100), s)
        lasso.mouseDown(event(100, 100, clicks: 2), s); lasso.mouseUp(event(100, 100, clicks: 2), s)
        #expect(!lasso.hasPendingState)
        #expect(s.document.selection?.bounds == IntRect(x: 10, y: 10, width: 90, height: 90))
    }

    /// Committing a marquee redraws the area the selection covers, not every layer of the document.
    @Test func marqueeCommitInvalidatesOnlyTheSelectedArea() {
        let s = makeSession()
        var rects: [IntRect?] = []
        s.onInvalidate = { rects.append($0) }
        s.selectTool(.rectangularMarquee)
        let marquee = s.activeTool
        marquee.mouseDown(event(10, 10), s)
        marquee.mouseDragged(event(60, 50), s)
        marquee.mouseUp(event(60, 50), s)
        #expect(s.document.selection?.bounds == IntRect(x: 10, y: 10, width: 50, height: 40))
        #expect(!rects.isEmpty && rects.allSatisfy { $0 != nil }, "\(rects)")
        // Undo mid-drag cancels the drag; nothing is committed on release.
        marquee.mouseDown(event(100, 100), s)
        marquee.mouseDragged(event(150, 150), s)
        s.undo()
        marquee.mouseDragged(event(160, 160), s)
        marquee.mouseUp(event(160, 160), s)
        #expect(s.history.entries.map(\.name) == ["Open", "Rectangular Marquee"])
    }

    /// Hand and Zoom only change the view: no history, no pending state, document untouched.
    @Test func navigationToolsLeaveTheDocumentAlone() {
        let s = makeSession()
        s.viewSize = CGSize(width: 800, height: 600)
        let before = s.viewport
        s.selectTool(.hand)
        s.activeTool.mouseDown(event(100, 100), s)
        s.activeTool.mouseDragged(event(150, 130), s)
        #expect(!s.activeTool.hasPendingState)
        s.activeTool.mouseUp(event(150, 130), s)
        #expect(s.viewport != before)
        s.selectTool(.zoom)
        let zoom = s.viewport.zoom
        s.activeTool.mouseDown(event(100, 100), s)
        s.activeTool.mouseUp(event(100, 100), s)
        #expect(s.viewport.zoom > zoom)
        s.activeTool.modifiersChanged([.option], s)
        s.activeTool.mouseDown(event(100, 100, [.option]), s)
        s.activeTool.mouseUp(event(100, 100, [.option]), s)
        #expect(abs(s.viewport.zoom - zoom) < 1e-6)
        #expect(s.history.entries.count == 1)
    }
}
