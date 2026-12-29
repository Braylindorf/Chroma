import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The vector mask commands: the layer row's context menu, the options bar's Make ▸ Mask and the Paths panel's button.
@MainActor @Suite(.serialized) struct VectorMaskCommandsTests {
    private typealias F = VectorMaskFixture

    private func mask(_ s: EditorSession, _ id: LayerID) -> VectorMask? { s.document.layer(id)?.vectorMask }

    // MARK: Each command, undo and redo

    @Test func eachCommandIsOneStepAndUndoes() throws {
        let layer = F.pixels("Paint"), id = layer.id
        let s = try F.session([layer])
        let path = s.document.activePath
        /// Runs one command and checks its name, its result on the canvas, undo and redo.
        func step(_ title: String, named name: String, inside: Float = 1, hole: Float, outside: Float, _ state: (Layer) -> Bool) throws {
            let before = try #require(s.document.layer(id)), index = s.history.currentIndex, shown = try F.canvas(s).data
            try F.choose(title, s, id)
            let after = try #require(s.document.layer(id))
            #expect(s.history.currentIndex == index + 1 && s.history.current.name == name, "\(title): \(s.history.current.name)")
            #expect(state(after), "\(title)")
            func check(_ when: String) throws {
                #expect(try F.alpha(s, F.inside) == inside, "\(title) \(when): inside")
                #expect(try F.alpha(s, F.hole) == hole, "\(title) \(when): hole")
                #expect(try F.alpha(s, F.outside) == outside, "\(title) \(when): outside")
            }
            try check("done")
            s.undo()
            #expect(s.document.layer(id)?.vectorMask == before.vectorMask && s.document.layer(id)?.mask?.revision == before.mask?.revision, "\(title) undone")
            #expect(try F.canvas(s).data == shown, "\(title) undone")
            s.redo()
            #expect(s.document.layer(id)?.vectorMask == after.vectorMask && s.document.layer(id)?.mask?.revision == after.mask?.revision, "\(title) redone")
            try check("redone")
            #expect(s.document.activePath == path, "\(title): the document path stays as it is")
        }

        try step("Add Vector Mask", named: "Add Vector Mask", hole: 1, outside: 1) {
            $0.vectorMask?.path.isEmpty == true && $0.vectorMask?.isEnabled == true && $0.vectorMask?.isLinked == true
        }
        try step("Delete Vector Mask", named: "Delete Vector Mask", hole: 1, outside: 1) { $0.vectorMask == nil }
        try step("Add Vector Mask from Current Path", named: "Add Vector Mask", hole: 0, outside: 0) {
            $0.vectorMask?.path.subpaths == path?.subpaths && $0.mask == nil
        }
        try step("Disable Vector Mask", named: "Disable Vector Mask", hole: 1, outside: 1) { $0.vectorMask?.isEnabled == false }
        try step("Enable Vector Mask", named: "Enable Vector Mask", hole: 0, outside: 0) { $0.vectorMask?.isEnabled == true }
        try step("Unlink Vector Mask", named: "Unlink Vector Mask", hole: 0, outside: 0) { $0.vectorMask?.isLinked == false }
        try step("Link Vector Mask", named: "Link Vector Mask", hole: 0, outside: 0) { $0.vectorMask?.isLinked == true }
        try step("Rasterize Vector Mask", named: "Rasterize Vector Mask", hole: 0, outside: 0) {
            $0.vectorMask == nil && $0.mask?.value(atDocument: F.inside) == 255 && $0.mask?.value(atDocument: F.hole) == 0
                && $0.mask?.value(atDocument: F.outside) == 0
        }
    }

