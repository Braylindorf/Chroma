import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import Observation
import Testing

/// Caps, letter scale, paragraph spacing and the paragraph box's size, through the real inline editor, session and
/// Properties panel.
extension TextSelectionStyleTests {
    private static let string = "Straße ﬁn\nzwei"
    /// "aße" of "Straße".
    private static let letters = NSRange(location: 3, length: 3)

    private func number(_ label: String, _ panel: HostedPanel) -> String {
        panel.field(label).map { $0.value.trimmingCharacters(in: .whitespaces) } ?? "none"
    }
    private func menu(_ label: String, _ panel: HostedPanel) -> HostedPanel.Element? {
        panel.elements.first { [.popUpButton, .menuButton].contains($0.role) && $0.label == label }
    }
    private func pixels(_ raster: RasterContent?, _ area: IntRect) -> [Float16] { raster?.read(documentRect: area).data ?? [] }

    // MARK: Editing

    /// The layer on the canvas, the committed one and a fresh rendering of its text are the same pixels.
    @Test(arguments: Mode.allCases) func theNewSettingsStyleTheSelectionInOneStep(_ mode: Mode) throws {
        let e = try Edit(Self.string, mode: mode)
        defer { e.close() }
        let plain = e.text, before = e.session.committedDocument.layer(e.id)?.raster
        e.editor.select(Self.letters)
        for change in [TextRunStyle(caps: .all), .init(horizontalScale: 1.5), .init(verticalScale: 2)] {
            e.session.restyleEditedCharacter(change)
            e.session.finishRestylingEditedText()
        }
        #expect(e.text.runs == [TextRun(range: Self.letters, style: .init(caps: .all, horizontalScale: 1.5, verticalScale: 2))])
        #expect(e.text.string == Self.string && e.editor.string.substring(with: e.editor.selection) == "aße")
        #expect(e.editor.view.attributedSubstring(forProposedRange: Self.letters, actualRange: nil)?.string == "aße")
        let edited = e.text
        e.session.endTextEditing(commit: true)
        #expect(e.steps == ["Edit Type Layer"] && e.text == edited)
        let layer = try #require(e.session.committedDocument.layer(e.id)), raster = try #require(layer.raster)
        #expect(raster.surface.format == e.format)
        let fresh = TextRenderer.render(edited, colorSpace: e.session.document.colorSpace, format: raster.surface.format)
        let area = try #require(raster.contentBounds())
        #expect(fresh.contentBounds() == area && pixels(fresh, area) == pixels(raster, area))
        #expect(try #require(before?.contentBounds()).height + 10 < area.height, "taller letters")
        e.session.undo()
        #expect(e.text == plain && pixels(e.session.document.layer(e.id)?.raster, area) == pixels(before, area))
        e.session.redo()
        #expect(e.text == edited && pixels(e.session.document.layer(e.id)?.raster, area) == pixels(raster, area))
    }

    /// Clicks and arrow keys stop on either side of a typed letter, wherever its capitals are.
    @Test func clicksAndArrowsFollowTheDrawnLetters() throws {
        let e = try Edit("aßb\nxyzw")
        defer { e.close() }
        e.editor.selectAll()
        e.session.restyleEditedCharacter(.init(caps: .all, horizontalScale: 2))
        let layout = e.editor.layout, line = layout.lines[0]
        let drawn = TextLayout(TextContent(string: "ASSB", fontSize: 30))
        for (i, d) in [(0, 0), (1, 1), (2, 3), (3, 4)] {
            let x = drawn.caretX(d, inLine: 0) * 2
            #expect(abs(layout.caret(at: i).top.x - x) < 0.01)
            #expect(e.editor.index(atView: CGPoint(x: x, y: line.baseline - 5).applying(e.editor.view.localToView)) == i)
        }
        let inside = drawn.caretX(2, inLine: 0) * 2
        #expect(e.editor.index(atView: CGPoint(x: inside - 4, y: line.baseline - 5).applying(e.editor.view.localToView)) == 1)
        #expect(e.editor.index(atView: CGPoint(x: inside + 4, y: line.baseline - 5).applying(e.editor.view.localToView)) == 2)

        e.editor.setSelection(anchor: 0, head: 0)
        e.editor.move(.right, extend: false)
        e.editor.move(.right, extend: true)
        #expect(e.editor.selection == NSRange(location: 1, length: 1))
        #expect(e.editor.isSelected(atView: CGPoint(x: inside, y: line.baseline - 5).applying(e.editor.view.localToView)))
        // Straight down from after the two S's is the letter drawn there.
        e.editor.setSelection(anchor: 2, head: 2)
        e.editor.move(.down, extend: false)
        let x = layout.caretX(2, inLine: 0)
        let nearest = (4...8).min { abs(layout.caretX($0, inLine: 1) - x) < abs(layout.caretX($1, inLine: 1) - x) }
        #expect(e.editor.caretIndex == nearest)
        e.editor.move(.up, extend: false)
        #expect(e.editor.caretIndex == 2)

        e.editor.setSelection(anchor: 1, head: 2)
        e.editor.insert("ŉ")
        #expect(e.text.string == "aŉb\nxyzw" && e.text.runs.map(\.range) == [NSRange(location: 0, length: 8)])
        e.editor.deleteBackward()
        #expect(e.text.string == "ab\nxyzw")
    }

