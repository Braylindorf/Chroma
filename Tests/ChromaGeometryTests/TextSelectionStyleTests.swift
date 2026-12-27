import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Observation
import SwiftUI
import Testing

/// Character settings while type is edited on the canvas: they go to the selected letters, or to what is typed next at
/// a caret. The real inline editor and session are driven directly, and the real Properties panel is hosted offscreen
/// and used through its accessibility elements.
@MainActor
@Suite(.serialized) struct TextSelectionStyleTests {
    static let red = RGBA(r: 0.9, g: 0.1, b: 0.2)

    // MARK: A selection

    enum Mode: String, CaseIterable { case rgb8, rgb16, rgb32, grayscale, lab }

    /// Both ends of the selection fall inside a character (an emoji made of several, and a letter with its accent):
    /// those characters are styled whole, and nothing else is.
    @Test(arguments: Mode.allCases) func aSelectionIsStyledAloneAndCommitsAsOneStep(_ mode: Mode) throws {
        let string = "ab👩‍👩‍👧cde\u{301}fg"
        let family = (string as NSString).range(of: "👩‍👩‍👧"), accent = (string as NSString).range(of: "e\u{301}")
        let styled = NSRange(location: family.location, length: NSMaxRange(accent) - family.location)
        let e = try Edit(string, mode: mode)
        defer { e.close() }
        e.editor.setSelection(anchor: accent.location + 1, head: family.location + 2)
        for change in [TextRunStyle(fontSize: 44), .init(color: Self.red), .init(tracking: 50), .init(baselineShift: 6),
                       .init(isUnderlined: true), .init(isStrikethrough: true)] {
            e.session.restyleEditedCharacter(change)
            e.session.finishRestylingEditedText()
        }
        #expect(e.text.runs.map(\.range) == [styled], "\(e.text.runs)")
        let style = try #require(e.text.runs.first?.style)
        let color = e.session.document.constrainColor(Self.red)
        #expect(style == TextRunStyle(fontSize: 44, color: color, tracking: 50, isUnderlined: true, isStrikethrough: true, baselineShift: 6))
        if mode == .grayscale { #expect(color.r == color.g && color.g == color.b && color != Self.red) }
        #expect(e.text.fontSize == 30 && e.text.color == .black && e.text.string == string)
        #expect(e.editor.anchor == accent.location + 1 && e.editor.head == family.location + 2)
        #expect(e.steps.isEmpty)

        let edited = e.text
        e.session.endTextEditing(commit: true)
        #expect(e.steps == ["Edit Type Layer"])
        #expect(e.text == edited && e.session.committedDocument.layer(e.id)?.raster?.surface.format == e.format)
        e.session.undo()
        #expect(e.text == TextContent(string: string, fontSize: 30, origin: Edit.origin))
        e.session.redo()
        #expect(e.text == edited)
    }

    /// With every letter selected the layer's own settings change, so it is left without overrides.
    @Test func selectingEverythingRestylesTheLayer() throws {
        let e = try Edit("Ham")
        defer { e.close() }
        e.style(.init(fontSize: 50, color: Self.red), 1, 1)
        e.editor.selectAll()
        e.session.restyleEditedCharacter(.init(fontSize: 60))
        #expect(e.text.fontSize == 60 && e.text.runs == [TextRun(range: NSRange(location: 1, length: 1), style: .init(color: Self.red))])
    }

    @Test func eachChangeIsOneStepOfTheEditAndUndoRestoresTheSelection() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        let plain = e.text
        e.editor.setSelection(anchor: 5, head: 2)
        // A drag: many values, one step.
        for size in [31.0, 40, 52] { e.session.restyleEditedCharacter(.init(fontSize: size)) }
        e.session.finishRestylingEditedText()
        let sized = e.text
        for tone in [Float(0.2), 0.5, 0.8] { e.session.restyleEditedCharacter(.init(color: RGBA(r: tone, g: 0, b: 0))) }
        e.session.finishRestylingEditedText()
        let colored = e.text
        #expect(sized.runs.map(\.range) == [NSRange(location: 2, length: 3)] && colored.runs.first?.style.fontSize == 52)
        // Setting what it already has is no step.
        e.session.restyleEditedCharacter(.init(fontSize: 52))
        e.session.finishRestylingEditedText()

        e.editor.setSelection(anchor: 7, head: 7)
        e.editor.undo()
        #expect(e.text == sized && e.editor.anchor == 5 && e.editor.head == 2)
        e.editor.undo()
        #expect(e.text == plain && e.editor.anchor == 5 && e.editor.head == 2 && !e.editor.canUndo)
        e.editor.redo()
        #expect(e.text == sized)
        e.editor.redo()
        #expect(e.text == colored && !e.editor.canRedo)
        e.session.endTextEditing(commit: false)
        #expect(e.text == plain && e.steps.isEmpty)
    }

