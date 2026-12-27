import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import SwiftUI
import Testing

/// Pattern Overlay in Layer Style: the real dialog on a session, opened from the menus and operated as an assistive app
/// and a mouse do, with the composite its canvas shows.
@MainActor @Suite(.serialized) struct PatternOverlayDialogTests {
    private typealias Panel = GradientFillPanel
    private static let cells = Panel.cells, bars = Panel.bars, stairs = Panel.stairs
    private static let controls = ["Blend mode", "Opacity", "Pattern", "Angle", "Scale", "Pattern X", "Pattern Y", "Link with layer", "Snap to origin"]

    /// The session's dialog while it has one, as its window's sheet shows it, or its list and page around `parts.editor`.
    private struct Sheet: View {
        let session: EditorSession
        let parts: Parts
        var body: some View {
            Group {
                if let editor = parts.editor {
                    HStack(alignment: .top) {
                        LayerStyleEffectList(editor: editor).frame(width: 196)
                        LayerStylePane(editor: editor)
                    }
                    .frame(height: 520)
                    .id(ObjectIdentifier(editor))
                } else if let request = session.activeDialog, !parts.isUsed {
                    DialogHost(request: request)
                }
            }
            .environment(session)
            .environment(session.app)
        }
    }
    @Observable @MainActor final class Parts {
        var editor: LayerStyleEditor?
        let isUsed: Bool
        init(isUsed: Bool) { self.isUsed = isUsed }
    }

    @MainActor private final class Dialog {
        let session: EditorSession, app: AppModel, id: LayerID, panel: HostedPanel
        private let defaults = TestDefaults.make("pattern-overlay-dialog"), parts: Parts, styles: UserDefaults
        var editor: LayerStyleEditor? { parts.editor }

        /// The layer the dialog is about is white and as large as the canvas. `inParts` hosts the dialog's list and page on an
        /// editor of the test's, which the menus on the page can be built from and which has its own saved defaults.
        init(_ mode: ColorMode = .rgb, _ depth: BitDepth = .eight, overlay: PatternOverlayEffect? = nil, inParts: Bool = false, styles: UserDefaults? = nil,
             scheme: ColorScheme = .light, change: (inout ChromaCore.Document) -> Void = { _ in }) {
            parts = Parts(isUsed: inParts)
            self.styles = styles ?? TestDefaults.make("pattern-overlay-styles")
            var d = Panel.document(mode, depth)
            id = d.layers[0].id
            if var overlay {
                overlay.fill = d.constrainPatternFill(overlay.fill)
                d.layers[0].style = LayerStyle()
                d.layers[0].style?.patternOverlay = overlay
            }
            change(&d)
            app = AppModel(swatchDefaults: defaults)
            app.openWindow = nil
            app.patternStore = PatternPresetStore(defaults: defaults)
            for pattern in app.patternStore!.patterns { app.patternStore!.delete(id: pattern.id) }
            session = EditorSession(document: d, name: "Overlay", app: app, viewDefaults: defaults)
            panel = HostedPanel(Sheet(session: session, parts: parts).environment(\.colorScheme, scheme), size: CGSize(width: 800, height: 700), hasKeyboard: true)
            panel.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        }
        func close() { panel.close() }

        var library: PatternPresetStore { app.patternStore! }
        var overlay: PatternOverlayEffect? { session.document.layer(id)?.style?.patternOverlay }
        var steps: [String] { session.history.entries.prefix(session.history.currentIndex + 1).dropFirst().map(\.name) }
        func canvas() throws -> [SIMD4<Float>] { try session.compositor.samplePrecise(session.document, in: session.document.bounds).colors }

        // MARK: Menus

        /// An effect's item in Layer ▸ Layer Style, with the help tag the Layer menu gives it, or in the menu of the Layers
        /// panel's fx button.
        func item(_ title: String, inFooter: Bool = false) -> NSMenuItem? {
            let root = inFooter ? NSHostingMenu(rootView: AnyView(LayersPanel().environment(session).environment(app)))
                : NSHostingMenu(rootView: AnyView(LayerStyleMenu(session: session).disabledMenuItem(because: session.inkReason(.layerEffects))))
            root.update()
            menus.append(root)
            return root.items.compactMap(\.submenu).first { m in m.update(); return m.indexOfItem(withTitle: "Drop Shadow…") >= 0 }?.item(withTitle: title)
        }
        private var menus: [NSMenu] = []
        func choose(_ item: NSMenuItem?) -> Bool {
            guard let item, item.isEnabled, let menu = item.menu else { return false }
            menu.performActionForItem(at: menu.index(of: item))
            return true
        }

