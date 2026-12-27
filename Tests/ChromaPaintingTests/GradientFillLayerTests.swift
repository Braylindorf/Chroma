import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Gradient Fill layers made from the Layers panel and edited in Properties: the canvas, one step for each edit, undo, and
/// what can't be done. Everything goes through the hosted panels.
@MainActor @Suite(.serialized) struct GradientFillLayerTests {
    private typealias Panel = GradientFillPanel
    private static let red = Panel.red, blue = Panel.blue
    private static let redBlue = ColorGradient.twoColor(red, blue, name: "Red, Blue")

    // MARK: Create

    /// The new layer has the Gradient tool's gradient from bottom to top, sits where a Solid Color layer would and has the
    /// same mask. Neither takes anything from a selection.
    @Test(arguments: Panel.modes, [false, true]) func aNewLayerFillsTheCanvasWithTheToolsGradient(_ m: (ColorMode, BitDepth), _ selected: Bool) throws {
        var d = Panel.document(m.0, m.1)
        let below = d.layers[0].id, above = Layer.pixels("Above", format: d.pixelFormat)
        d.layers.append(above)
        d.setActiveLayer(below)
        if selected { d.selection = Selection(rect: IntRect(x: 4, y: 4, width: 9, height: 9), canvas: d.size) }
        let p = Panel(d)
        defer { p.close() }
        p.app.foregroundColor = .black
        p.app.backgroundColor = .white
        let plain = try p.canvas()
        try #require(p.chooseInFooter("Gradient"), "the footer's menu has no Gradient")

        #expect(p.steps == ["New Fill Layer"])
        let layer = try #require(p.session.document.activeLayer), fill = try #require(p.fill)
        #expect(p.session.document.layers.map(\.id) == [below, layer.id, above.id] && layer.name == "Gradient Fill 1")
        #expect(fill.style == .linear && fill.angle == 90 && fill.scale == 1 && fill.offset == .zero && fill.alignWithLayer)
        #expect(!fill.reverse && !fill.dither)
        #expect(fill.gradient.stops.map(\.color) == [p.session.foregroundColor, p.session.backgroundColor])
        let top = try p.pixel(5, 0), middle = try p.pixel(5, 19), bottom = try p.pixel(5, 39)
        #expect(top.x > 0.9 && bottom.x < 0.1 && top.w == 1 && bottom.w == 1, "\(top) \(bottom)")
        // A Bitmap canvas is black and white, also between the stops.
        #expect(m.0 == .bitmap ? [0, 1].contains(middle.x) : (0.3...0.7).contains(middle.x), "\(middle)")
        #expect(p.properties.wait { p.properties.field("Scale") != nil }, "Properties shows its settings")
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
    }

    @Test func aNewLayerGoesIntoAnEmptyGroupAndIsNumbered() throws {
        var d = Panel.document()
        let group = Layer.group("Group")
        d.layers.append(group)
        d.setActiveLayer(group.id)
        let p = Panel(d)
        defer { p.close() }
        try #require(p.chooseInFooter("Gradient"))
        #expect(p.session.document.layer(group.id)?.children?.map(\.name) == ["Gradient Fill 1"])
        try #require(p.chooseInFooter("Gradient"))
        #expect(p.session.document.layer(group.id)?.children?.map(\.name) == ["Gradient Fill 1", "Gradient Fill 2"])
        #expect(p.steps == ["New Fill Layer", "New Fill Layer"])
    }