    /// The letters typed over a selection look like the first one they replace, which is also what the panel showed.
    @Test func typingOverASelectionKeepsItsStyle() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        e.style(.init(color: Self.red), 3, 4)
        e.editor.setSelection(anchor: 3, head: 7)
        e.editor.insert("let")
        #expect(e.text.string == "Hamlet")
        #expect(e.text.runs == [TextRun(range: NSRange(location: 3, length: 3), style: .init(color: Self.red))])
    }

    // MARK: A caret

    @Test func aCaretStylesWhatIsTypedNext() throws {
        let e = try Edit("Ham")
        defer { e.close() }
        let plain = e.text
        e.editor.setSelection(anchor: 1, head: 1)
        e.session.restyleEditedCharacter(.init(color: Self.red))
        e.session.restyleEditedCharacter(.init(baselineShift: 5))
        #expect(e.text == plain, "there is nothing to style yet")
        e.editor.insert("x")
        e.editor.insert("😀")
        let typed = TextRun(range: NSRange(location: 1, length: 3), style: .init(color: Self.red, baselineShift: 5))
        #expect(e.text.string == "Hx😀am" && e.text.runs == [typed])

        // Dropped when the caret moves away.
        e.editor.setSelection(anchor: 6, head: 6)
        e.session.restyleEditedCharacter(.init(isUnderlined: true))
        e.editor.move(.left, extend: false)
        e.editor.move(.right, extend: false)
        e.editor.insert("!")
        #expect(e.text.string == "Hx😀am!" && e.text.runs == [typed])
        e.session.endTextEditing(commit: true)
        #expect(e.steps == ["Edit Type Layer"] && e.text.runs == [typed])
    }

    @Test func undoTakesBackACaretsStyle() throws {
        let e = try Edit("Ham")
        defer { e.close() }
        let plain = e.text
        e.editor.setSelection(anchor: 3, head: 3)
        for size in [31.0, 40, 52] { e.session.restyleEditedCharacter(.init(fontSize: size)) }
        e.session.finishRestylingEditedText()
        e.editor.insert("s")
        e.editor.undo()
        #expect(e.text == plain)
        e.editor.redo()
        #expect(e.text.runs == [TextRun(range: NSRange(location: 3, length: 1), style: .init(fontSize: 52))])
        e.editor.undo()
        #expect(e.editor.canUndo, "the size is a step of its own")
        e.editor.undo()
        #expect(!e.editor.canUndo)
        e.editor.insert("s")
        #expect(e.text.string == "Hams" && e.text.runs.isEmpty)
    }

    /// A new text layer has no letter to style, so its own settings change.
    @Test func anEmptyLayerTakesTheStyleItself() throws {
        let e = try Edit("")
        defer { e.close() }
        e.session.restyleEditedCharacter(.init(fontSize: 60))
        e.session.restyleEditedCharacter(.init(baselineShift: 4))
        e.editor.insert("Hi")
        #expect(e.text.fontSize == 60)
        #expect(e.text.runs == [TextRun(range: NSRange(location: 0, length: 2), style: .init(baselineShift: 4))])
    }

    /// An input method replaces what it wrote with every key, and the accent menu replaces the letter held down.
    @Test func aCaretsStyleSurvivesCompositionAndAccents() throws {
        let e = try Edit("Ham")
        defer { e.close() }
        let view = e.editor.view, none = NSRange(location: NSNotFound, length: 0)
        e.editor.setSelection(anchor: 3, head: 3)
        e.session.restyleEditedCharacter(.init(color: Self.red))
        for s in ["k", "か", "かn"] { view.setMarkedText(s, selectedRange: NSRange(location: s.utf16.count, length: 0), replacementRange: none) }
        e.editor.discardComposition()
        #expect(e.text.string == "Ham")
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        view.insertText("蚊", replacementRange: none)
        #expect(e.text.string == "Ham蚊" && e.text.runs == [TextRun(range: NSRange(location: 3, length: 1), style: .init(color: Self.red))])

        e.editor.setSelection(anchor: 0, head: 0)
        e.session.restyleEditedCharacter(.init(isUnderlined: true))
        e.editor.insert("e")
        view.insertText("é", replacementRange: NSRange(location: 0, length: 1))
        #expect(e.text.string == "éHam蚊" && e.text.runs.first == TextRun(range: NSRange(location: 0, length: 1), style: .init(isUnderlined: true)))
    }

    // MARK: The options bar

    /// The canvas calls `typeStyleChanged` for each change in the options bar.
    @Test func theOptionsBarStylesTheSameLetters() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        e.editor.setSelection(anchor: 1, head: 3)
        e.session.options.vector.fontSize = 72
        e.editor.typeStyleChanged()
        e.session.app.foregroundColor = Self.red
        e.editor.typeStyleChanged()
        #expect(e.text.runs == [TextRun(range: NSRange(location: 1, length: 2), style: .init(fontSize: 72, color: Self.red))])
        e.editor.setSelection(anchor: 7, head: 7)
        e.session.options.vector.fontSize = 90
        e.editor.typeStyleChanged()
        e.editor.insert("s")
        #expect(e.text.fontSize == 30 && e.text.runs.last == TextRun(range: NSRange(location: 7, length: 1), style: .init(fontSize: 90)))
        #expect(e.text.runs.count == 2)
    }

    // MARK: A locked layer

    @Test func lockingTheLayerEndsTheEditWithoutTheChange() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        let panel = try e.openPanel()
        e.editor.setSelection(anchor: 1, head: 3)
        e.session.restyleEditedCharacter(.init(fontSize: 50))
        let before = e.text
        e.session.document.updateLayer(e.id) { $0.locks = .pixels }
        e.session.restyleEditedCharacter(.init(fontSize: 80))
        #expect(e.editor.isEnded && e.text == before)
        #expect(e.session.textEditingLayerID == nil)
        #expect(panel.wait { panel.field("Baseline")?.isEnabled == false && panel.field("Size")?.isEnabled == false })
    }

    // MARK: The panel

    @Test func thePanelShowsTheSelectionsStyleAndWhatIsMixed() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        e.style(.init(fontName: "Courier", fontSize: 48, color: Self.red, tracking: 25, isUnderlined: true, isStrikethrough: true,
                      baselineShift: 8), 3, 4)
        let panel = try e.openPanel()
        func number(_ label: String) -> String { panel.field(label).map { $0.value } ?? "none" }
        func state(_ label: String) -> String { panel.elements.first { $0.label == label && $0.role == .checkBox }?.value ?? "none" }

        e.editor.setSelection(anchor: 0, head: 2)
        #expect(panel.wait { number("Size").hasPrefix("30") }, "\(number("Size"))")
        #expect(number("Baseline").hasPrefix("0") && state("Underline") != "Mixed")
        e.editor.setSelection(anchor: 5, head: 5)
        #expect(panel.wait { number("Size").hasPrefix("48") }, "\(number("Size"))")
        #expect(number("Tracking").hasPrefix("25") && number("Baseline").hasPrefix("8"))
        #expect(panel.button("Font family")?.value == "Courier")

        e.editor.setSelection(anchor: 2, head: 5)
        #expect(panel.wait { number("Size") == "Mixed" }, "\(number("Size"))")
        #expect(number("Tracking") == "Mixed" && number("Baseline") == "Mixed")
        #expect(panel.slider("Size")?.value == "Mixed")
        #expect(state("Underline") == "Mixed" && state("Strikethrough") == "Mixed")
        #expect(panel.button("Font family")?.value == "Mixed" && panel.button("Color")?.value == "Mixed")
        #expect(panel.elements.contains { $0.label == "Style" && $0.value == "Mixed" && !$0.isEnabled })
        let field = try #require((panel.field("Size")?.node as? NSCell)?.controlView as? NSTextField)
        #expect(field.stringValue == "" && (field.placeholderString ?? "") == "" && (field.placeholderAttributedString?.string ?? "") == "")

        // Editing a mixed field sets it for the selection, and only there. Nothing else is evened out.
        #expect(panel.type("36", into: "Size"))
        #expect(panel.wait { number("Size").hasPrefix("36") }, "\(number("Size"))")
        func size(_ i: Int) -> Double? { e.text.characterStyle(in: NSRange(location: i, length: 1)).fontSize }
        #expect((0..<7).map(size) == [30, 30, 36, 36, 36, 48, 48])
        #expect(number("Tracking") == "Mixed" && panel.button("Color")?.value == "Mixed")
        #expect(e.press("Underline", in: panel))
        #expect(e.text.characterStyle(in: NSRange(location: 2, length: 3)).isUnderlined == true)
        #expect(e.text.characterStyle(in: NSRange(location: 0, length: 2)).isUnderlined == false)
        #expect(panel.wait { state("Underline") != "Mixed" })
        #expect(e.editor.selection == NSRange(location: 2, length: 3) && e.session.textEditingLayerID == e.id)
        e.editor.undo()
        #expect(e.text.characterStyle(in: NSRange(location: 2, length: 3)).isUnderlined == nil)
        e.editor.undo()
        #expect((0..<7).map(size) == [30, 30, 30, 48, 48, 48, 48] && !e.editor.canUndo)
        #expect(panel.wait { number("Size") == "Mixed" })
    }

    @Test func aSliderOfAMixedSettingIsOneStep() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        e.style(.init(tracking: 100), 3, 4)
        let panel = try e.openPanel()
        e.editor.setSelection(anchor: 1, head: 5)
        #expect(panel.wait { panel.field("Tracking")?.value == "Mixed" })
        for _ in 0..<3 { #expect(panel.step("Tracking", up: true)) }
        let range = NSRange(location: 1, length: 4)
        #expect(e.text.characterStyle(in: range).tracking == 3, "it starts from the first letter")
        // The slider ends its step once it has been still for a moment.
        e.session.finishRestylingEditedText()
        e.editor.undo()
        #expect(e.text.characterStyle(in: range).tracking == nil && !e.editor.canUndo)
    }

    /// Clicking in the text leaves a field after the selection has changed: its number stays with the letters it was for.
    @Test func leavingAFieldLeavesTheNextSelectionAlone() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        let panel = try e.openPanel(hasKeyboard: true)
        for (label, entry) in [("Size", "50"), ("Size", "9999"), ("Tracking", "77"), ("Baseline", "-5")] {
            e.editor.setSelection(anchor: 0, head: 2)
            panel.settle()
            #expect(panel.type(entry, into: label, leaving: false))
            let typed = e.text
            #expect(typed.runs.map(\.range) == [NSRange(location: 0, length: 2)])
            e.editor.setSelection(anchor: 4, head: 6)
            panel.window.makeFirstResponder(nil)
            for _ in 0..<5 { panel.settle() }
            #expect(e.text == typed, "\(label) \(entry)")
        }
        #expect(e.text.runs.first?.style == TextRunStyle(fontSize: 1296, tracking: 77, baselineShift: -5))
    }

    @Test func theColorPickerKeepsTheSelection() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        e.style(.init(color: Self.red), 3, 4)
        let panel = try e.openPanel(hasKeyboard: true)
        e.editor.setSelection(anchor: 5, head: 2)
        #expect(panel.wait { panel.button("Color")?.value == "Mixed" })
        #expect(panel.press("Color"))
        let picker = try #require(panel.popover())
        #expect(e.session.textEditingLayerID == e.id && !e.editor.isEnded)
        #expect(e.editor.anchor == 5 && e.editor.head == 2 && e.text.color == .black && e.text.runs.count == 1, "opening changes nothing")
        let range = NSRange(location: 2, length: 3)

        #expect(picker.type("3366CC", into: "Hex"))
        let blue = try #require(RGBA(hex: "3366CC"))
        #expect(panel.wait { e.text.characterStyle(in: range).color == blue }, "\(e.text.runs)")
        #expect(e.text.characterStyle(in: NSRange(location: 0, length: 2)).color == .black)
        #expect(e.text.characterStyle(in: NSRange(location: 5, length: 2)).color == Self.red)
        #expect(e.editor.anchor == 5 && e.editor.head == 2 && e.session.textEditingLayerID == e.id)

        // A picker still open when the selection moves has nothing to say about the new one.
        let before = e.text
        #expect(picker.type("200", into: "Red", leaving: false))
        let typed = e.text
        #expect(typed != before)
        e.editor.setSelection(anchor: 0, head: 1)
        picker.window.makeFirstResponder(nil)
        for _ in 0..<5 { picker.settle() }
        panel.closePopover()
        #expect(e.text == typed)
        #expect(e.session.textEditingLayerID == e.id && e.steps.isEmpty)
    }

    /// Return accepts the color the picker opened with, the first letter's, for a selection of several colors.
    @Test func returnInThePickerEvensOutAMixedColor() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        e.style(.init(color: Self.red), 3, 4)
        let panel = try e.openPanel(hasKeyboard: true)
        e.editor.setSelection(anchor: 2, head: 5)
        #expect(panel.wait { panel.button("Color")?.value == "Mixed" })
        #expect(panel.press("Color"))
        let picker = try #require(panel.popover())
        #expect(picker.type("000000", into: "Hex", leaving: false))
        ((picker.field("Hex")?.node as? NSCell)?.controlView as? NSTextField)?.currentEditor()?.insertNewline(nil)
        #expect(panel.wait { e.text.characterStyle(in: NSRange(location: 2, length: 3)).color == .black }, "\(e.text.runs)")
        panel.closePopover()
    }

    /// With no edit open the same fields set the whole layer.
    @Test func withNoEditOpenTheBaselineIsTheLayers() throws {
        let e = try Edit("Hamburg", editing: false)
        defer { e.close() }
        let panel = try e.openPanel()
        #expect(panel.wait { panel.field("Baseline")?.value.hasPrefix("0") == true })
        #expect(panel.type("12", into: "Baseline"))
        let whole = NSRange(location: 0, length: 7)
        #expect(e.text.characterStyle(in: whole).baselineShift == 12 && e.steps == ["Edit Type"])
        #expect(panel.type("50", into: "Size"))
        #expect(e.text.fontSize == 50 && e.text.characterStyle(in: whole).baselineShift == 12 && e.steps.count == 2)
        #expect(panel.type("50", into: "Size"))
        #expect(e.steps.count == 2, "the same number is no step")
        e.session.undo()
        e.session.undo()
        #expect(e.text.runs.isEmpty && e.text.fontSize == 30)
        #expect(panel.wait { panel.field("Baseline")?.value.hasPrefix("0") == true })
        e.session.redo()
        #expect(panel.wait { panel.field("Baseline")?.value.hasPrefix("12") == true })
        e.session.perform("Style") { d in
            d.updateLayer(e.id) {
                guard case .text(let t, let raster) = $0.content else { return }
                $0.content = .text(t.applyingCharacterStyle(.init(baselineShift: -3), to: NSRange(location: 0, length: 2)), rendered: raster)
            }
        }
        #expect(panel.wait { panel.field("Baseline")?.value == "Mixed" })
    }

    /// Return finishes the number and shows what became of it. The keyboard stays, and leaving adds nothing.
    @Test func returnFinishesANumberWithNoEditOpen() throws {
        let e = try Edit("Hamburg", editing: false)
        defer { e.close() }
        let panel = try e.openPanel(hasKeyboard: true)
        for (entry, size) in [("72", 72.0), ("9999", 1296)] {
            #expect(panel.type(entry, into: "Size", leaving: false))
            let field = try #require((panel.field("Size")?.node as? NSCell)?.controlView as? NSTextField)
            field.currentEditor()?.insertNewline(nil)
            #expect(panel.wait { field.stringValue == String(Int(size)) }, "\(field.stringValue)")
            panel.window.makeFirstResponder(nil)
            for _ in 0..<5 { panel.settle() }
            #expect(e.text.fontSize == size)
        }
        #expect(e.steps == ["Edit Type", "Edit Type"])
    }

    /// A keystroke must not redraw a panel.
    @Test func typingInsideOneStylePublishesNothing() throws {
        let e = try Edit("Hamburg")
        defer { e.close() }
        e.style(.init(color: Self.red), 3, 4)
        e.editor.setSelection(anchor: 5, head: 5)
        func published(_ body: () -> Void) -> Bool {
            final class Flag: @unchecked Sendable { var isSet = false }
            let flag = Flag()
            withObservationTracking { _ = EditedTypeStyle.shared.style(of: e.id, in: e.session) } onChange: { flag.isSet = true }
            body()
            return flag.isSet
        }
        for i in 0..<100 { #expect(!published { e.editor.insert(i % 9 == 8 ? " " : "x") }) }
        #expect(e.text.string.utf16.count == 107 && e.text.runs.count == 1)
        #expect(!published { e.editor.move(.left, extend: false) }, "the caret moved inside the same style")
        #expect(published { e.editor.setSelection(anchor: 1, head: 1) }, "the caret moved into another style")
        #expect(published { e.session.restyleEditedCharacter(.init(fontSize: 90)) })
    }

    // MARK: Support

    /// One text layer in a session, with the inline editor open on it.
    @MainActor final class Edit {
        static let origin = CGPoint(x: 20, y: 60)
        let session: EditorSession
        let id: LayerID
        let format: PixelFormat?
        private let host = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        private var opened: InlineTextEditorController?
        var editor: InlineTextEditorController { opened! }
        private var panel: HostedPanel?

        init(_ string: String, mode: Mode = .rgb8, box: CGSize? = nil, locks: LayerLocks = [], editing: Bool = true) throws {
            _ = NSApplication.shared
            let defaults = TestDefaults.make("text-selection-style")
            let app = AppModel(swatchDefaults: defaults)
            app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
            app.openWindow = nil
            let pixels: PixelFormat = switch mode {
            case .rgb8, .grayscale: .rgba8
            case .rgb16, .lab: .rgba16u
            case .rgb32: .rgba32f
            }
            var document = Document(size: IntSize(width: 500, height: 200), pixelFormat: pixels)
            var text = TextContent(string: string, fontSize: 30, origin: Self.origin)
            text.boxSize = box
            var layer = Layer(name: "Type", content: .text(text, rendered: TextRenderer.render(text, colorSpace: document.colorSpace, format: pixels)))
            layer.locks = locks
            document.layers = [layer]
            document.setActiveLayer(layer.id)
            if mode == .grayscale { document.convertColorMode(to: .grayscale, depth: .eight) }
            if mode == .lab { document.convertColorMode(to: .lab, depth: .sixteen) }
            id = layer.id
            format = document.layer(layer.id)?.raster?.surface.format
            session = EditorSession(document: document, name: "Type", app: app, viewDefaults: defaults)
            guard editing else { return }
            session.beginTextEditing(layerID: id)
            try #require(session.textEditingLayerID == id)
            opened = InlineTextEditorController(session: session, layerID: id, hostView: host)
        }

        func close() {
            if opened != nil { session.endTextEditing(commit: false) }
            panel?.close()
        }

        var text: TextContent {
            if case .text(let t, _)? = session.document.layer(id)?.content { t } else { TextContent() }
        }
        /// The steps since the document opened.
        var steps: [String] { session.history.entries.dropFirst().map(\.name) }

        /// Gives letters a style as the document holds it, from outside the editor.
        func style(_ style: TextRunStyle, _ location: Int, _ length: Int) {
            let styled = text.applyingCharacterStyle(style, to: NSRange(location: location, length: length))
            session.updateText(id, styled, commit: nil)
            editor.documentDidChange()
        }

        func openPanel(hasKeyboard: Bool = false) throws -> HostedPanel {
            let controller = PropertiesController(session: session, app: session.app,
                                                  prefs: CanvasPreferences(defaults: TestDefaults.make("text-selection-style-panel")))
            let hosted = HostedPanel(Host(controller: controller), size: CGSize(width: 300, height: 1100), hasKeyboard: hasKeyboard)
            panel = hosted
            try #require(hosted.wait { hosted.field("Size") != nil }, "Properties shows no type settings")
            return hosted
        }

        /// Chooses an item of a menu in the panel. The menu is built from the same views without showing it.
        func choose(_ title: String, from name: String, in panel: HostedPanel) -> Bool {
            guard let layer = session.document.layer(id), panel.elements.contains(where: { $0.label == name && $0.isEnabled }) else { return false }
            let prefs = CanvasPreferences(defaults: TestDefaults.make("text-selection-style-menu"))
            let root = NSHostingMenu(rootView: PropertiesEditors.content(for: layer).environment(session).environment(session.app).environment(prefs))
            root.update()
            for menu in root.items.compactMap(\.submenu) {
                menu.update()
                let index = menu.indexOfItem(withTitle: title)
                guard index >= 0, menu.items[index].isEnabled else { continue }
                menu.performActionForItem(at: index)
                for _ in 0..<3 { panel.settle() }
                return true
            }
            return false
        }

        func press(_ label: String, in panel: HostedPanel) -> Bool {
            guard let node = panel.elements.first(where: { $0.label == label && $0.role == .checkBox })?.node,
                  node.value(forKey: "accessibilityPerformPress") as? Bool == true else { return false }
            panel.settle()
            return true
        }

        private struct Host: NSViewRepresentable {
            let controller: PropertiesController
            func makeNSView(context: Context) -> PropertiesPanelView { controller.makeView() }
            func updateNSView(_ view: PropertiesPanelView, context: Context) {}
        }
    }
}
