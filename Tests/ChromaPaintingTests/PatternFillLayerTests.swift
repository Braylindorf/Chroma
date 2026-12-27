import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Pattern Fill layers made from the Layers panel and edited in Properties: the canvas, one step for each edit, undo, and
/// what can't be done. Everything goes through the hosted panels.
@MainActor @Suite(.serialized) struct PatternFillLayerTests {
    private typealias Panel = GradientFillPanel
    private static let cells = Panel.cells, bars = Panel.bars

    // MARK: Create

    /// The new layer has the chosen pattern at its own size from the corner, sits where a Solid Color layer would and has
    /// the same mask. Neither takes anything from a selection. The pixels are the ones Fill with Pattern paints.
    @Test(arguments: Panel.modes, [false, true]) func aNewLayerFillsTheCanvasWithTheChosenPattern(_ m: (ColorMode, BitDepth), _ selected: Bool) throws {
        var d = Panel.document(m.0, m.1)
        let below = d.layers[0].id, above = Layer.pixels("Above", format: d.pixelFormat)
        d.layers.append(above)
        d.setActiveLayer(below)
        if selected { d.selection = Selection(rect: IntRect(x: 4, y: 4, width: 9, height: 9), canvas: d.size) }
        let p = Panel(d)
        defer { p.close() }
        p.patterns.add(Self.cells)
        let plain = try p.canvas()
        try #require(p.chooseInFooter("Pattern"), "the footer's menu has no Pattern")

        #expect(p.steps == ["New Fill Layer"])
        let layer = try #require(p.session.document.activeLayer), fill = try #require(p.patternFill)
        #expect(p.session.document.layers.map(\.id) == [below, layer.id, above.id] && layer.name == "Pattern Fill 1")
        #expect(fill.scale == 1 && fill.angle == 0 && fill.offset == .zero && fill.linkWithLayer && fill.pattern.name == "Cells")
        try p.expectCanvasShowsTheFill()
        #expect(p.properties.wait { p.properties.field("Scale") != nil && p.shownPattern == "Cells" }, "Properties shows its settings")
        let filled = try p.canvas()

        p.session.undo()
        #expect(try p.canvas() == plain && p.session.document.layers.count == 2)
        p.session.redo()
        #expect(try p.canvas() == filled)
        p.session.undo()
        p.session.addSolidColorLayer(.black)
        let solid = try #require(p.session.document.activeLayer)
        #expect(p.session.document.layers.map(\.id) == [below, solid.id, above.id])
        #expect(solid.mask?.size == layer.mask?.size && solid.mask?.buffer == layer.mask?.buffer && solid.mask?.is16Bit == layer.mask?.is16Bit)
        #expect(solid.mask?.defaultValue == layer.mask?.defaultValue)
        p.session.undo()

        p.session.deselect()
        p.session.document.setActiveLayer(above.id)
        p.session.fillSelectionWithCurrentPattern(store: p.patterns)
        #expect(p.steps.last == "Fill with Pattern")
        let painted = try p.canvas()
        let gap = zip(painted, filled).map(Panel.gap).max() ?? 1
        #expect(gap <= (p.session.document.pixelFormat == .rgba8 ? 1.01 / 255 : 0.0001), "Fill with Pattern paints the same: \(gap)")
    }