    @Test func rasterizingCombinesBothMasksAndNeverDropsOneThatIsOff() throws {
        var layer = F.pixels("Paint")
        layer.mask = LayerMask(size: F.size, fill: 128)
        layer.vectorMask = try F.vectorMask()
        let id = layer.id
        let s = try F.session([layer])
        s.setMaskEnabled(id, false)
        try F.expectRefused("Rasterize Vector Mask", s, id,
                            "Enable or delete the layer mask first. Rasterizing would replace it.")
        s.setMaskEnabled(id, true)
        try F.choose("Disable Vector Mask", s, id)
        try F.expectRefused("Rasterize Vector Mask", s, id, "Enable the vector mask to rasterize it.")
        try F.choose("Enable Vector Mask", s, id)
        let shown = try F.canvas(s).data
        try F.choose("Rasterize Vector Mask", s, id)
        #expect(mask(s, id) == nil)
        #expect(s.document.layer(id)?.mask?.value(atDocument: F.inside) == 128)
        #expect(s.document.layer(id)?.mask?.value(atDocument: F.outside) == 0)
        #expect(try F.canvas(s).data == shown, "the canvas looks the same")
        #expect(abs(try F.alpha(s, F.inside) - 128 / 255) < 0.005)
        // A mask that reveals everything covers nothing up, so the layer mask stays as it is, on or off.
        s.undo()
        try F.choose("Delete Vector Mask", s, id)
        try F.choose("Add Vector Mask", s, id)
        s.setMaskEnabled(id, false)
        let kept = s.document.layer(id)?.mask
        try F.choose("Rasterize Vector Mask", s, id)
        #expect(mask(s, id) == nil && s.document.layer(id)?.mask?.revision == kept?.revision)
    }

    @Test func aMaskTooLargeToRasterizeSaysSo() throws {
        var layer = F.pixels("Paint")
        layer.vectorMask = try F.vectorMask(VectorPath(name: "Huge", subpaths: [F.contour(CGRect(x: -10_000, y: -10_000, width: 40_000, height: 40_000))]))
        let s = try F.session([layer])
        try F.expectRefused("Rasterize Vector Mask", s, layer.id, "The vector mask is too large to rasterize.")
        try F.choose("Disable Vector Mask", s, layer.id)
    }

    // MARK: Which layers take one

    @Test func menusListTheCommandsThatApply() throws {
        let layer = F.pixels("Paint"), id = layer.id
        let s = try F.session([layer])
        func titles() throws -> [String] { try F.menu(s, id).items.map(\.title).filter { $0.contains("Vector Mask") } }
        #expect(try titles() == ["Add Vector Mask", "Add Vector Mask from Current Path"])
        try F.choose("Add Vector Mask", s, id)
        #expect(try titles() == ["Disable Vector Mask", "Unlink Vector Mask", "Rasterize Vector Mask", "Delete Vector Mask"])
        try F.choose("Disable Vector Mask", s, id)
        try F.choose("Unlink Vector Mask", s, id)
        #expect(try titles() == ["Enable Vector Mask", "Link Vector Mask", "Rasterize Vector Mask", "Delete Vector Mask"])
    }