    /// Whatever the Gradient tool would paint with, in the document's own numbers.
    @Test(arguments: Panel.modes) func theToolsGradientEntersInTheDocumentsColors(_ m: (ColorMode, BitDepth)) throws {
        let p = Panel(Panel.document(m.0, m.1))
        defer { p.close() }
        p.app.foregroundColor = Self.red
        p.app.backgroundColor = Self.blue
        let custom = ColorGradient(name: "Mine", stops: [.init(location: 0, color: Self.blue, midpoint: 0.3), .init(location: 0.4, color: Self.red.withAlpha(0.5)),
                                                         .init(location: 1, color: .white)])
        p.app.toolOptions.paint.customGradient = custom
        for preset in GradientPreset.allCases {
            p.app.toolOptions.paint.gradientPreset = preset
            try #require(p.chooseInFooter("Gradient"))
            let stops = try #require(p.fill?.gradient.stops)
            let s = p.session
            let expected: [RGBA] = switch preset {
            case .foregroundToBackground: [s.foregroundColor, s.backgroundColor]
            case .foregroundToTransparent: [s.foregroundColor, s.foregroundColor.withAlpha(0)]
            case .blackToWhite: [.black, .white].map(s.document.constrainInterfaceColor)
            case .custom: custom.stops.map { s.document.constrainInterfaceColor($0.color) }
            }
            #expect(stops.map(\.color) == expected, "\(preset)")
            if preset == .custom { #expect(stops.map(\.location) == [0, 0.4, 1] && stops.first?.midpoint == 0.3) }
            if m.0 == .grayscale || m.0 == .bitmap { #expect(stops.allSatisfy { $0.color.r == $0.color.g && $0.color.g == $0.color.b }) }
        }
        #expect(p.app.colorPanel.recents.isEmpty, "like the Gradient tool, it uses no single paint color")
    }

    // MARK: Edit

    /// Each control changes the canvas in one step, and the panel follows undo and redo.
    @Test(arguments: Panel.modes) func everySettingIsOneStepOnTheCanvas(_ m: (ColorMode, BitDepth)) async throws {
        let p = try Panel(GradientFill(gradient: .blackWhite, offset: SIMD2(0.25, -0.125)), m.0, m.1)
        defer { p.close() }
        func shown() -> [String?] {
            [p.menu("Style")?.value, p.text("Angle"), p.text("Scale")] + Panel.toggles.map { name in p.toggle(name).map { $0.isChecked.map { $0 ? "On" : "Off" } ?? $0.value } }
                + [p.properties.button("Reset position").map { $0.isEnabled ? "on" : "off" }]
        }
        let start = ["Linear", "90 °", "100 %", "Off", "Off", "On", "on"]
        #expect(p.properties.wait { shown() == start }, "\(shown())")
        let edits: [(String, () -> Bool, (GradientFill) -> Bool)] = [
            ("the style", { p.choose("Reflected", from: "Style") }, { $0.style == .reflected }),
            ("the angle", { p.properties.type("30", into: "Angle") }, { $0.angle == 30 }),
            ("the scale", { p.properties.type("40", into: "Scale") }, { $0.scale == 0.4 }),
            ("Reverse", { p.press("Reverse") }, { $0.reverse }),
            ("the position", { p.properties.press("Reset position") }, { $0.offset == .zero }),
            ("a preset", { p.choose("White, Black", from: "Presets") }, { $0.gradient.name == "White, Black" }),
        ]
        var canvases = [try p.canvas()], states = [shown()]
        for (i, (name, edit, done)) in edits.enumerated() {
            #expect(edit(), "\(name)")
            let fill = try #require(p.fill)
            #expect(done(fill), "\(name): \(fill)")
            #expect(p.steps == Array(repeating: "Modify Fill Layer", count: i + 1), "\(name): \(p.steps)")
            let canvas = try p.canvas()
            #expect(canvas != canvases[i], "\(name) changes the canvas")
            canvases.append(canvas)
            states.append(shown())
        }
        #expect(p.properties.button("Reset position")?.isEnabled == false)
        for i in stride(from: edits.count - 1, through: 0, by: -1) {
            p.session.undo()
            #expect(try p.canvas() == canvases[i])
            #expect(p.properties.wait { shown() == states[i] }, "undo \(edits[i].0): \(shown()) for \(states[i])")
        }
        for i in 1...edits.count {
            p.session.redo()
            #expect(try p.canvas() == canvases[i])
            #expect(p.properties.wait { shown() == states[i] }, "redo \(edits[i - 1].0): \(shown()) for \(states[i])")
        }
    }

    @Test func ditherAndAlignmentReachTheFill() throws {
        var mask = LayerMask(size: IntSize(width: 60, height: 10), fill: 255, origin: IntPoint(x: 0, y: 30))
        mask.defaultValue = 0
        let p = try Panel(GradientFill(gradient: .twoColor(RGBA(white: 0.5), RGBA(white: 0.52)))) { $0.mask = mask }
        defer { p.close() }
        let aligned = try p.canvas()
        #expect(p.press("Align with layer") && p.fill?.alignWithLayer == false)
        let free = try p.canvas()
        #expect(free != aligned, "the mask no longer frames the gradient")
        #expect(p.press("Dither") && p.fill?.dither == true)
        #expect(p.press("Dither") && p.fill?.dither == false)
        #expect(try p.canvas() == free)
        #expect(p.press("Align with layer"))
        #expect(try p.canvas() == aligned)
        #expect(p.steps.count == 4)
    }

    /// The canvas follows a drag, which is one step however far it goes. Nothing else is rebuilt until it ends.
    @Test(arguments: ["Scale", "Angle"]) func aDragIsLiveAndOneStep(_ control: String) async throws {
        let p = try Panel(GradientFill(gradient: Self.redBlue), editorOnly: true)
        defer { p.close() }
        let frame = try #require(p.properties.slider(control)?.frame)
        let y = frame.midY, rows = p.session.structureRevision, key = p.session.layerRows.row(p.id)?.thumbnails
        var seen = [try p.canvas()], values: [GradientFill] = []
        // Around the dial, or along the slider.
        let path = control == "Scale" ? [0.5, 0.3, 0.6, 0.8].map { NSPoint(x: frame.minX + frame.width * $0, y: y) }
            : [0, 130, 180, 300].map { NSPoint(x: frame.midX + 16 * cos($0 * .pi / 180), y: y + 16 * sin($0 * .pi / 180)) }
        try await p.drag(path) { _ in
            let canvas = try p.canvas()
            #expect(canvas != seen.last, "the canvas follows")
            seen.append(canvas)
            values.append(try #require(p.fill))
            #expect(p.steps.isEmpty && p.session.structureRevision == rows && p.session.layerRows.row(p.id)?.thumbnails == key)
            #expect(p.session.document.activeLayer?.raster == nil, "the fill stays live")
        }
        #expect(p.steps == ["Modify Fill Layer"], "\(p.steps)")
        if control == "Angle" { #expect(values.map(\.angle) == [130, 180, -60]) }
        #expect(p.fill == values.last && Set(values.map { control == "Scale" ? $0.scale : $0.angle }).count == values.count)
        #expect(try p.canvas() == seen.last)
        p.session.undo()
        #expect(try p.canvas() == seen.first && p.fill?.gradient == Self.redBlue)
        #expect(p.properties.wait { p.text("Scale") == "100 %" && p.text("Angle") == "90 °" })
    }

    /// Steps of a slider or the dial are recorded once they stop.
    @Test(arguments: ["Scale", "Angle"]) func stepsOfTheKeyboardAreOneStep(_ control: String) async throws {
        let p = try Panel(GradientFill(gradient: Self.redBlue))
        defer { p.close() }
        for _ in 0..<3 { #expect(p.properties.step(control, up: true)) }
        #expect(await eventually(step: { p.properties.settle() }) { !p.steps.isEmpty })
        #expect(p.steps == ["Modify Fill Layer"] && (control == "Scale" ? p.fill?.scale == 1.03 : p.fill?.angle == 93))
    }

    /// A stop dragged off its lane goes once, also when the pointer comes back.
    @Test func stopsMoveAppearAndGo() async throws {
        let three = ColorGradient(name: "Three", stops: [.init(location: 0, color: Self.red), .init(location: 0.5, color: .white), .init(location: 1, color: Self.blue)])
        let p = try Panel(GradientFill(gradient: three), editorOnly: true)
        defer { p.close() }
        let lane = try #require(p.properties.elements.first { $0.label == "Gradient stops" }?.frame)
        func at(_ x: Double, down: Double = 0) -> NSPoint { NSPoint(x: lane.minX + lane.width * x, y: lane.midY - down) }
        let before = try p.canvas()
        try await p.drag([at(0.5), at(0.6), at(0.75)]) { _ in #expect(p.steps.isEmpty) }
        #expect(p.steps.count == 1 && p.fill?.gradient.stops.count == 3 && abs((p.fill?.gradient.stops[1].location ?? 0) - 0.75) < 0.01)
        #expect(try p.canvas() != before)
        try await p.drag([at(0.25), at(0.3)])
        #expect(p.steps.count == 2 && p.fill?.gradient.stops.count == 4)
        p.session.undo()
        #expect(p.properties.wait { p.properties.elements.contains { $0.label == "Gradient stops" && $0.value.hasPrefix("3 stops, selected") } }, "another stop is selected")
        #expect(p.properties.field("Location") != nil)
        p.session.redo()
        #expect(p.properties.wait { p.properties.elements.contains { $0.label == "Gradient stops" && $0.value.hasPrefix("4 stops") } })
        try await p.drag([at(0.3), at(0.3, down: 20), at(0.3, down: 60), at(0.3, down: 70), at(0.3, down: 10)], still: [1, 3, 4])
        #expect(p.steps.count == 3 && p.fill?.gradient.stops.count == 3, "\(p.steps) \(p.fill?.gradient.stops.count ?? 0)")
        #expect(p.properties.type("10", into: "Location"))
        #expect(p.steps.count == 4 && p.fill?.gradient.stops.first?.location == 0.1)
        #expect(p.properties.press("Delete stop") && p.fill?.gradient.stops.count == 2 && p.steps.count == 5)
        #expect(p.properties.button("Delete stop")?.isEnabled == false)
        #expect(p.steps.allSatisfy { $0 == "Modify Fill Layer" })
        for _ in 0..<5 { p.session.undo() }
        #expect(p.fill?.gradient == three)
        #expect(try p.canvas() == before)
    }

    // MARK: Numbers

    /// Looking at a number changes nothing, also when the fill has one the field rounds or wouldn't take: a resized canvas
    /// and opened files give such values.
    @Test func numbersStayUntilTheyAreTyped() throws {
        for (angle, scale, shown) in [(35.4, 0.8234, ["35 °", "82 %"]), (270, 14.5, ["-90 °", "1450 %"]), (-540.2, 0.0004, ["180 °", "0 %"])] {
            let fill = GradientFill(gradient: Self.redBlue, angle: angle, scale: scale)
            let p = try Panel(fill)
            defer { p.close() }
            #expect(p.properties.wait { [p.text("Angle"), p.text("Scale")] == shown }, "\(p.text("Angle") ?? "") \(p.text("Scale") ?? "")")
            for field in ["Angle", "Scale", "Location"] { #expect(p.properties.type(nil, into: field)) }
            #expect(p.properties.type(String(shown[1].dropLast(2)), into: "Scale"))
            #expect(p.fill == fill && p.steps.isEmpty, "\(p.steps) \(String(describing: p.fill))")
            #expect(p.properties.type("25", into: "Scale") && p.properties.type("12", into: "Angle"))
            #expect(p.fill?.scale == 0.25 && p.fill?.angle == 12 && p.steps.count == 2)
        }
    }

    @Test func typingAppliesLiveAndLimitsWhatItTakes() throws {
        let p = try Panel(GradientFill(gradient: Self.redBlue), hasKeyboard: true)
        defer { p.close() }
        #expect(p.properties.type("60", into: "Scale", leaving: false))
        #expect(p.fill?.scale == 0.6 && p.steps.isEmpty, "typing shows on the canvas before it is a step")
        // Escape has nothing to put back, as in the other editors' fields: what was typed is applied.
        p.properties.key(.escape)
        p.properties.window.makeFirstResponder(nil)
        p.properties.settle()
        #expect(p.fill?.scale == 0.6 && p.steps == ["Modify Fill Layer"])
        #expect(p.properties.type("0", into: "Scale") && p.fill?.scale == 0.01)
        #expect(p.properties.type("99999", into: "Scale") && p.fill?.scale == 10)
        #expect(p.properties.type("500", into: "Angle") && p.fill?.angle == 180)
        let steps = p.steps, fill = p.fill
        #expect(p.properties.type("wide", into: "Scale"))
        #expect(p.fill == fill && p.steps == steps, "text that is no number changes nothing")
    }

    /// Away and back, the same setting again, and the position that is already centered.
    @Test func editsThatChangeNothingAreNoStep() throws {
        let p = try Panel(GradientFill(gradient: .blackWhite), hasKeyboard: true)
        defer { p.close() }
        let canvas = try p.canvas(), fill = p.fill
        #expect(p.choose("Linear", from: "Style") && p.choose("Black, White", from: "Presets"))
        #expect(p.properties.type("30", into: "Angle", leaving: false) && p.fill?.angle == 30)
        #expect(p.properties.type("90", into: "Angle"))
        #expect(p.properties.button("Reset position")?.isEnabled == false && p.properties.button("Reset position")?.help.isEmpty == false)
        _ = p.properties.press("Reset position")
        #expect(p.fill == fill && p.steps.isEmpty, "\(p.steps)")
        #expect(try p.canvas() == canvas)
    }

    // MARK: Colors

    /// Stops take the colors the document can hold, while the picker is still open and after.
    @Test(arguments: Panel.modes) func aStopsColorStaysInTheMode(_ m: (ColorMode, BitDepth)) throws {
        let p = try Panel(GradientFill(gradient: .blackWhite), m.0, m.1)
        defer { p.close() }
        let before = try p.canvas()
        #expect(p.properties.press("Stop color"))
        let picker = try #require(p.properties.popover())
        #expect(picker.type("C81E64", into: "Hex"))
        let color = try #require(p.fill?.gradient.stops.first?.color), typed = try #require(RGBA(hex: "C81E64"))
        #expect(color == p.session.document.constrainInterfaceColor(typed), "\(color)")
        if [.grayscale, .bitmap].contains(m.0) { #expect(color.r == color.g && color.g == color.b) }
        p.properties.closePopover()
        #expect(p.fill?.gradient.stops.first?.color == color)
        if m.0 == .bitmap {
            // The pink is black in a bitmap, as the stop was.
            #expect(p.steps.isEmpty && color == .black)
        } else {
            #expect(p.steps == ["Modify Fill Layer"], "\(p.steps)")
            #expect(try p.canvas() != before)
            p.session.undo()
        }
        #expect(try p.canvas() == before)
        // Presets are sRGB, as in the Gradient tool.
        #expect(p.choose("Sunset", from: "Presets"))
        let sunset = try #require(GradientEditor.presets.first { $0.name == "Sunset" })
        #expect(p.fill?.gradient.stops.map(\.color) == sunset.stops.map { p.session.document.constrainInterfaceColor($0.color) })
    }

    /// Presets saved in the Gradients panel are offered too, also two with one name.
    @Test func savedPresetsAreOffered() throws {
        let mine = ColorGradient.twoColor(Self.blue, .white, name: "Mine"), other = ColorGradient.twoColor(.white, Self.red, name: "Mine")
        let p = try Panel(GradientFill(gradient: .blackWhite), saved: [mine, other])
        defer { p.close() }
        #expect(p.choose("Mine", from: "Presets") && p.fill?.gradient == mine)
        #expect(p.steps == ["Modify Fill Layer"])
        #expect(p.choose("Sunset", from: "Presets") && p.fill?.gradient.name == "Sunset")
    }

    // MARK: Locked and hidden

    @Test func aLockedLayersSettingsAreOffAndSayWhy() throws {
        let p = try Panel(GradientFill(gradient: Self.redBlue, offset: SIMD2(0.1, 0)))
        defer { p.close() }
        let fill = p.fill, id = p.id
        let controls = { p.properties.elements.filter { (["Style", "Presets", "Angle", "Scale", "Location", "Stop color", "Reset position"] + Panel.toggles).contains($0.label) } }
        #expect(controls().count >= 12 && controls().allSatisfy(\.isEnabled), "\(controls().map(\.label))")
        for locks: LayerLocks in [.pixels, .all] {
            p.session.setLocks(id, locks)
            #expect(p.properties.wait { !controls().contains(where: \.isEnabled) }, "\(controls().filter(\.isEnabled).map(\.label))")
            let steps = p.steps
            _ = p.press("Reverse")
            _ = p.properties.press("Reset position")
            _ = p.properties.step("Scale", up: true)
            #expect(!p.choose("Radial", from: "Style") && p.fill == fill && p.steps == steps)
        }
        // The other locks and a hidden layer leave the settings alone, as for a Solid Color layer.
        for locks: LayerLocks in [.position, .transparency, []] {
            p.session.setLocks(id, locks)
            #expect(p.properties.wait { controls().allSatisfy(\.isEnabled) })
        }
        p.session.setVisibility(id, false)
        let hidden = try p.canvas()
        #expect(p.press("Reverse") && p.fill?.reverse == true && p.steps.last == "Modify Fill Layer")
        #expect(try p.canvas() == hidden)
        p.session.setVisibility(id, true)
        #expect(try p.canvas() != hidden)
    }

    @Test func nativeCMYKHasNoFillLayers() throws {
        let app = AppModel(swatchDefaults: TestDefaults.make("gradient-fill-ink"))
        app.openWindow = nil
        let s = try app.createInkDocument(NewDocumentSpec(size: IntSize(width: 24, height: 16), colorMode: .cmyk), profile: CMYKProfile.generic())
        let panel = HostedPanel(LayersPanel().environment(s).environment(app), size: CGSize(width: 322, height: 420))
        defer { panel.close() }
        let button = { panel.elements.first { $0.label == "New fill or adjustment layer" } }
        #expect(panel.wait { button()?.isEnabled == false })
        #expect(button()?.help == "Adjustment and fill layers are unavailable for native CMYK plates.")
    }

    // MARK: Names

    @Test(arguments: [ColorScheme.light, .dark]) func everyControlHasANameAndHelp(_ scheme: ColorScheme) throws {
        let p = try Panel(GradientFill(gradient: Self.redBlue, offset: SIMD2(0.1, 0)), editorOnly: true)
        defer { p.close() }
        p.properties.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        p.properties.settle()
        #expect(p.properties.elements.contains { $0.role.rawValue == "AXHeading" && $0.label == "Gradient Fill" })
        let passive: Set<NSAccessibility.Role> = [.group, .staticText, .image, .window, .scrollArea]
        let controls = p.properties.elements.filter { !passive.contains($0.role) && $0.role.rawValue != "AXHeading" && !($0.role == .unknown && $0.label.isEmpty) }
        #expect(controls.count >= 11, "\(controls.map(\.label))")
        for c in controls { #expect(!c.label.isEmpty && !c.help.isEmpty, "\(c.role.rawValue) “\(c.label)”: “\(c.help)”") }
    }

    // MARK: Layer Style

    /// The dialog's Gradient Overlay has the same controls in its own layout, and stays one Layer Style step.
    @Test func theLayerStyleDialogsGradientOverlayIsAsItWas() throws {
        let app = AppModel(swatchDefaults: TestDefaults.make("gradient-overlay"))
        app.openWindow = nil
        var d = Panel.document()
        var style = LayerStyle(), overlay = GradientOverlayEffect()
        overlay.gradient = Self.redBlue
        style.gradientOverlay = overlay
        d.updateLayer(d.layers[0].id) { $0.style = style }
        let id = d.layers[0].id
        let s = EditorSession(document: d, name: "Overlay", app: app, viewDefaults: TestDefaults.make("gradient-overlay-view"))
        let editor = LayerStyleEditor(session: s, layerID: id, route: LayerStyleRouting.Route(page: .effect(.gradientOverlay), enable: true),
                                      defaults: LayerStyleDefaults(store: TestDefaults.make("gradient-overlay-styles")))
        editor.start()
        let panel = HostedPanel(LayerStylePane(editor: editor).environment(s).environment(app), size: CGSize(width: 520, height: 700))
        defer { panel.close() }
        #expect(panel.wait { panel.field("Scale") != nil })
        let names = ["Blend mode", "Opacity", "Presets", "Stop color", "Location", "Delete stop", "Reverse", "Dither", "Style", "Align with layer", "Angle", "Scale"]
        #expect(names.filter { name in !panel.elements.contains { $0.label == name } } == [])
        #expect(panel.button("Reset position") == nil)
        let count = s.history.entries.count
        var expected = overlay
        #expect(panel.type("170", into: "Scale"))
        expected.scale = 1.5
        #expect(panel.type("45", into: "Angle"))
        expected.angle = 45
        #expect(panel.step("Angle", up: true))
        expected.angle = 46
        #expect(s.document.layer(id)?.style?.gradientOverlay == expected, "\(String(describing: s.document.layer(id)?.style?.gradientOverlay))")
        #expect(s.history.entries.count == count, "live, with no step until OK")
        editor.commit()
        #expect(s.history.entries.count == count + 1 && s.history.current.name == "Layer Style")
        s.undo()
        #expect(s.document.layer(id)?.style?.gradientOverlay == overlay)
    }

    // MARK: Cost

    /// See docs/testing-and-diagnostics.md.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_BENCH_GRADIENT_FILL"] == "1"))
    func gradientFillSliderDrag() throws { try sliderDrag("GRADIENT_DRAG", .gradientFill(GradientFill(gradient: Self.redBlue))) }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_BENCH_GRADIENT_FILL"] == "1"))
    func patternFillSliderDrag() throws { try sliderDrag("PATTERN_DRAG", .patternFill(PatternFill(pattern: Panel.cells))) }

    private func sliderDrag(_ name: String, _ content: LayerContent) throws {
        _ = try Bench.warmUpMetal(format: .rgba8)
        for size in [IntSize(width: 1000, height: 1000), IntSize(width: 4000, height: 3000)].flatMap({ [$0, $0] }) {
            var d = Panel.document(size: size)
            var layer = Layer(name: "Fill", content: content)
            layer.mask = LayerMask(size: size)
            d.layers.append(layer)
            d.setActiveLayer(layer.id)
            let p = Panel(d, editorOnly: true)
            defer { p.close() }
            try #require(p.properties.wait { p.properties.slider("Scale") != nil })
            let frame = try #require(p.properties.slider("Scale")?.frame)
            let viewport = Viewport(zoom: 900 / Double(size.height), center: CGPoint(x: size.width / 2, y: size.height / 2))
            let view = CGSize(width: 1512, height: 900)
            _ = try p.session.compositor.renderViewportFramesUntilRefined(p.session.document, viewport: viewport, viewSize: view, dirty: nil)
            func send(_ type: NSEvent.EventType, _ x: CGFloat) -> Double {
                let event = NSEvent.mouseEvent(with: type, location: p.properties.window.convertPoint(fromScreen: NSPoint(x: x, y: frame.midY)), modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: p.properties.window.windowNumber, context: nil,
                                               eventNumber: 0, clickCount: 1, pressure: 1)
                return Bench.time {
                    event.map(p.properties.window.sendEvent)
                    p.properties.host.layoutSubtreeIfNeeded()
                }
            }
            // Right of the middle, where each point is a few percent and every event changes the fill.
            _ = send(.leftMouseDown, frame.midX)
            var events: [Double] = [], frames: [Double] = []
            for i in 0..<240 {
                let before = p.fill, pattern = p.patternFill
                events.append(send(.leftMouseDragged, frame.midX + 1 + CGFloat(i % 100)))
                #expect(p.fill != before || p.patternFill != pattern)
                frames.append(try Bench.time { try p.session.compositor.renderViewportFrame(p.session.document, viewport: viewport, viewSize: view, dirty: nil) })
                RunLoop.main.run(mode: .default, before: Date())
            }
            _ = send(.leftMouseUp, frame.midX + 40)
            events.sort()
            frames.sort()
            print(name, size.width, size.height, events[120], events[228], frames[120])
            #expect(p.steps == ["Modify Fill Layer"])
        }
    }
}