    @Test func typingInCapsPublishesNothingAndNeitherDoesABoxDrag() throws {
        let e = try Edit("Ham", box: CGSize(width: 200, height: 100))
        defer { e.close() }
        e.editor.selectAll()
        e.session.restyleEditedCharacter(.init(caps: .small))
        e.editor.setSelection(anchor: 3, head: 3)
        func published(_ body: () -> Void) -> Bool {
            final class Flag: @unchecked Sendable { var isSet = false }
            let flag = Flag()
            withObservationTracking { _ = EditedTypeStyle.shared.style(of: e.id, in: e.session) } onChange: { flag.isSet = true }
            body()
            return flag.isSet
        }
        for _ in 0..<20 { #expect(!published { e.editor.insert("ß") }) }
        #expect(e.text.runs == [TextRun(range: NSRange(location: 0, length: 23), style: .init(caps: .small))])
        e.editor.beginBoxResize(3)
        for x in stride(from: 250.0, to: 300, by: 10) {
            #expect(!published { e.editor.resizeBox(toWindowPoint: NSPoint(x: x, y: 100), modifiers: .control) })
        }
        #expect(e.text.boxSize != CGSize(width: 200, height: 100))
        #expect(published { e.editor.endBoxResize() }, "the panel shows the size it ended at")
        #expect(EditedTypeStyle.shared.style(of: e.id, in: e.session)?.text.boxSize == e.text.boxSize)
    }

    // MARK: The panel while editing

    @Test func thePanelShowsAndSetsTheNewCharacterSettings() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        e.style(.init(caps: .small, horizontalScale: 1.25, verticalScale: 0.5), 3, 4)
        let panel = try e.openPanel()
        e.editor.setSelection(anchor: 0, head: 2)
        #expect(panel.wait { number("Horizontal scale", panel) == "100 %" && number("Vertical scale", panel) == "100 %" }, "\(number("Horizontal scale", panel))")
        #expect(menu("Caps", panel)?.value == "None" && menu("Caps", panel)?.help.isEmpty == false)
        e.editor.setSelection(anchor: 4, head: 6)
        #expect(panel.wait { number("Horizontal scale", panel) == "125 %" && number("Vertical scale", panel) == "50 %" && menu("Caps", panel)?.value == "Small caps" })
        e.editor.setSelection(anchor: 2, head: 5)
        #expect(panel.wait { number("Horizontal scale", panel) == "Mixed" && number("Vertical scale", panel) == "Mixed" && menu("Caps", panel)?.value == "Mixed" })

        #expect(panel.type("5000", into: "Horizontal scale"))
        let range = NSRange(location: 2, length: 3)
        #expect(panel.wait { number("Horizontal scale", panel) == "1000 %" })
        #expect(e.text.characterStyle(in: range).horizontalScale == 10 && e.text.characterStyle(in: range).verticalScale == nil)
        #expect(e.text.characterStyle(in: NSRange(location: 5, length: 2)).horizontalScale == 1.25)
        #expect(panel.type("70", into: "Vertical scale"))
        #expect(e.text.characterStyle(in: range).verticalScale == 0.7)
        #expect(e.choose("All caps", from: "Caps", in: panel))
        #expect(e.text.characterStyle(in: range).caps == .all && e.text.characterStyle(in: NSRange(location: 0, length: 2)).caps == .normal)
        #expect(panel.wait { menu("Caps", panel)?.value == "All caps" })
        #expect(e.editor.selection == range && e.session.textEditingLayerID == e.id && e.steps.isEmpty)

        // Undo puts the controls back too, a setting at a time.
        e.editor.undo()
        #expect(panel.wait { menu("Caps", panel)?.value == "Mixed" })
        e.editor.undo()
        #expect(panel.wait { number("Vertical scale", panel) == "Mixed" && number("Horizontal scale", panel) == "1000 %" })
        e.editor.undo()
        #expect(panel.wait { number("Horizontal scale", panel) == "Mixed" } && !e.editor.canUndo)
        e.editor.redo()
        #expect(panel.wait { number("Horizontal scale", panel) == "1000 %" })
    }