        /// Opens the dialog on the page with the menu item and waits for its controls.
        func open(inFooter: Bool = false) throws {
            try #require(choose(item("Pattern Overlay…", inFooter: inFooter)), "the menu has no Pattern Overlay")
            if parts.isUsed { showParts() }
            try #require(panel.wait { self.panel.field("Pattern X") != nil }, "the dialog has no Pattern Overlay page")
        }

        func open(at kind: LayerEffectKind) {
            session.openLayerStyle(id, page: .effect(kind), enable: true)
            if parts.isUsed { showParts() }
        }
        private func showParts() {
            let editor = LayerStyleEditor(session: session, layerID: id, route: LayerStyleRouting.pending[session.id], defaults: LayerStyleDefaults(store: styles))
            editor.start()
            parts.editor = editor
        }

        // MARK: The page

        func text(_ field: String) -> String? { panel.field(field).map { $0.value.trimmingCharacters(in: .whitespaces) } }
        func control(_ label: String) -> HostedPanel.Element? { panel.elements.first { $0.label == label && [.popUpButton, .menuButton].contains($0.role) } }
        /// A toggle of the page or a checkbox in the list. A row and its checkbox have the same name.
        func toggle(_ label: String) -> HostedPanel.Element? {
            panel.elements.first { $0.label == label && ($0.isChecked != nil || ["On", "Off"].contains($0.value)) }
        }
        func isOn(_ label: String) -> Bool? { toggle(label).map { $0.isChecked ?? ($0.value == "On") } }
        func press(_ label: String) -> Bool {
            guard let node = toggle(label)?.node, node.responds(to: NSSelectorFromString("accessibilityPerformPress")) else { return false }
            _ = (node as AnyObject).accessibilityPerformPress?()
            for _ in 0..<3 { panel.settle() }
            return true
        }

        /// Chooses from a menu of the page, built from the same views without showing it.
        func choose(_ title: String, from label: String) -> Bool {
            guard let editor, case .effect(let kind) = editor.page, control(label)?.isEnabled == true else { return false }
            let root = NSHostingMenu(rootView: EffectSettingsEditor(editor: editor, kind: kind).environment(session).environment(app))
            root.update()
            guard let menu = root.items.compactMap(\.submenu).first(where: { m in m.update(); return m.indexOfItem(withTitle: title) >= 0 }),
                  choose(menu.item(withTitle: title)) else { return false }
            for _ in 0..<3 { panel.settle() }
            return true
        }