    /// Every kind of layer, in every mode that has it, takes a mask from the path and shows through it.
    @Test(arguments: VectorMaskFixture.Mode.all) func everyLayerKindTakesAMaskInEveryMode(_ mode: VectorMaskFixture.Mode) throws {
        var kinds: [Layer] = [F.pixels("Pixels", mode), Layer.group("Group", children: [F.pixels("Card", mode)])]
        if mode.ink == nil {
            var text = TextContent(string: "████████", fontSize: 40)
            text.origin = .zero
            var shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 0, y: 0, width: 64, height: 48))
            shape.fill = .black
            let space = ChromaCore.Document(size: F.size).colorSpace
            kinds += [Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: space))),
                      Layer(name: "Shape", content: .shape(shape, rendered: ShapeRenderer.render(shape, colorSpace: space))),
                      Layer(name: "Fill", content: .solidColor(.black)),
                      Layer(name: "Invert", content: .adjustment(.invert)),
                      Layer.artboard("Board", Artboard(rect: IntRect(size: F.size), background: .transparent), children: [F.pixels("Panel", mode)])]
        }
        var background = F.pixels("Background", mode)
        background.locks = .position
        kinds.append(background)
        for kind in kinds {
            var layers = [kind]
            if kind.kind == .adjustment { layers.insert(F.pixels("Below", mode), at: 0) }
            let s = F.session(try F.document(mode, layers))
            let id = try #require(s.document.layers.last?.id), before = try F.canvas(s)
            let drawn = { (p: IntPoint) in before.pixel(p.x, p.y) }
            try #require(kind.kind == .adjustment || drawn(F.inside).w > 0.9 && drawn(F.hole).w > 0.9, "\(kind.name) covers the canvas")
            try F.choose("Add Vector Mask from Current Path", s, id)
            let after = try F.canvas(s)
            #expect(after.pixel(F.inside.x, F.inside.y) == drawn(F.inside), "\(kind.name): shown inside")
            for p in [F.hole, F.outside] {
                if kind.kind == .adjustment {
                    #expect(after.pixel(p.x, p.y) != drawn(p) && after.pixel(p.x, p.y).w == 1, "\(kind.name): the layer below shows")
                } else {
                    #expect(after.pixel(p.x, p.y).w == 0, "\(kind.name): clipped at \(p)")
                }
            }
            try F.choose("Rasterize Vector Mask", s, id)
            let baked = try #require(s.document.layer(id)?.mask)
            #expect(baked.value(atDocument: F.inside) == 255 && baked.value(atDocument: F.outside) == 0, "\(kind.name)")
            #expect(try F.canvas(s).pixel(F.outside.x, F.outside.y) == after.pixel(F.outside.x, F.outside.y), "\(kind.name)")
            s.undo(); s.undo()
            #expect(mask(s, id) == nil && s.document.layer(id)?.mask == nil, "\(kind.name)")
            #expect(try F.canvas(s).data == before.data, "\(kind.name): undone")
        }
    }

    @Test func aHiddenLayerTakesAMask() throws {
        var layer = F.pixels("Hidden")
        layer.isVisible = false
        let s = try F.session([F.pixels("Below"), layer])
        try F.choose("Add Vector Mask from Current Path", s, layer.id)
        #expect(mask(s, layer.id) != nil && s.document.layer(layer.id)?.isVisible == false)
        #expect(try F.alpha(s, F.outside) == 1)
        s.setVisibility(layer.id, true)
        s.setVisibility(s.document.layers[0].id, false)
        #expect(try F.alpha(s, F.inside) == 1)
        #expect(try F.alpha(s, F.outside) == 0)
    }

    @Test(arguments: [LayerLocks.pixels, .transparency, .all]) func lockedPixelsRefuseEveryCommand(_ locks: LayerLocks) throws {
        var bare = F.pixels("Bare"), masked = F.pixels("Masked")
        masked.vectorMask = try F.vectorMask()
        bare.locks = locks
        masked.locks = locks
        let s = try F.session([bare, masked])
        for title in ["Add Vector Mask", "Add Vector Mask from Current Path"] { try F.expectRefused(title, s, bare.id, F.locked) }
        for title in ["Disable Vector Mask", "Unlink Vector Mask", "Rasterize Vector Mask", "Delete Vector Mask"] {
            try F.expectRefused(title, s, masked.id, F.locked)
        }
        s.setLocks(masked.id, .position)
        try F.choose("Disable Vector Mask", s, masked.id)
    }

    // MARK: The path

    @Test(arguments: [nil, VectorPath(name: "Empty"), VectorPath(name: "Emptied", subpaths: [Subpath(anchors: [])])])
    func withoutAnchorsThereIsNothingToMaskWith(_ path: VectorPath?) async throws {
        let layer = F.pixels("Paint")
        let s = try F.session([layer], path: path)
        let reason = "Draw or select a path first."
        try F.expectRefused("Add Vector Mask from Current Path", s, layer.id, reason)
        s.setActiveTool(.pathSelection)
        let bar = HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 1000, height: 40))
        let paths = HostedPanel(PathsPanel().environment(s).environment(s.app), size: CGSize(width: 322, height: 240))
        defer { bar.close(); paths.close() }
        for (panel, label) in [(bar, "Make vector mask"), (paths, "Add a vector mask")] {
            try #require(await eventually(step: { panel.settle() }) { panel.button(label)?.isEnabled == false }, "\(label)")
            #expect(panel.button(label)?.help.contains(reason) == true, "\(label): \(panel.button(label)?.help ?? "")")
            #expect(!panel.press(label) || s.history.entries.count == 1)
        }
        #expect(s.history.entries.count == 1 && mask(s, layer.id) == nil)
    }

    /// The control's button makes a mask once, then says why it can't make another, and comes back when the mask goes.
    @Test(arguments: [true, false]) func optionsBarAndPathsPanelMakeOne(fromOptionsBar: Bool) async throws {
        let layer = F.pixels("Paint"), id = layer.id
        let s = try F.session([F.pixels("Below"), layer])
        let path = try #require(s.document.activePath)
        s.setActiveTool(.directSelection)
        let label = fromOptionsBar ? "Make vector mask" : "Add a vector mask"
        let panel = fromOptionsBar
            ? HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 1000, height: 40))
            : HostedPanel(PathsPanel().environment(s).environment(s.app), size: CGSize(width: 322, height: 240))
        defer { panel.close() }
        try #require(await eventually(step: { panel.settle() }) { panel.button(label)?.isEnabled == true })
        #expect(panel.button(label)?.help.isEmpty == false)
        #expect(panel.press(label))
        #expect(s.history.entries.map(\.name) == ["Open", "Add Vector Mask"])
        #expect(mask(s, id)?.path.subpaths == path.subpaths && s.document.activePath == path)
        #expect(mask(s, s.document.layers[0].id) == nil)
        s.setVisibility(s.document.layers[0].id, false)
        #expect(try F.alpha(s, F.inside) == 1 && F.alpha(s, F.hole) == 0)

        let reason = "The layer already has a vector mask."
        try #require(await eventually(step: { panel.settle() }) { panel.button(label)?.isEnabled == false })
        #expect(panel.button(label)?.help.contains(reason) == true)
        s.setLocks(id, .all)
        try #require(await eventually(step: { panel.settle() }) { panel.button(label)?.help.contains(reason) == true })
        s.undo(); s.undo(); s.undo()
        #expect(mask(s, id) == nil)
        try #require(await eventually(step: { panel.settle() }) { panel.button(label)?.isEnabled == true })
        s.setLocks(id, .pixels)
        try #require(await eventually(step: { panel.settle() }) { panel.button(label)?.help.contains(F.locked) == true })
    }

    /// The mask is its own copy: the path can change or go without touching it.
    @Test func theMaskIsIndependentOfThePath() throws {
        let layer = F.pixels("Paint"), id = layer.id
        let s = try F.session([layer])
        let path = try #require(s.document.activePath)
        try F.choose("Add Vector Mask from Current Path", s, id)
        let made = try #require(mask(s, id))
        #expect(made.path.id != path.id)
        s.deletePath(path.id)
        #expect(mask(s, id) == made && s.document.activePath == nil)
        #expect(try F.alpha(s, F.outside) == 0)
    }

    /// Fill rule and implicit closing, seen on the canvas.
    @Test func contoursAndOpenContoursMask() throws {
        let two = VectorPath(name: "Two", subpaths: [F.contour(CGRect(x: 2, y: 2, width: 12, height: 12)),
                                                     F.contour(CGRect(x: 40, y: 30, width: 12, height: 12))])
        let open = VectorPath(name: "Open", subpaths: [F.contour(CGRect(x: 8, y: 8, width: 32, height: 32), closed: false)])
        for (path, shown, hidden) in [(two, [IntPoint(x: 6, y: 6), IntPoint(x: 46, y: 36)], [IntPoint(x: 25, y: 20)]),
                                      (open, [IntPoint(x: 12, y: 12), IntPoint(x: 9, y: 30)], [IntPoint(x: 4, y: 20), IntPoint(x: 50, y: 20)])] {
            let layer = F.pixels("Paint")
            let s = try F.session([layer], path: path)
            try F.choose("Add Vector Mask from Current Path", s, layer.id)
            #expect(mask(s, layer.id)?.path.subpaths == path.subpaths, "\(path.name)")
            for p in shown { #expect(try F.alpha(s, p) == 1, "\(path.name) \(p)") }
            for p in hidden { #expect(try F.alpha(s, p) == 0, "\(path.name) \(p)") }
        }
    }

    @Test func emptyMaskWithZeroInitialFillHidesTheLayer() throws {
        var path = VectorPath(name: "Vector Mask")
        path.initialFill = false
        let vector = try F.vectorMask(path)
        var layer = F.pixels("Paint")
        layer.vectorMask = vector
        let s = try F.session([layer])
        #expect(try F.alpha(s, .zero) == 0)
        let picture = try #require(ImageSampling.thumbnail(of: vector, canvas: F.size, maxSide: F.size.width))
        let bytes = try #require(picture.dataProvider?.data as Data?)
        #expect(abs(Int(bytes[0]) - 128) <= 1)
        s.selectVectorMask(layer.id)
        #expect(s.document.selection == nil)
        #expect(s.statusMessage == "The vector mask shows nothing on the canvas.")
        try F.choose("Disable Vector Mask", s, layer.id)
        #expect(try F.alpha(s, .zero) == 1)
        try F.choose("Enable Vector Mask", s, layer.id)
        try F.choose("Rasterize Vector Mask", s, layer.id)
        #expect(try F.alpha(s, .zero) == 0)
    }

    /// A path that subtracts from the whole canvas hides only its own area. The canvas, the thumbnail, the mask loaded
    /// as a selection and the layer mask it becomes all agree, with and without a layer mask beside it.
    @Test(arguments: [false, true]) func aMaskThatStartsFullHidesOnlyItsArea(withLayerMask: Bool) throws {
        var hole = F.contour(CGRect(x: 16, y: 12, width: 16, height: 16))
        hole.operation = .subtract
        var layer = F.pixels("Paint")
        if withLayerMask { layer.mask = LayerMask(size: F.size, fill: 128) }
        let id = layer.id
        let s = try F.session([layer], path: VectorPath(name: "Hole", subpaths: [hole]))
        try F.choose("Add Vector Mask from Current Path", s, id)
        let cut = IntPoint(x: 20, y: 20), kept = [IntPoint(x: 2, y: 2), IntPoint(x: 40, y: 20), IntPoint(x: F.size.width - 1, y: F.size.height - 1)]
        let full: Float = withLayerMask ? 128 / 255 : 1
        #expect(try F.alpha(s, cut) == 0)
        for p in kept { #expect(abs(try F.alpha(s, p) - full) < 0.005, "\(p)") }

        let vector = try #require(mask(s, id))
        let picture = try #require(ImageSampling.thumbnail(of: vector, canvas: F.size, maxSide: F.size.width))
        let bytes = try #require(picture.dataProvider?.data as Data?)
        func shade(_ p: IntPoint) -> UInt8 { bytes[p.y * picture.bytesPerRow + p.x] }
        #expect(abs(Int(shade(cut)) - 128) <= 1)
        for p in kept { #expect(shade(p) == 255, "\(p)") }

        s.selectVectorMask(id)
        let selection = try #require(s.document.selection)
        #expect(selection.mask[cut.x, cut.y] == 0)
        for p in kept { #expect(selection.mask[p.x, p.y] == 255, "\(p)") }

        let shown = try F.canvas(s).data
        try F.choose("Rasterize Vector Mask", s, id)
        #expect(mask(s, id) == nil && s.document.layer(id)?.mask != nil)
        #expect(try F.canvas(s).data == shown, "the canvas looks the same")
    }

    @Test func aPathBeyondTheEnginesLimitsIsRefused() throws {
        let far = VectorPath(name: "Far", subpaths: [F.contour(CGRect(x: 0, y: 0, width: 2e9, height: 10))])
        let layer = F.pixels("Paint")
        let s = try F.session([layer], path: far)
        try F.expectRefused("Add Vector Mask from Current Path", s, layer.id,
                            "The path is too complex or contains coordinates outside the supported range.")
    }

    /// The path being drawn is finished first, as Make ▸ Shape does, and the pen's own steps stay separate.
    @Test func makingAMaskEndsTheContourBeingDrawn() async throws {
        let layer = F.pixels("Paint")
        let s = try F.session([layer], path: nil)
        s.viewport = Viewport(zoom: 1, center: .zero)
        s.setActiveTool(.pen)
        for p in [CGPoint(x: 4, y: 4), CGPoint(x: 40, y: 4), CGPoint(x: 40, y: 40)] {
            s.activeTool.mouseDown(ToolEvent(location: p), s)
            s.activeTool.mouseUp(ToolEvent(location: p), s)
        }
        let bar = HostedPanel(OptionsBar().environment(s).environment(s.app), size: CGSize(width: 1000, height: 40))
        defer { bar.close() }
        try #require(await eventually(step: { bar.settle() }) { bar.button("Make vector mask")?.isEnabled == true })
        let steps = s.history.entries.count
        #expect(bar.press("Make vector mask"))
        #expect(s.history.entries.count == steps + 1 && s.history.current.name == "Add Vector Mask")
        #expect(mask(s, layer.id)?.path.subpaths == s.document.activePath?.subpaths)
        #expect(try F.alpha(s, IntPoint(x: 35, y: 10)) == 1 && F.alpha(s, IntPoint(x: 8, y: 35)) == 0)
        s.undo()
        #expect(mask(s, layer.id) == nil && s.document.activePath?.subpaths.first?.anchors.count == 3)
    }

    /// The pen's first point in Shape mode makes a layer, which goes away when the contour ends. The mask then goes on the
    /// layer and uses the path that were selected before it.
    @Test func aShapeWithOnePointIsNotTheLayerToMask() throws {
        let layer = F.pixels("Paint")
        let s = try F.session([layer])
        s.viewport = Viewport(zoom: 1, center: .zero)
        s.app.toolOptions.vector.penOutput = .shape
        s.setActiveTool(.pen)
        s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 58, y: 24)), s)
        s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 58, y: 24)), s)
        try #require(s.document.layers.count == 2 && s.document.activeLayerID != layer.id)
        s.addVectorMaskFromPath()
        #expect(s.document.layers.map(\.id) == [layer.id] && s.history.current.name == "Add Vector Mask")
        #expect(mask(s, layer.id)?.path.subpaths == F.ring().subpaths)
    }

    /// A pending Free Transform is applied first, and one undo takes back only the mask command.
    @Test func aPendingTransformIsAppliedFirst() throws {
        var layer = F.pixels("Paint")
        layer.vectorMask = try F.vectorMask()
        let s = try F.session([layer])
        s.viewport = Viewport(zoom: 1, center: .zero)
        SelectionTools.beginFreeTransform(s)
        func event(_ x: CGFloat) -> ToolEvent { ToolEvent(location: CGPoint(x: x, y: 20), modifiers: .control) }
        s.activeTool.mouseDown(event(20), s)
        s.activeTool.mouseDragged(event(24), s)
        s.activeTool.mouseUp(event(24), s)
        #expect(s.activeTool.hasPendingState)
        try F.choose("Disable Vector Mask", s, layer.id)
        #expect(!s.activeTool.hasPendingState && mask(s, layer.id)?.isEnabled == false)
        let moved = IntRect(x: 12, y: 8, width: 32, height: 32)
        #expect(mask(s, layer.id)?.bounds == moved)
        s.undo()
        #expect(mask(s, layer.id)?.isEnabled == true && mask(s, layer.id)?.bounds == moved)
    }
}