    /// Patterns keep their own depth as far as the document has it.
    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .sixteen), (.grayscale, .thirtyTwo), (.lab, .sixteen)])
    func deepPatternsEnterAtTheDocumentsDepth(_ m: (ColorMode, BitDepth)) throws {
        let p = Panel(Panel.document(m.0, m.1))
        defer { p.close() }
        for pattern in [Panel.words, Panel.floats] {
            p.patterns.add(pattern)
            try #require(p.chooseInFooter("Pattern"))
            let kept = try #require(p.patternFill?.pattern)
            #expect((kept.rgba16 != nil) == (m.1 == .sixteen) && (kept.rgba32f != nil) == (m.1 == .thirtyTwo) && kept.id == pattern.id)
            try p.expectCanvasShowsTheFill("\(pattern.name)")
            if m == (.rgb, .sixteen), pattern == Panel.words { #expect(kept.rgba16 == pattern.rgba16) }
            if m == (.rgb, .thirtyTwo), pattern == Panel.floats { #expect(kept.rgba32f == pattern.rgba32f) }
            p.session.undo()
        }
    }

    @Test func aNewLayerGoesIntoGroupsAndArtboardsAndIsNumbered() throws {
        var d = Panel.document()
        let group = Layer.group("Group"), inside = Layer.pixels("Inside")
        let board = Layer.artboard("Board", Artboard(rect: IntRect(x: 20, y: 10, width: 25, height: 20)), children: [inside])
        d.layers += [group, board]
        d.setActiveLayer(group.id)
        let p = Panel(d)
        defer { p.close() }
        p.patterns.add(Self.cells)
        try #require(p.chooseInFooter("Pattern"))
        try #require(p.chooseInFooter("Pattern"))
        #expect(p.session.document.layer(group.id)?.children?.map(\.name) == ["Pattern Fill 1", "Pattern Fill 2"])
        p.session.setVisibility(group.id, false)
        p.session.document.setActiveLayer(inside.id)
        let before = try p.canvas()
        try #require(p.chooseInFooter("Pattern"))
        #expect(p.session.document.layer(board.id)?.children?.map(\.name) == ["Inside", "Pattern Fill 3"])
        let after = try p.canvas(), fill = try #require(p.patternFill)
        #expect(after[0] == before[0], "nothing outside the artboard")
        #expect(Panel.gap(after[12 * 60 + 23], fill.sampler().pixel(at: IntPoint(x: 23, y: 12))) < 0.01, "the pattern repeats from the canvas's corner")
        #expect(p.steps.filter { $0 == "New Fill Layer" }.count == 3)
    }

    /// The pattern comes from the one choice the Pattern Stamp, the Patterns panel and Fill share. Fill's dialog makes it
    /// with OK, and not with Cancel.
    @Test func theLastPatternChosenIsUsed() throws {
        let p = Panel(Panel.document())
        defer { p.close() }
        p.patterns.add(Self.cells)
        p.patterns.add(Self.bars)
        #expect(p.session.paintPattern?.name == "Bars")
        try #require(p.chooseInFooter("Pattern"))
        #expect(p.patternFill?.pattern.name == "Bars")
        for (button, kept) in [("Cancel", "Bars"), ("OK", "Cells")] {
            p.session.document.setActiveLayer(p.session.document.layers[0].id)
            p.patterns.selectedPatternID = Self.cells.id
            let dialog = HostedPanel(FillDialog(contents: .pattern, store: p.patterns).environment(p.session).environment(p.app), size: CGSize(width: 400, height: 405))
            defer { dialog.close() }
            #expect(dialog.wait { dialog.elements.contains { $0.label == "Pattern" && $0.value == "Cells" } })
            // The Stamp chooses another one while the dialog keeps its own.
            p.patterns.selectedPatternID = Self.bars.id
            #expect(dialog.press(button))
            try #require(p.chooseInFooter("Pattern"))
            #expect(p.patternFill?.pattern.name == kept, "after \(button)")
        }
    }

    /// With nothing to fill with, the item is off and says why.
    @Test func withoutAUsablePatternTheItemSaysWhy() throws {
        let p = Panel(Panel.document())
        defer { p.close() }
        for pattern in p.patterns.patterns { p.patterns.delete(id: pattern.id) }
        #expect(p.footerItem("Pattern")?.isEnabled == false && p.footerItem("Pattern")?.toolTip == "Define a pattern first.")
        #expect(p.footerItem("Gradient")?.isEnabled == true)
        let wide = ChromaCore.Pattern(name: "Wide", width: 16385, height: 1, rgba8: Data(count: 16385 * 4))
        p.patterns.add(wide)
        #expect(p.footerItem("Pattern")?.isEnabled == false)
        #expect(p.footerItem("Pattern")?.toolTip == "“Wide” can't fill a layer. Choose a pattern of up to 4 megapixels and 16,384 pixels a side.")
        p.patterns.add(Self.cells)
        #expect(p.footerItem("Pattern")?.isEnabled == true && p.chooseInFooter("Pattern"))
        // Properties offers the one that is too large with the same reason.
        let item = try #require(p.patternMenu()?.item(withTitle: "Wide"))
        #expect(!item.isEnabled && item.toolTip?.hasPrefix("“Wide” can't fill a layer.") == true)
    }

    // MARK: Edit

    private func shown(_ p: GradientFillPanel) -> [String?] {
        [p.shownPattern, p.text("Scale"), p.text("Angle"), p.text("Pattern X"), p.text("Pattern Y"),
         p.toggle("Link with layer").map { $0.isChecked.map { $0 ? "On" : "Off" } ?? $0.value }, p.properties.button("Snap to origin").map { $0.isEnabled ? "on" : "off" }]
    }

    /// Each control changes the canvas in one step, the canvas is the engine's sampling of it, and the panel follows undo
    /// and redo.
    @Test(arguments: Panel.modes) func everySettingIsOneStepOnTheCanvas(_ m: (ColorMode, BitDepth)) throws {
        let p = try Panel(PatternFill(pattern: Self.cells), m.0, m.1)
        defer { p.close() }
        p.patterns.add(Self.cells)
        p.patterns.add(Panel.stairs)
        let start = ["Cells", "100 %", "0 °", "0 px", "0 px", "On", "off"]
        #expect(p.properties.wait { shown(p) == start }, "\(shown(p))")
        let edits: [(String, () -> Bool, (PatternFill) -> Bool)] = [
            ("the scale", { p.properties.type("260", into: "Scale") }, { $0.scale == 2.6 }),
            ("the angle", { p.properties.type("30", into: "Angle") }, { $0.angle == 30 }),
            ("X", { p.properties.type("7", into: "Pattern X") }, { $0.offset == SIMD2(7, 0) }),
            ("Y", { p.properties.type("-5", into: "Pattern Y") }, { $0.offset == SIMD2(7, -5) }),
            ("the pattern", { p.choosePattern("Stairs") }, { $0.pattern.name == "Stairs" && $0.scale == 2.6 && $0.angle == 30 && $0.offset == SIMD2(7, -5) }),
            ("the link", { p.press("Link with layer") }, { !$0.linkWithLayer }),
            ("the origin", { p.properties.press("Snap to origin") }, { $0.offset == .zero && $0.scale == 2.6 }),
        ]
        var canvases = [try p.canvas()], states = [shown(p)]
        for (i, (name, edit, done)) in edits.enumerated() {
            #expect(edit(), "\(name)")
            let fill = try #require(p.patternFill)
            #expect(done(fill), "\(name): \(fill.scale) \(fill.angle) \(fill.offset)")
            #expect(p.steps == Array(repeating: "Modify Fill Layer", count: i + 1), "\(name): \(p.steps)")
            let canvas = try p.canvas()
            #expect((canvas != canvases[i]) == (name != "the link"), "\(name) on the canvas")
            try p.expectCanvasShowsTheFill("\(name)")
            canvases.append(canvas)
            states.append(shown(p))
        }
        #expect(states.last == ["Stairs", "260 %", "30 °", "0 px", "0 px", "Off", "off"], "\(states.last ?? [])")
        for i in stride(from: edits.count - 1, through: 0, by: -1) {
            p.session.undo()
            #expect(try p.canvas() == canvases[i])
            #expect(p.properties.wait { shown(p) == states[i] }, "undo \(edits[i].0): \(shown(p)) for \(states[i])")
        }
        for i in 1...edits.count {
            p.session.redo()
            #expect(try p.canvas() == canvases[i])
            #expect(p.properties.wait { shown(p) == states[i] }, "redo \(edits[i - 1].0): \(shown(p)) for \(states[i])")
        }
    }

    /// The canvas follows a drag, which is one step however far it goes. Nothing else is rebuilt until it ends, and the
    /// pattern's pixels are the same ones throughout.
    @Test(arguments: ["Scale", "Angle", "X", "Y"]) func aDragIsLiveAndOneStep(_ control: String) async throws {
        let p = try Panel(PatternFill(pattern: Self.cells, scale: 2), .grayscale, .eight, editorOnly: true)
        defer { p.close() }
        let field = ["X", "Y"].contains(control)
        let frame = try #require(field ? p.properties.elements.first { $0.role == .staticText && [$0.label, $0.value].contains(control) }?.frame : p.properties.slider(control)?.frame)
        let y = frame.midY, rows = p.session.structureRevision, key = p.session.layerRows.row(p.id)?.thumbnails
        let pixels = try #require(p.patternFill?.storage)
        var seen = [try p.canvas()], values: [PatternFill] = []
        let path: [NSPoint] = switch control {
        case "Scale": [0.5, 0.3, 0.6, 0.8].map { NSPoint(x: frame.minX + frame.width * $0, y: y) }
        case "Angle": [0, 130, 170, 300].map { NSPoint(x: frame.midX + 16 * cos($0 * .pi / 180), y: y + 16 * sin($0 * .pi / 180)) }
        default: [0, 3, 14, -8].map { NSPoint(x: frame.midX + $0, y: y) }
        }
        try await p.drag(path) { _ in
            let canvas = try p.canvas()
            #expect(canvas != seen.last, "the canvas follows")
            seen.append(canvas)
            let fill = try #require(p.patternFill)
            values.append(fill)
            #expect(fill.storage === pixels && p.session.document.activeLayer?.raster == nil, "the fill stays live and keeps its pixels")
            #expect(p.steps.isEmpty && p.session.structureRevision == rows && p.session.layerRows.row(p.id)?.thumbnails == key)
        }
        #expect(p.steps == ["Modify Fill Layer"], "\(p.steps)")
        let numbers = values.map { control == "Scale" ? $0.scale : control == "Angle" ? $0.angle : control == "X" ? $0.offset.x : $0.offset.y }
        #expect(p.patternFill == values.last && Set(numbers).count == values.count)
        if control == "Angle" { #expect(numbers == [130, 170, -60]) }
        if field { #expect(numbers == [3, 14, -8], "a point is a pixel: \(numbers)") }
        #expect(try p.canvas() == seen.last)
        try p.expectCanvasShowsTheFill()
        p.session.undo()
        #expect(try p.canvas() == seen.first && p.patternFill?.scale == 2)
        #expect(p.properties.wait { p.text("Scale") == "200 %" && p.text("Angle") == "0 °" })
    }

    @Test(arguments: ["Scale", "Angle"]) func stepsOfTheKeyboardAreOneStep(_ control: String) async throws {
        let p = try Panel(PatternFill(pattern: Self.cells))
        defer { p.close() }
        for _ in 0..<3 { #expect(p.properties.step(control, up: true)) }
        #expect(await eventually(step: { p.properties.settle() }) { !p.steps.isEmpty })
        #expect(p.steps == ["Modify Fill Layer"] && (control == "Scale" ? p.patternFill?.scale == 1.03 : p.patternFill?.angle == 3))
    }

    /// Another pattern keeps the whole placement, also what a resized canvas and a turned layer did to it. Files and the
    /// canvas say it is the same as one that started with that pattern.
    @Test func anotherPatternKeepsThePlacement() throws {
        let p = try Panel(PatternFill(pattern: Self.cells, scale: 3, angle: 20, offset: SIMD2(4.25, 9.5), linkWithLayer: true))
        defer { p.close() }
        p.patterns.add(Self.cells)
        p.patterns.add(Self.bars)
        p.session.flipActiveLayer(horizontal: true)
        let before = try #require(p.patternFill), steps = p.steps.count
        #expect(before.offset.x != 4.25)
        #expect(p.choosePattern("Bars"))
        #expect(p.patternFill?.placement == before.placement && p.patternFill?.pattern == Self.bars && p.steps.count == steps + 1)
        try p.expectCanvasShowsTheFill()
        let canvas = try p.canvas()
        #expect(p.choosePattern("Bars") && p.steps.count == steps + 1, "the pattern it has is no step")
        #expect(try p.canvas() == canvas)
        #expect(p.patterns.selectedPattern?.name == "Bars", "the choice the tools share stays as it was")
        p.patterns.selectedPatternID = Self.cells.id
        #expect(p.choosePattern("Cells") && p.choosePattern("Bars") && p.patterns.selectedPattern?.name == "Cells")
    }

    /// The pattern may be gone from the presets or renamed there. The panel shows the layer's.
    @Test func thePanelNamesTheLayersOwnPattern() throws {
        let p = try Panel(PatternFill(pattern: Self.cells))
        defer { p.close() }
        #expect(p.shownPattern == "Cells" && !p.patterns.patterns.contains { $0.id == Self.cells.id })
        p.patterns.add(Self.cells)
        p.patterns.rename(id: Self.cells.id, to: "Other")
        p.properties.settle()
        #expect(p.shownPattern == "Cells")
    }

    /// Free Transform and a drag end first, as their own step, and the field then changes only its own number.
    @Test(arguments: ["transform", "drag"]) func aPendingMoveSettlesBeforeAFieldEdit(_ pending: String) throws {
        let p = try Panel(PatternFill(pattern: Self.cells, scale: 2))
        defer { p.close() }
        p.session.setActiveTool(.move)
        if pending == "transform" { SelectionTools.beginFreeTransform(p.session) }
        let tool = p.session.activeTool
        func event(_ x: Double, _ y: Double) -> ToolEvent { ToolEvent(location: CGPoint(x: x, y: y), modifiers: .control) }
        tool.mouseDown(event(20, 20), p.session)
        tool.mouseDragged(event(27, 24), p.session)
        if pending == "transform" { tool.mouseUp(event(27, 24), p.session) }
        #expect(tool.hasPendingState && p.steps.isEmpty)
        #expect(p.properties.type("150", into: "Scale"))
        #expect(!tool.hasPendingState && p.steps.count == 2 && p.steps.last == "Modify Fill Layer", "\(p.steps)")
        #expect(p.patternFill?.offset == SIMD2(7, 4) && p.patternFill?.scale == 1.5, "\(String(describing: p.patternFill?.offset))")
        try p.expectCanvasShowsTheFill()
        p.session.undo()
        #expect(p.patternFill?.offset == SIMD2(7, 4) && p.patternFill?.scale == 2)
        p.session.undo()
        #expect(p.patternFill == PatternFill(pattern: Self.cells, scale: 2))
    }

    /// The link decides whether the pattern moves with its layer.
    @Test func theLinkIsWhatTheMoveToolFollows() throws {
        let p = try Panel(PatternFill(pattern: Self.cells))
        defer { p.close() }
        p.session.setActiveTool(.move)
        #expect(p.session.activeTool.keyDown(.right, modifiers: [], p.session))
        #expect(p.patternFill?.offset == SIMD2(1, 0) && p.properties.wait { p.text("Pattern X") == "1 px" })
        #expect(p.press("Link with layer"))
        _ = p.session.activeTool.keyDown(.right, modifiers: [], p.session)
        #expect(p.patternFill?.offset == SIMD2(1, 0))
        #expect(p.properties.press("Snap to origin") && p.patternFill?.offset == .zero)
    }

    // MARK: Numbers

    /// Looking at a number changes nothing, also when the fill has a fraction the field rounds or a place it wouldn't take.
    @Test func numbersStayUntilTheyAreTyped() throws {
        let fields = ["Scale", "Angle", "Pattern X", "Pattern Y"]
        for (fill, texts) in [(PatternFill(pattern: Self.cells, scale: 0.8234, angle: 35.4, offset: SIMD2(2.4, -7.6)), ["82 %", "35 °", "2 px", "-8 px"]),
                              (PatternFill(pattern: Self.cells, scale: 0.01, angle: 270, offset: SIMD2(-1_234_567, 9_876_543.2)), ["1 %", "-90 °", "-1234567 px", "9876543 px"])] {
            let p = try Panel(fill)
            defer { p.close() }
            #expect(p.properties.wait { fields.map(p.text) == texts }, "\(fields.map(p.text))")
            for (field, text) in zip(fields, texts) {
                #expect(p.properties.type(nil, into: field))
                #expect(p.properties.type(String(text.split(separator: " ")[0]), into: field))
            }
            #expect(p.patternFill == fill && p.steps.isEmpty, "\(p.steps)")
            #expect(p.properties.type("25", into: "Scale") && p.properties.type("12", into: "Pattern X"))
            #expect(p.patternFill?.scale == 0.25 && p.patternFill?.offset == SIMD2(12, fill.offset.y) && p.steps.count == 2)
        }
    }

    @Test func typingAppliesLiveAndLimitsWhatItTakes() throws {
        let p = try Panel(PatternFill(pattern: Self.cells), hasKeyboard: true)
        defer { p.close() }
        #expect(p.properties.type("60", into: "Scale", leaving: false))
        #expect(p.patternFill?.scale == 0.6 && p.steps.isEmpty, "typing shows on the canvas before it is a step")
        // Escape has nothing to put back, as in the other editors' fields: what was typed is applied.
        p.properties.key(.escape)
        p.properties.window.makeFirstResponder(nil)
        p.properties.settle()
        #expect(p.patternFill?.scale == 0.6 && p.steps == ["Modify Fill Layer"])
        #expect(p.properties.type("0", into: "Scale") && p.patternFill?.scale == 0.01)
        try p.expectCanvasShowsTheFill("1 %")
        #expect(p.properties.type("99999", into: "Scale") && p.patternFill?.scale == 10)
        try p.expectCanvasShowsTheFill("1000 %")
        #expect(p.properties.type("500", into: "Angle") && p.patternFill?.angle == 180)
        #expect(p.properties.type("9999999", into: "Pattern X") && p.patternFill?.offset.x == maxDocumentSide)
        #expect(p.properties.type("-9999999", into: "Pattern Y") && p.patternFill?.offset.y == -maxDocumentSide)
        let steps = p.steps, fill = p.patternFill
        for field in ["Scale", "Angle", "Pattern X", "Pattern Y"] { #expect(p.properties.type("wide", into: field)) }
        #expect(p.patternFill == fill && p.steps == steps, "text that is no number changes nothing")
    }

    /// Away and back, the same setting again, and the place it already has.
    @Test func editsThatChangeNothingAreNoStep() throws {
        let p = try Panel(PatternFill(pattern: Self.cells), .grayscale, hasKeyboard: true)
        defer { p.close() }
        p.patterns.add(Self.cells)
        let canvas = try p.canvas(), fill = p.patternFill
        #expect(p.choosePattern("Cells"))
        #expect(p.properties.type("30", into: "Angle", leaving: false) && p.patternFill?.angle == 30)
        #expect(p.properties.type("0", into: "Angle"))
        #expect(p.properties.type("30", into: "Pattern X", leaving: false) && p.patternFill?.offset.x == 30)
        #expect(p.properties.type("0", into: "Pattern X"))
        #expect(p.properties.button("Snap to origin")?.isEnabled == false && p.properties.button("Snap to origin")?.help.isEmpty == false)
        _ = p.properties.press("Snap to origin")
        #expect(p.patternFill == fill && p.steps.isEmpty, "\(p.steps)")
        #expect(try p.canvas() == canvas)
    }

    // MARK: Masks and files

    /// A mask made from a selection shows the pattern there, and moving the pattern leaves it.
    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight), (.lab, .sixteen)])
    func aMaskFromASelectionFramesThePattern(_ m: (ColorMode, BitDepth)) throws {
        let p = Panel(Panel.document(m.0, m.1))
        defer { p.close() }
        p.patterns.add(Self.cells)
        let white = try p.canvas()
        try #require(p.chooseInFooter("Pattern"))
        p.session.deleteMask(p.id)
        let full = try p.canvas(), frame = IntRect(x: 12, y: 9, width: 20, height: 15)
        p.session.perform("Select") { $0.selection = Selection(rect: frame, canvas: $0.size) }
        p.session.addMask(p.id, .revealSelection)
        func framed(_ inside: [SIMD4<Float>]) throws -> Bool {
            let now = try p.canvas()
            return now.indices.allSatisfy { i in
                Panel.gap(now[i], (frame.contains(IntPoint(x: i % 60, y: i / 60)) ? inside : white)[i]) < 0.0001
            }
        }
        #expect(try framed(full))
        let mask = p.session.document.activeLayer?.mask
        #expect(p.properties.type("3", into: "Pattern X"))
        #expect(try !framed(full) && p.session.document.activeLayer?.mask?.buffer == mask?.buffer)
        p.session.undo()
        #expect(try framed(full))
    }

    @Test(arguments: Panel.modes) func whatWasMadeInThePanelsReopens(_ m: (ColorMode, BitDepth)) throws {
        let p = Panel(Panel.document(m.0, m.1))
        defer { p.close() }
        p.patterns.add(Self.cells)
        try #require(p.chooseInFooter("Pattern"))
        #expect(p.properties.wait { p.properties.field("Scale") != nil })
        #expect(p.properties.type("175", into: "Scale") && p.properties.type("-12", into: "Angle") && p.properties.type("9", into: "Pattern X"))
        #expect(p.press("Link with layer"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pattern-fill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Fill.chroma")
        try DocumentIO.writeNative(p.session.document, to: file)
        let opened = Panel(try DocumentIO.read(from: file))
        defer { opened.close() }
        #expect(opened.patternFill == p.patternFill && opened.patternFill != nil)
        #expect(try opened.canvas() == p.canvas())
        #expect(opened.properties.wait { shown(opened) == ["Cells", "175 %", "-12 °", "9 px", "0 px", "Off", "on"] }, "\(shown(opened))")
    }

    /// The row shows the pattern as it lies on the canvas, and is drawn again after each edit.
    @Test(arguments: Panel.modes) func theRowsPictureFollows(_ m: (ColorMode, BitDepth)) async throws {
        let p = Panel(Panel.document(m.0, m.1))
        defer { p.close() }
        p.patterns.add(Self.bars)
        p.patterns.add(Self.cells)
        try #require(p.chooseInFooter("Pattern"))
        #expect(p.properties.wait { p.properties.field("Scale") != nil })
        #expect(p.choosePattern("Bars") && p.properties.type("1000", into: "Scale"))
        var keys: Set<ThumbnailKey> = []
        for x in ["0", "10"] {
            #expect(p.properties.type(x, into: "Pattern X"))
            let row = try #require(p.session.layerRows.row(p.id)), key = try #require(row.thumbnails.layer, "the row has no picture")
            #expect(keys.insert(key).inserted)
            let image = try #require(await ThumbnailRenderer.render(layer: row.layer, key: key, colorSpace: row.colorSpace))
            let shown = try #require(p.session.compositor.displayPreview(p.session.document, maxDimension: 60).pixels.makeCGImage(colorSpace: p.session.document.presentationColorSpace))
            func color(_ image: CGImage, _ x: Double) throws -> NSColor {
                try #require(NSBitmapImageRep(cgImage: image).colorAt(x: Int(x * Double(image.width)), y: image.height / 2)?.usingColorSpace(.sRGB))
            }
            for x in [5.5 / 60, 15.5 / 60, 25.5 / 60] {
                let a = try color(image, x), b = try color(shown, x)
                for (u, v) in [(a.redComponent, b.redComponent), (a.greenComponent, b.greenComponent), (a.blueComponent, b.blueComponent)] {
                    #expect(abs(u - v) < 0.1, "\(m) at \(x): \(a) \(b)")
                }
            }
        }
    }

    // MARK: Locked and hidden

    @Test func aLockedLayersSettingsAreOffAndSayWhy() throws {
        let p = try Panel(PatternFill(pattern: Self.cells, offset: SIMD2(3, 0)))
        defer { p.close() }
        p.patterns.add(Self.cells)
        p.patterns.add(Self.bars)
        let fill = p.patternFill, id = p.id
        let controls = { p.properties.elements.filter { ["Pattern", "Angle", "Scale", "Pattern X", "Pattern Y", "Link with layer", "Snap to origin"].contains($0.label) } }
        #expect(controls().count >= 9 && controls().allSatisfy(\.isEnabled), "\(controls().map(\.label))")
        for locks: LayerLocks in [.pixels, .all] {
            p.session.setLocks(id, locks)
            #expect(p.properties.wait { !controls().contains(where: \.isEnabled) }, "\(controls().filter(\.isEnabled).map(\.label))")
            let steps = p.steps
            _ = p.press("Link with layer")
            _ = p.properties.press("Snap to origin")
            _ = p.properties.step("Scale", up: true)
            #expect(!p.choosePattern("Bars") && p.patternFill == fill && p.steps == steps)
        }
        // The other locks and a hidden layer leave the settings alone, as for a Solid Color layer.
        for locks: LayerLocks in [.position, .transparency, []] {
            p.session.setLocks(id, locks)
            #expect(p.properties.wait { controls().allSatisfy(\.isEnabled) })
        }
        p.session.setVisibility(id, false)
        let hidden = try p.canvas()
        #expect(p.properties.type("300", into: "Scale") && p.patternFill?.scale == 3 && p.steps.last == "Modify Fill Layer")
        #expect(try p.canvas() == hidden)
        p.session.setVisibility(id, true)
        #expect(try p.canvas() != hidden)
    }

    // MARK: Names

    @Test(arguments: [ColorScheme.light, .dark]) func everyControlHasANameAndHelp(_ scheme: ColorScheme) throws {
        let p = try Panel(PatternFill(pattern: Self.cells, offset: SIMD2(3, 0)), editorOnly: true)
        defer { p.close() }
        p.properties.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        p.properties.settle()
        #expect(p.properties.elements.contains { $0.role.rawValue == "AXHeading" && $0.label == "Pattern Fill" })
        let passive: Set<NSAccessibility.Role> = [.group, .staticText, .image, .window, .scrollArea]
        let controls = p.properties.elements.filter { !passive.contains($0.role) && $0.role.rawValue != "AXHeading" && !($0.role == .unknown && $0.label.isEmpty) }
        #expect(controls.count >= 9, "\(controls.map(\.label))")
        for c in controls { #expect(!c.label.isEmpty && !c.help.isEmpty, "\(c.role.rawValue) “\(c.label)”: “\(c.help)”") }
        if let folder = ProcessInfo.processInfo.environment["PATTERN_FILL_SHOT"] {
            let host = p.properties.host, rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/\(scheme).png"))
        }
    }
}