    @Test func paragraphSettingsOfAnOpenEditAreItsSteps() throws {
        let e = try Edit("one two three\nfour", box: CGSize(width: 180, height: 120))
        defer { e.close() }
        let plain = e.text
        let panel = try e.openPanel(hasKeyboard: true)
        #expect(panel.wait { number("Space before", panel) == "0 px" && number("Box width", panel) == "180 px" && number("Box height", panel) == "120 px" })
        e.editor.setSelection(anchor: 2, head: 5)
        for (label, entry) in [("Space before", "12.5"), ("Space after", "4"), ("Box width", "140"), ("Box height", "0")] { #expect(panel.type(entry, into: label), "\(label)") }
        #expect(e.text.spaceBefore == 12.5 && e.text.spaceAfter == 4 && e.text.boxSize == CGSize(width: 140, height: 1))
        #expect(e.text.origin == plain.origin && e.text.runs.isEmpty && e.editor.selection == NSRange(location: 2, length: 3))
        for expected in [CGSize(width: 140, height: 120), CGSize(width: 180, height: 120)] {
            e.editor.undo()
            #expect(e.text.boxSize == expected)
        }
        #expect(panel.wait { number("Box width", panel) == "180 px" && number("Box height", panel) == "120 px" })
        e.editor.undo()
        e.editor.undo()
        #expect(e.text == plain && !e.editor.canUndo)
        #expect(panel.wait { number("Space before", panel) == "0 px" && number("Space after", panel) == "0 px" })
        e.editor.redo()
        #expect(panel.wait { number("Space before", panel) == "12.5 px" })
        e.session.endTextEditing(commit: true)
        #expect(e.steps == ["Edit Type Layer"] && e.text.spaceBefore == 12.5)
    }

    // MARK: The panel with no edit open

    @Test func eachSettingOfTheWholeLayerIsOneStep() throws {
        let e = try Edit(Self.string, box: CGSize(width: 200, height: 100), editing: false)
        defer { e.close() }
        let plain = e.text, whole = NSRange(location: 0, length: Self.string.utf16.count)
        let panel = try e.openPanel()
        #expect(panel.wait { number("Box width", panel) == "200 px" })
        #expect(panel.type("150", into: "Horizontal scale") && panel.type("80", into: "Vertical scale"))
        #expect(panel.type("7", into: "Space before") && panel.type("9", into: "Space after"))
        #expect(panel.type("260", into: "Box width") && panel.type("170", into: "Box height"))
        #expect(e.choose("Small caps", from: "Caps", in: panel))
        #expect(e.steps == Array(repeating: "Edit Type", count: 7), "\(e.steps)")
        let style = e.text.characterStyle(in: whole)
        #expect(style.horizontalScale == 1.5 && style.verticalScale == 0.8 && style.caps == .small && e.text.string == Self.string)
        #expect(e.text.spaceBefore == 7 && e.text.spaceAfter == 9 && e.text.boxSize == CGSize(width: 260, height: 170))
        // The same values are no step.
        #expect(panel.type("150", into: "Horizontal scale") && panel.type("7", into: "Space before") && panel.type("260", into: "Box width"))
        #expect(e.steps.count == 7)
        let edited = e.text
        for _ in 0..<7 { e.session.undo() }
        #expect(e.text == plain)
        #expect(panel.wait { number("Horizontal scale", panel) == "100 %" && number("Space after", panel) == "0 px" && number("Box height", panel) == "100 px" })
        for _ in 0..<7 { e.session.redo() }
        #expect(e.text == edited)
        #expect(panel.wait { menu("Caps", panel)?.value == "Small caps" && number("Box width", panel) == "260 px" })
    }

    /// A number typed during a transform lands on the transformed type, and both stay.
    @Test func aSettingTypedDuringATransformKeepsBoth() throws {
        let e = try Edit("one two\nthree", box: CGSize(width: 200, height: 100), editing: false)
        defer { e.close() }
        let panel = try e.openPanel()
        for (n, label) in ["Space before", "Space after", "Horizontal scale", "Vertical scale", "Box width"].enumerated() {
            #expect(panel.wait { panel.field(label) != nil })
            let before = TextLayout(e.text).localToDocument
            SelectionTools.beginFreeTransform(e.session)
            let tool = e.session.tool(for: .move)
            tool.mouseDown(ToolEvent(location: CGPoint(x: 100, y: 100), modifiers: .control), e.session)
            tool.mouseDragged(ToolEvent(location: CGPoint(x: 107, y: 103), modifiers: .control), e.session)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 107, y: 103), modifiers: .control), e.session)
            // Each setting changes the box, so the press turns the type in some rounds and moves it in others.
            let pending = try #require(e.session.transformPreview?.vectorAffine)
            #expect(panel.type("130", into: label))
            let after = TextLayout(e.text).localToDocument
            let expected = before.concatenating(pending)
            let pairs = [(after.a, expected.a), (after.b, expected.b), (after.c, expected.c), (after.d, expected.d), (after.tx, expected.tx), (after.ty, expected.ty)]
            #expect(after != before && pairs.allSatisfy { abs($0.0 - $0.1) < 0.01 }, "\(label): \(expected) \(after)")
            #expect(e.steps.count == (n + 1) * 2, "\(label): \(e.steps)")
        }
        let style = e.text.characterStyle(in: NSRange(location: 0, length: 3))
        #expect(e.text.spaceBefore == 130 && e.text.spaceAfter == 130 && style.horizontalScale == 1.3 && style.verticalScale == 1.3)
        #expect(e.text.boxSize?.width == 130)
    }

    /// The text reflows as the digits arrive, and the number is one step when it is finished.
    @Test func aBoxSizeShowsWhileItIsTyped() throws {
        let e = try Edit("one two three four five", box: CGSize(width: 400, height: 90.5), editing: false)
        defer { e.close() }
        let panel = try e.openPanel(hasKeyboard: true)
        #expect(panel.wait { number("Box height", panel) == "90.5 px" })
        let before = try #require(e.session.document.layer(e.id)?.raster?.contentBounds())
        #expect(panel.type("120", into: "Box width", leaving: false))
        #expect(e.text.boxSize == CGSize(width: 120, height: 90.5) && e.steps.isEmpty)
        #expect(try #require(e.session.document.layer(e.id)?.raster?.contentBounds()).width < before.width)
        panel.window.makeFirstResponder(nil)
        #expect(panel.wait { e.steps == ["Edit Type"] })
        // Passing through a field changes nothing.
        #expect(panel.type(nil, into: "Box height"))
        #expect(e.steps.count == 1 && e.text.boxSize?.height == 90.5)
    }

    @Test func pointTextHasNoBoxSize() throws {
        let e = try Edit("Ham", editing: false)
        defer { e.close() }
        let panel = try e.openPanel()
        #expect(panel.wait { panel.field("Space before") != nil })
        #expect(panel.field("Box width") == nil && panel.field("Box height") == nil)
        e.session.toggleParagraphText()
        #expect(panel.wait { panel.field("Box width") != nil && panel.field("Box height") != nil })
        e.session.toggleParagraphText()
        #expect(panel.wait { panel.field("Box width") == nil })
    }

    private static let labels = ["Horizontal scale", "Vertical scale", "Space before", "Space after", "Box width", "Box height"]

    /// Refused by the control, by the session and by the open editor.
    @Test func lockedLayersKeepTheirSettings() throws {
        let box = CGSize(width: 200, height: 100)
        let locked = try Edit("Ham", box: box, locks: .pixels, editing: false)
        defer { locked.close() }
        var panel = try locked.openPanel()
        #expect(panel.wait { panel.field("Space before") != nil })
        for label in Self.labels { #expect(panel.field(label)?.isEnabled == false, "\(label)") }
        #expect(menu("Caps", panel)?.isEnabled == false)
        let before = locked.text
        locked.session.updateText(locked.id, before.settingCharacterStyle(.init(caps: .all)), commit: "Edit Type")
        #expect(locked.text == before && locked.steps.isEmpty)

        // A locked position keeps the box as the Move tool does, and nothing else.
        let placed = try Edit("Ham", box: box, locks: .position, editing: false)
        defer { placed.close() }
        panel = try placed.openPanel()
        #expect(panel.wait { panel.field("Box width")?.isEnabled == false && panel.field("Box height")?.isEnabled == false })
        #expect(panel.field("Box width")?.help.contains("Unlock its position") == true, "\(panel.field("Box width")?.help ?? "")")
        #expect(panel.field("Space before")?.isEnabled == true)
        var wider = placed.text
        wider.boxSize?.width = 300
        placed.session.updateText(placed.id, wider, commit: "Edit Type")
        #expect(placed.text.boxSize == box && placed.steps.isEmpty && placed.session.statusMessage?.contains("Unlock its position") == true)

        let edited = try Edit("Ham", box: box, locks: .position)
        defer { edited.close() }
        wider.spaceBefore = 6
        edited.session.restyleEditedText(wider)
        #expect(edited.text.boxSize == box && edited.text.spaceBefore == 6)
    }

    /// A hidden, masked layer changes as any other and keeps its mask.
    @Test func aHiddenMaskedLayerTakesTheSettings() throws {
        let e = try Edit("Ham", editing: false)
        defer { e.close() }
        e.session.perform("Hide") { d in
            d.updateLayer(e.id) { $0.isVisible = false; $0.mask = LayerMask(size: IntSize(width: 500, height: 200)) }
        }
        let panel = try e.openPanel()
        #expect(panel.type("200", into: "Vertical scale"))
        let layer = try #require(e.session.document.layer(e.id))
        #expect(e.text.characterStyle(in: NSRange(location: 0, length: 3)).verticalScale == 2)
        #expect(!layer.isVisible && layer.mask != nil && e.steps == ["Hide", "Edit Type"])
    }

    // MARK: Conversions

    /// The path and the shape are the letters as drawn.
    @Test(arguments: Mode.allCases) func bothConversionsKeepTheDrawnLetters(_ mode: Mode) throws {
        let e = try Edit("Straße\nfin", mode: mode, box: CGSize(width: 400, height: 130), editing: false)
        defer { e.close() }
        var text = e.text.applyingCharacterStyle(.init(caps: .small, horizontalScale: 1.6), to: NSRange(location: 0, length: 6))
            .applyingCharacterStyle(.init(caps: .all, verticalScale: 1.3), to: NSRange(location: 7, length: 3))
        text.spaceAfter = 15
        e.session.updateText(e.id, text, commit: "Style")
        let drawn = try #require(e.session.document.layer(e.id)?.raster), area = try #require(drawn.contentBounds())
        e.session.convertType(to: .workPath)
        let path = try #require(e.session.document.workPath)
        let bounds = CubicOutline(subpaths: path.subpaths)?.cgPath.boundingBoxOfPath ?? .null
        #expect(abs(bounds.minX - Double(area.minX)) <= 1.5 && abs(bounds.maxX - Double(area.maxX)) <= 1.5
                && abs(bounds.minY - Double(area.minY)) <= 1.5 && abs(bounds.maxY - Double(area.maxY)) <= 1.5, "\(bounds) \(area)")
        e.session.convertType(to: .shape)
        guard case .shape(_, let shape)? = e.session.document.layer(e.id)?.content else { Issue.record("no shape"); return }
        let a = pixels(drawn, area), b = pixels(shape, area)
        var sum: Float = 0, total: Float = 0
        for i in stride(from: 3, to: a.count, by: 4) {
            sum += abs(Float(a[i]) - Float(b[i]))
            total += Float(a[i])
        }
        #expect(total > 500 && sum / total < 0.06, "\(sum / total)")
        #expect(e.steps == ["Style", "Create Work Path", "Convert to Shape"])
        e.session.undo()
        #expect(e.text == text)
    }
}