        /// Drags through `points` (screen coordinates). SwiftUI takes an event in its own time, so each move waits for the
        /// overlay to change, and then calls `during`.
        func drag(_ points: [NSPoint], during: () throws -> Void) async throws {
            func send(_ type: NSEvent.EventType, _ p: NSPoint) async throws {
                let event = NSEvent.mouseEvent(with: type, location: panel.window.convertPoint(fromScreen: p), modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.window.windowNumber, context: nil,
                                               eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
                panel.window.sendEvent(try #require(event))
                for _ in 0..<3 {
                    try await Task.sleep(for: .milliseconds(10))
                    panel.settle()
                }
            }
            try await send(.leftMouseDown, try #require(points.first))
            for (i, p) in points.enumerated().dropFirst() {
                let last = overlay
                try await send(.leftMouseDragged, p)
                let moved = await eventually(step: { self.panel.settle() }) { self.overlay != last }
                try #require(moved, "move \(i) changes the overlay")
                try during()
            }
            try await send(.leftMouseUp, try #require(points.last))
        }

        func end(_ button: String) -> Bool { panel.press(button) && panel.wait { self.session.activeDialog == nil } }
    }

    // MARK: Edit

    /// The canvas is the engine's own sampling of the settings over white. Screen leaves white as it is.
    private func expectCanvasShows(_ d: Dialog, _ note: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let document = d.session.document, canvas = try d.canvas()
        let overlay = try #require(d.overlay, sourceLocation: sourceLocation), sampler = overlay.fill.sampler()
        let strength = overlay.isEnabled && overlay.blendMode == .normal ? overlay.opacity : 0
        let tolerance: Float = document.bitDepth == .eight ? 0.5 / 255 + 0.0005 : 0.0005
        var worst: Float = 0
        for y in 0..<document.size.height {
            for x in 0..<document.size.width {
                let source = sampler.pixel(at: IntPoint(x: x, y: y)) * strength
                worst = max(worst, Panel.gap(source + SIMD4(repeating: 1 - source.w), canvas[y * document.size.width + x]))
            }
        }
        #expect(worst <= tolerance, "\(note) \(document.colorMode) \(document.bitDepth): \(worst)", sourceLocation: sourceLocation)
    }

    private func shown(_ d: Dialog) -> [String?] {
        [d.control("Blend mode")?.value, d.text("Opacity"), d.control("Pattern")?.value, d.text("Angle"), d.text("Scale"), d.text("Pattern X"), d.text("Pattern Y"),
         d.isOn("Link with layer").map { $0 ? "On" : "Off" }, d.panel.button("Snap to origin").map { $0.isEnabled ? "on" : "off" }]
    }

    /// Switching it on shows the chosen pattern at once. Each control changes the canvas, OK is one step, and undo and redo
    /// take all of it.
    @Test(arguments: Array(Panel.modes.dropLast())) func everyControlChangesTheCanvas(_ m: (ColorMode, BitDepth)) throws {
        let d = Dialog(m.0, m.1, inParts: true)
        defer { d.close() }
        d.library.add(Self.stairs)
        d.library.add(Self.cells)
        let white = try d.canvas()
        try d.open()
        #expect(shown(d) == ["Normal", "100 %", "Cells", "0 °", "100 %", "0 px", "0 px", "On", "off"], "\(shown(d))")
        #expect(d.isOn("Pattern Overlay") == true && d.steps.isEmpty)
        try expectCanvasShows(d, "switched on")
        let edits: [(String, () -> Bool, (PatternOverlayEffect) -> Bool)] = [
            ("the scale", { d.panel.type("260", into: "Scale") }, { $0.scale == 2.6 }),
            ("the angle", { d.panel.type("30", into: "Angle") }, { $0.angle == 30 }),
            ("X", { d.panel.type("7", into: "Pattern X") }, { $0.offset == SIMD2(7, 0) }),
            ("Y", { d.panel.type("-5", into: "Pattern Y") }, { $0.offset == SIMD2(7, -5) }),
            ("the pattern", { d.choose("Stairs", from: "Pattern") }, { $0.pattern.name == "Stairs" && $0.scale == 2.6 && $0.angle == 30 && $0.offset == SIMD2(7, -5) }),
            ("the opacity", { d.panel.type("40", into: "Opacity") }, { $0.opacity == 0.4 }),
            ("the link", { d.press("Link with layer") }, { !$0.linkWithLayer }),
            ("the origin", { d.panel.press("Snap to origin") }, { $0.offset == .zero && $0.scale == 2.6 }),
            ("the blend mode", { d.choose("Screen", from: "Blend mode") }, { $0.blendMode == .screen }),
        ]
        var last = try d.canvas()
        for (name, edit, done) in edits {
            #expect(edit(), "\(name)")
            let overlay = try #require(d.overlay)
            #expect(done(overlay) && overlay.isEnabled, "\(name): \(overlay.blendMode) \(overlay.opacity) \(overlay.scale) \(overlay.angle) \(overlay.offset)")
            let canvas = try d.canvas()
            #expect((canvas != last) == (name != "the link"), "\(name) on the canvas")
            try expectCanvasShows(d, name)
            last = canvas
        }
        #expect(shown(d) == ["Screen", "40 %", "Stairs", "30 °", "260 %", "0 px", "0 px", "Off", "off"], "\(shown(d))")
        #expect(d.choose("Normal", from: "Blend mode") && d.steps.isEmpty)
        let overlay = d.overlay
        last = try d.canvas()
        d.editor?.commit()
        #expect(d.steps == ["Layer Style"] && d.overlay == overlay, "the step keeps what was shown")
        #expect(try d.canvas() == last)
        d.session.undo()
        #expect(d.session.document.layer(d.id)?.style == nil)
        #expect(try d.canvas() == white)
        d.session.redo()
        #expect(try d.canvas() == last && d.overlay == overlay)
    }

    /// The canvas follows a drag that keeps the pattern's pixels and rebuilds no row. Cancel takes all of it back, and OK
    /// records one step. Real mouse events reach whatever else is on screen, so each drag runs in a process of its own.
    @Test(arguments: ["Opacity", "Scale", "Angle", "X", "Y"], ["Cancel", "OK"]) func aDragIsLiveUntilTheDialogEnds(_ control: String, _ button: String) async {
        await #expect(processExitsWith: .success) { [control = control as String, button = button as String] in
            try await PatternOverlayDialogTests().drag(control, button)
        }
    }

    private func drag(_ control: String, _ button: String) async throws {
        let d = Dialog(.grayscale, overlay: PatternOverlayEffect(pattern: Self.cells, scale: 2))
        defer { d.close() }
        try d.open()
        let before = try #require(d.overlay), white = try d.canvas(), rows = d.session.structureRevision, key = d.session.layerRows.row(d.id)?.thumbnails
        let field = ["X", "Y"].contains(control)
        let frame = try #require(field ? d.panel.elements.first { $0.role == .staticText && [$0.label, $0.value].contains(control) }?.frame : d.panel.slider(control)?.frame)
        let path: [NSPoint] = switch control {
        case "Opacity", "Scale": [0.9, 0.3, 0.6, 0.8].map { NSPoint(x: frame.minX + frame.width * $0, y: frame.midY) }
        case "Angle": [0, 130, 170, 300].map { NSPoint(x: frame.midX + 16 * cos($0 * .pi / 180), y: frame.midY + 16 * sin($0 * .pi / 180)) }
        default: [0, 3, 14, -8].map { NSPoint(x: frame.midX + $0, y: frame.midY) }
        }
        var seen = [white], values: [PatternOverlayEffect] = []
        try await d.drag(path) {
            let canvas = try d.canvas(), overlay = try #require(d.overlay)
            #expect(canvas != seen.last, "the canvas follows")
            seen.append(canvas)
            values.append(overlay)
            #expect(overlay.fill.storage === before.fill.storage, "the pattern's pixels are the same ones")
            #expect(d.steps.isEmpty && d.session.structureRevision == rows && d.session.layerRows.row(d.id)?.thumbnails == key)
        }
        let numbers = values.map { control == "Opacity" ? Double($0.opacity) : control == "Scale" ? $0.scale : control == "Angle" ? $0.angle : control == "X" ? $0.offset.x : $0.offset.y }
        #expect(Set(numbers).count == 3 && (control != "Angle" || numbers == [130, 170, -60]) && (!field || numbers == [3, 14, -8]), "\(numbers)")
        #expect(d.end(button))
        if button == "OK" {
            #expect(d.steps == ["Layer Style"] && d.overlay == values.last)
            #expect(try d.canvas() == seen.last)
            d.session.undo()
        }
        #expect(d.overlay == before && d.overlay?.fill.storage === before.fill.storage && d.steps.isEmpty)
        #expect(try d.canvas() == white)
    }

    /// Cancel also takes away an overlay the dialog switched on, and Preview shows the layer without it.
    @Test func cancelAndPreviewShowTheLayerAsItWas() throws {
        let d = Dialog()
        defer { d.close() }
        d.library.add(Self.cells)
        let white = try d.canvas(), layer = d.session.document.layer(d.id)
        for inFooter in [false, true] {
            try d.open(inFooter: inFooter)
            #expect(d.panel.type("300", into: "Scale"))
            let edited = try d.canvas()
            #expect(edited != white && d.press("Preview"))
            #expect(try d.canvas() == white)
            #expect(d.press("Preview"))
            #expect(try d.canvas() == edited)
            #expect(d.end("Cancel") && d.steps.isEmpty && d.session.document.layer(d.id)?.style == layer?.style)
            #expect(try d.canvas() == white)
        }
        try d.open()
        #expect(d.press("Pattern Overlay") && d.isOn("Pattern Overlay") == false)
        #expect(try d.canvas() == white)
        #expect(d.end("Cancel") && d.steps.isEmpty)
    }

    /// Off and on again with the list's checkbox and with the row in the Layers panel.
    @Test func switchingItOffKeepsItsSettings() throws {
        var overlay = PatternOverlayEffect(pattern: Self.cells, scale: 2.5, angle: 20, offset: SIMD2(4, -3), linkWithLayer: false)
        overlay.opacity = 0.5
        let d = Dialog(overlay: overlay)
        defer { d.close() }
        let canvas = try d.canvas(), settings = { ["50 %", "20 °", "250 %", "4 px", "-3 px"] == ["Opacity", "Angle", "Scale", "Pattern X", "Pattern Y"].map(d.text) }
        try d.open()
        #expect(settings() && d.press("Pattern Overlay") && d.overlay?.isEnabled == false && settings())
        #expect(try d.canvas().allSatisfy { $0 == SIMD4(repeating: 1) })
        #expect(d.end("OK") && d.steps == ["Layer Style"])
        try d.open()
        #expect(d.overlay == overlay && settings(), "the menu item switches it on again")
        #expect(d.end("OK") && d.overlay == overlay)
        #expect(try d.canvas() == canvas)

        // The panel's row acts at once, and its menu opens the page without switching it on.
        let kind = try #require(LayerEffectKind(rawValue: "patternOverlay")), row = try #require(d.session.layerRows.row(d.id))
        func choose(_ title: String) throws {
            let menu = try #require(LayerMenus.effect(kind, row, session: d.session)), item = try #require(menu.item(withTitle: title))
            #expect(item.isEnabled)
            menu.performActionForItem(at: menu.index(of: item))
        }
        try choose("Hide Pattern Overlay")
        #expect(d.overlay?.isEnabled == false && d.steps.last == "Hide Effect")
        try choose("Edit Pattern Overlay…")
        #expect(d.panel.wait { settings() } && d.isOn("Pattern Overlay") == false)
        // As with the other effects, changing a setting switches it on.
        #expect(d.panel.type("5", into: "Pattern X") && d.isOn("Pattern Overlay") == true && d.end("Cancel"))
        try choose("Show Pattern Overlay")
        #expect(d.overlay == overlay)
        try choose("Delete Pattern Overlay")
        #expect(d.session.document.layer(d.id)?.style == nil && d.steps.last == "Delete Effect")
    }

    /// Numbers the fields round or wouldn't take stay until another is typed.
    @Test func numbersStayUntilTheyAreTyped() throws {
        let overlay = PatternOverlayEffect(pattern: Self.cells, scale: 0.8234, angle: 35.4, offset: SIMD2(2.4, 1_234_567))
        let d = Dialog(overlay: overlay)
        defer { d.close() }
        try d.open()
        for (field, text) in [("Scale", "82"), ("Angle", "35"), ("Pattern X", "2"), ("Pattern Y", "1234567")] {
            #expect(d.panel.type(text, into: field))
        }
        #expect(d.overlay == overlay && d.end("OK") && d.steps.isEmpty, "\(d.steps)")
        try d.open()
        #expect(d.panel.type("0", into: "Scale") && d.overlay?.scale == 0.01)
        #expect(d.panel.type("99999", into: "Scale") && d.overlay?.scale == 10)
        #expect(d.panel.type("-9999999", into: "Pattern X") && d.overlay?.offset == SIMD2(-maxDocumentSide, 1_234_567))
        try expectCanvasShows(d, "1000 %")
    }

    /// The dialog is about one layer, however many are selected. Masks frame the pattern, and locks and hiding a layer don't
    /// keep its effects from being edited.
    @Test func onlyItsLayerChanges() throws {
        for gradient in [false, true] {
            let d = Dialog { doc in
                var above = Layer.pixels("Above", buffer: PixelBuffer(width: 20, height: 10, fill: .white), at: IntPoint(x: 30, y: 20), format: doc.pixelFormat)
                above.locks = .all
                above.isVisible = false
                doc.layers.append(above)
                doc.layers[0].mask = LayerMask(size: IntSize(width: 10, height: 10), fill: 255, origin: IntPoint(x: 5, y: 5))
                doc.layers[0].mask?.defaultValue = 0
            }
            defer { d.close() }
            d.library.add(Self.bars)
            let above = d.session.document.layers[1]
            d.session.document.selectedLayerIDs = [d.id, above.id]
            let empty = try d.canvas()
            if !gradient {
                try d.open()
                #expect(d.panel.type("300", into: "Scale") && d.session.document.layer(above.id)?.style == nil)
                let canvas = try d.canvas()
                #expect(canvas.indices.allSatisfy { i in (canvas[i] == empty[i]) != IntRect(x: 5, y: 5, width: 10, height: 10).contains(IntPoint(x: i % 60, y: i / 60)) })
                #expect(d.end("OK") && d.session.document.layer(above.id)?.style == nil)
            }
            // The same as its neighbor.
            let before = try d.canvas(), title = gradient ? "Gradient Overlay…" : "Pattern Overlay…"
            d.session.selectLayer(above.id)
            #expect(d.choose(d.item(title)) && d.panel.wait { d.panel.field("Scale") != nil } && d.panel.type("70", into: "Scale") && d.end("OK"))
            let style = d.session.document.layer(above.id)?.style
            #expect(gradient ? style?.gradientOverlay?.scale == 0.7 : style?.patternOverlay?.scale == 0.7)
            #expect(try d.canvas() == before)
        }
    }

    // MARK: No pattern

    /// With nothing to fill with, the menus, the list and the command say why. The other effects stay.
    @Test(arguments: [false, true]) func withoutAPatternItSaysWhy(_ wide: Bool) throws {
        let d = Dialog(), reason = wide ? "“Wide” can't fill a layer. Choose a pattern of up to 4 megapixels and 16,384 pixels a side." : "Define a pattern first."
        defer { d.close() }
        let tooWide = ChromaCore.Pattern(name: "Wide", width: 16385, height: 1, rgba8: Data(count: 16385 * 4))
        if wide { d.library.add(tooWide) }
        for inFooter in [false, true] {
            let item = try #require(d.item("Pattern Overlay…", inFooter: inFooter), "the menu has no Pattern Overlay")
            #expect(!item.isEnabled && item.toolTip == reason)
            #expect(d.item("Gradient Overlay…", inFooter: inFooter)?.isEnabled == true)
        }
        let kind = try #require(LayerEffectKind(rawValue: "patternOverlay"))
        d.session.openLayerStyle(d.id, page: .effect(kind), enable: true)
        #expect(d.session.activeDialog == nil && d.session.statusMessage == reason)

        #expect(d.choose(d.item("Gradient Overlay…")) && d.panel.wait { d.toggle("Pattern Overlay") != nil })
        let rows = { d.panel.elements.filter { $0.label == "Pattern Overlay" && [.button, .checkBox].contains($0.role) } }
        #expect(rows().count == 2 && rows().allSatisfy { !$0.isEnabled && $0.help == reason }, "\(rows().map(\.help))")
        _ = d.press("Pattern Overlay")
        #expect(d.overlay == nil && d.session.document.layer(d.id)?.style?.gradientOverlay != nil)
        // The arrow keys pass it by.
        let page = { d.panel.elements.first { $0.role.rawValue == "AXHeading" && LayerEffectKind.allCases.map(\.displayName).contains($0.label) }?.label }
        #expect(page() == "Gradient Overlay")
        d.panel.key(.downArrow)
        #expect(d.panel.wait { page() == "Outer Glow" })
        d.panel.key(.upArrow)
        #expect(d.panel.wait { page() == "Gradient Overlay" })
        // One defined in another window is there at once. One that is too large and selected doesn't stand in its way.
        d.library.add(Self.cells)
        if wide { d.library.selectedPatternID = tooWide.id }
        #expect(d.panel.wait { rows().allSatisfy(\.isEnabled) })
        d.panel.key(.downArrow)
        #expect(d.panel.wait { page() == "Pattern Overlay" } && d.overlay == nil && d.isOn("Pattern Overlay") == false)
        d.panel.key(.space)
        #expect(d.overlay?.pattern.name == "Cells" && d.end("Cancel"))
        #expect(d.item("Pattern Overlay…")?.isEnabled == true && d.item("Pattern Overlay…", inFooter: true)?.isEnabled == true)
    }

    /// Damage in a preset shows only when its pixels are used. The page then says what is wrong and changes nothing.
    @Test func aDamagedPatternIsRefusedOnThePage() throws {
        let store = TestDefaults.make("pattern-overlay-damaged"), d = Dialog(inParts: true, styles: store)
        defer { d.close() }
        var saved = LayerStyle()
        saved.patternOverlay = PatternOverlayEffect(pattern: Self.cells, scale: 3)
        store.set(try JSONEncoder().encode(saved), forKey: "chroma.layerStyleDefaults")
        d.library.add(ChromaCore.Pattern(id: UUID(), name: "Damaged", size: IntSize(width: 1, height: 1), bytes: Data([1, 2, 3, 255]), words: Data([1]), floats: nil))
        let kind = try #require(LayerEffectKind(rawValue: "patternOverlay")), reason = "“Damaged” can't fill a layer. Choose a pattern of up to 4 megapixels and 16,384 pixels a side."
        d.open(at: kind)
        #expect(d.panel.wait { d.panel.shows(reason) } && d.session.statusMessage == reason)
        #expect(d.panel.button("Make Default")?.isEnabled == false && d.panel.button("Reset to Default")?.isEnabled == false)
        _ = d.press("Pattern Overlay")
        d.editor?.commit()
        #expect(d.session.document.layer(d.id)?.style == nil && d.steps.isEmpty)
    }

    /// The layer holds its own pattern, so it stays editable when the library is empty.
    @Test func aDeletedPatternStaysOnItsLayer() throws {
        let d = Dialog(.rgb, .sixteen, overlay: PatternOverlayEffect(pattern: Self.cells, scale: 3), inParts: true)
        defer { d.close() }
        #expect(d.library.patterns.isEmpty && d.item("Pattern Overlay…")?.isEnabled == true && d.item("Pattern Overlay…", inFooter: true)?.isEnabled == true)
        try d.open()
        let pixels = try #require(d.overlay?.fill.storage)
        #expect(shown(d) == ["Normal", "100 %", "Cells", "0 °", "300 %", "0 px", "0 px", "On", "off"], "\(shown(d))")
        #expect(d.panel.type("140", into: "Scale") && d.panel.type("6", into: "Pattern Y"))
        try expectCanvasShows(d, "edited")
        #expect(d.press("Pattern Overlay") && d.press("Pattern Overlay") && d.overlay?.isEnabled == true && d.overlay?.scale == 1.4)
        #expect(d.panel.press("Reset to Default"))
        #expect(d.overlay == PatternOverlayEffect(fill: PatternFill(storage: pixels, placement: .init(scale: 1, angle: 0, offset: .zero, linkWithLayer: true))))
        try expectCanvasShows(d, "reset")
        d.editor?.commit()
        #expect(d.steps == ["Layer Style"])
        // Without the overlay, the layer needs a pattern like any other.
        d.session.clearLayerStyle()
        #expect(d.item("Pattern Overlay…")?.isEnabled == false)
    }

    @Test func nativeCMYKRefusesIt() throws {
        let kind = try #require(LayerEffectKind(rawValue: "patternOverlay"))
        let defaults = TestDefaults.make("pattern-overlay-inks"), app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.patternStore = PatternPresetStore(defaults: defaults)
        let s = try app.createInkDocument(NewDocumentSpec(size: IntSize(width: 24, height: 16), colorMode: .cmyk), profile: CMYKProfile.generic())
        let id = try #require(s.document.activeLayerID), count = s.history.entries.count, reason = try #require(s.availability.layerStyleDialog)
        for kind in [kind, .gradientOverlay] {
            s.statusMessage = nil
            s.openLayerStyle(id, page: .effect(kind), enable: true)
            #expect(s.activeDialog == nil && s.statusMessage == reason)
        }
        var style = LayerStyle()
        style.patternOverlay = PatternOverlayEffect(pattern: Self.cells)
        s.statusMessage = nil
        s.setLayerStyle(id, style, commit: "Layer Style")
        #expect(s.statusMessage == reason && s.document.layer(id)?.style == nil && s.history.entries.count == count)
    }

    /// A caller past the dialog can't put a pattern on a layer that the engine doesn't draw and files don't take.
    @Test func settingsTheEngineRefusesStayOut() throws {
        let overlay = PatternOverlayEffect(pattern: Self.cells), d = Dialog(overlay: overlay)
        defer { d.close() }
        for bad in [PatternOverlayEffect(pattern: Self.cells, scale: 11), PatternOverlayEffect(pattern: Self.cells, offset: SIMD2(.nan, 0)),
                    PatternOverlayEffect(pattern: ChromaCore.Pattern(name: "Wide", width: 16385, height: 1, rgba8: Data(count: 16385 * 4)))] {
            var style = LayerStyle()
            style.patternOverlay = bad
            d.session.setLayerStyle(d.id, style, commit: "Layer Style")
            #expect(d.overlay == overlay && d.steps.isEmpty)
        }
    }

    // MARK: Defaults

    /// A new overlay starts from the saved settings on the preset they were saved with. The preferences hold no pixels.
    @Test func theSavedDefaultIsWhatANewOneStartsFrom() throws {
        let store = TestDefaults.make("pattern-overlay-default"), key = "chroma.layerStyleDefaults"
        // Saved by a Chroma whose styles have no such effect.
        var shadow = LayerStyle()
        shadow.dropShadow = DropShadowEffect()
        shadow.dropShadow?.size = 42
        var old = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(shadow)) as? [String: Any])
        old["patternOverlay"] = nil
        store.set(try JSONSerialization.data(withJSONObject: old), forKey: key)
        let large = ChromaCore.Pattern(name: "Large", width: 300, height: 300, rgba8: Data((0..<90_000).flatMap { [UInt8($0 % 251), UInt8($0 % 7), 90, 255] }))

        let first = Dialog(inParts: true, styles: store)
        defer { first.close() }
        first.library.add(large)
        try first.open()
        #expect(first.overlay == PatternOverlayEffect(pattern: large), "without a saved default")
        #expect(first.panel.type("150", into: "Scale") && first.panel.type("12", into: "Angle") && first.panel.type("60", into: "Opacity") && first.panel.type("4", into: "Pattern X"))
        #expect(first.panel.press("Make Default"))
        let saved = try #require(first.overlay)
        #expect(try #require(store.data(forKey: key)).count < 10_000)
        #expect(first.panel.type("500", into: "Scale") && first.panel.press("Reset to Default") && first.overlay == saved)
        let styles = LayerStyleDefaults(store: store).style
        #expect(styles.dropShadow?.size == 42 && styles.gradientOverlay == GradientOverlayEffect(), "the other effects' defaults stay")

        // The preset has its own colors again in another document, also when another one is selected.
        for mode in [ColorMode.grayscale, .rgb] {
            let next = Dialog(mode, inParts: true, styles: store)
            defer { next.close() }
            next.library.add(large)
            next.library.add(Self.cells)
            try next.open()
            let overlay = try #require(next.overlay)
            #expect(overlay.scale == 1.5 && overlay.angle == 12 && overlay.opacity == 0.6 && overlay.offset == SIMD2(4, 0) && overlay.pattern.id == large.id)
            #expect(overlay.fill == next.session.document.constrainPatternFill(saved.fill))
            if mode == .grayscale { #expect(next.panel.press("Make Default")) }
            // Once the preset is gone, a layer keeps its pattern and the next one gets the selected one.
            next.library.delete(id: large.id)
            #expect(next.panel.type("80", into: "Scale") && next.panel.press("Reset to Default") && next.overlay == overlay)
            next.editor?.cancel()
            next.session.activeDialog = nil
            try next.open()
            #expect(next.overlay?.pattern.name == "Cells" && next.overlay?.scale == 1.5)
        }
    }

    // MARK: Files

    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.rgb, .thirtyTwo), (.grayscale, .eight), (.lab, .sixteen)])
    func whatWasMadeInTheDialogReopens(_ m: (ColorMode, BitDepth)) throws {
        let d = Dialog(m.0, m.1)
        defer { d.close() }
        d.library.add(Self.cells)
        try d.open()
        #expect(d.panel.type("175", into: "Scale") && d.panel.type("-12", into: "Angle") && d.panel.type("9", into: "Pattern X") && d.press("Link with layer") && d.end("OK"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pattern-overlay-\(UUID().uuidString).chroma")
        defer { try? FileManager.default.removeItem(at: file) }
        try DocumentIO.writeNative(d.session.document, to: file)
        let opened = try DocumentIO.read(from: file)
        #expect(opened.layer(d.id)?.style?.patternOverlay == d.overlay || opened.layers[0].style?.patternOverlay == d.overlay)
        #expect(try d.session.compositor.samplePrecise(opened, in: opened.bounds).colors == d.canvas())
    }

    // MARK: Names

    @Test(arguments: [ColorScheme.light, .dark]) func everyControlHasANameAndHelp(_ scheme: ColorScheme) throws {
        let d = Dialog(overlay: PatternOverlayEffect(pattern: Self.cells, offset: SIMD2(3, 0)), scheme: scheme)
        defer { d.close() }
        try d.open()
        for name in Self.controls + ["Make Default", "Reset to Default"] {
            let found = d.panel.elements.filter { $0.label == name && $0.role != .staticText && $0.role.rawValue != "AXHeading" }
            #expect(!found.isEmpty && found.allSatisfy { $0.isEnabled && !$0.help.isEmpty }, "\(name)")
        }
        let rows = d.panel.elements.filter { $0.role == .checkBox }.map(\.label)
        #expect(rows.firstIndex(of: "Pattern Overlay") == rows.firstIndex(of: "Gradient Overlay").map { $0 + 1 }, "below the overlay that is drawn over it")
        if let folder = ProcessInfo.processInfo.environment["PATTERN_FILL_SHOT"] {
            let host = d.panel.host, rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/overlay-\(scheme).png"))
        }
    }

    // MARK: Cost

    /// See docs/testing-and-diagnostics.md.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_BENCH_GRADIENT_FILL"] == "1"))
    func patternOverlaySliderDrag() throws {
        _ = try Bench.warmUpMetal(format: .rgba8)
        let tile = ChromaCore.Pattern(name: "Tile", width: 1024, height: 1024, rgba8: Data((0..<(1 << 20)).flatMap { [UInt8(truncatingIfNeeded: $0), 40, UInt8(truncatingIfNeeded: $0 >> 10), 255] }))
        for _ in 0..<4 {
            for name in ["Gradient Overlay", "Pattern Overlay"] {
                let size = IntSize(width: 4000, height: 3000)
                let d = Dialog { $0 = Panel.document(size: size) }
                defer { d.close() }
                d.library.add(tile)
                try #require(d.choose(d.item(name + "…")) && d.panel.wait { d.panel.slider("Scale") != nil })
                let frame = try #require(d.panel.slider("Scale")?.frame), id = d.session.document.layers[0].id
                let viewport = Viewport(zoom: 0.3, center: CGPoint(x: 2000, y: 1500)), view = CGSize(width: 1512, height: 900)
                _ = try d.session.compositor.renderViewportFramesUntilRefined(d.session.document, viewport: viewport, viewSize: view, dirty: nil)
                func send(_ type: NSEvent.EventType, _ x: CGFloat) -> Double {
                    let event = NSEvent.mouseEvent(with: type, location: d.panel.window.convertPoint(fromScreen: NSPoint(x: x, y: frame.midY)), modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: d.panel.window.windowNumber, context: nil,
                                                   eventNumber: 0, clickCount: 1, pressure: 1)
                    return Bench.time {
                        event.map(d.panel.window.sendEvent)
                        d.panel.host.layoutSubtreeIfNeeded()
                    }
                }
                _ = send(.leftMouseDown, frame.midX)
                var events: [Double] = [], frames: [Double] = []
                for i in 0..<240 {
                    let before = d.session.document.layer(id)?.style
                    // Far enough that each move is another percentage of either scale.
                    events.append(send(.leftMouseDragged, frame.midX + 3 + 3 * CGFloat(i % 40)))
                    #expect(d.session.document.layer(id)?.style != before)
                    frames.append(try Bench.time { try d.session.compositor.renderViewportFrame(d.session.document, viewport: viewport, viewSize: view, dirty: nil) })
                    RunLoop.main.run(mode: .default, before: Date())
                }
                _ = send(.leftMouseUp, frame.midX + 40)
                events.sort()
                frames.sort()
                print("OVERLAY_DRAG", name, events[120], events[228], frames[120])
            }
        }
    }
}
