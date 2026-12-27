import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

/// The AppKit Properties panel (`PropertiesController`): which sections show for each kind of active layer, what
/// they say, that selecting between pixel layers never creates the SwiftUI editor, and the document sections
/// (Canvas, Rulers & Grids, Guides) acting on the session.
@MainActor
@Suite(.serialized) struct PropertiesPanelTests {
    private func make(size: IntSize = IntSize(width: 256, height: 256), prefs: CanvasPreferences? = nil)
        -> (PropertiesController, EditorSession, [LayerID]) {
        var d = Document(size: size, background: .white)
        var ids: [LayerID] = []
        for i in 0..<2 {
            var buf = PixelBuffer(width: 32, height: 16)
            buf.fill(RGBA(r: 1, g: 0, b: 0))
            let l = Layer.pixels("Paint \(i)", buffer: buf, at: IntPoint(x: 10 * i, y: 20))
            ids.append(l.id)
            d.layers.append(l)
        }
        let g = Layer.group("Group", children: [Layer.pixels("Inside")])
        d.layers.append(g)
        ids.append(g.id)
        let adj = Layer(name: "Levels", content: .adjustment(.levels(LevelsParams())))
        d.layers.append(adj)
        ids.append(adj.id)
        d.setActiveLayer(ids[0])
        let s = EditorSession(document: d, name: "Props", app: AppModel())
        let c = PropertiesController(session: s, app: s.app, prefs: prefs ?? CanvasPreferences(defaults: TestDefaults.make("props")))
        let v = c.makeView()
        v.frame = NSRect(x: 0, y: 0, width: 300, height: 900)
        v.layoutSubtreeIfNeeded()
        return (c, s, ids)
    }

    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: Layer sections

    @Test func pixelLayerShowsMeasuredBounds() async {
        let (c, s, ids) = make()
        #expect(await eventually { c.state.body == .pixels(.bounds(IntRect(x: 0, y: 20, width: 32, height: 16))) })
        s.selectLayer(ids[1])
        #expect(await eventually { c.state.body == .pixels(.bounds(IntRect(x: 10, y: 20, width: 32, height: 16))) })
        #expect(c.view?.content.hasEditor == false, "pixel layers never create the SwiftUI editor")
    }

    @Test func groupDocumentAndEditorStates() {
        let (c, s, ids) = make()
        s.selectLayer(ids[2])
        #expect(c.state.body == .group(name: "Group", children: 1, blend: "Pass Through"))
        s.selectLayer(ids[3])
        #expect(c.state.body == .editor(ids[3], .adjustment))
        #expect(c.view?.content.hasEditor == true, "adjustment layers show the SwiftUI editor")
        s.selectLayer(ids[0])
        #expect(c.view?.content.hasEditor == false, "and it goes away for a pixel layer")
        s.modifyWithoutHistory { $0.activeLayerID = nil; $0.selectedLayerIDs = [] }
        #expect(c.state.body == .document(layerCount: s.document.allLayers.count))
    }

    @Test func documentSectionsShowForEveryLayerKind() throws {
        let (c, s, ids) = make()
        let content = try #require(c.view?.content)
        for id in ids + [nil] {
            if let id { s.selectLayer(id) } else { s.modifyWithoutHistory { $0.activeLayerID = nil; $0.selectedLayerIDs = [] } }
            content.layoutSubtreeIfNeeded()
            #expect(!content.widthField.isHidden && !content.rulersButton.isHidden && !content.guidesButton.isHidden,
                    "Canvas, Rulers & Grids and Guides show with \(id.map { "\($0)" } ?? "no layer") active")
        }
        #expect(c.state.canvas.size == s.document.size)
    }

    @Test func exactProfileMenuKeepsConvertEnabledAfterAppKitUpdatesItems() throws {
        let layer = Layer.pixels("Exact", format: .rgba16u)
        let document = Document(size: IntSize(width: 8, height: 8), pixelFormat: .rgba16f, layers: [layer])
        let session = EditorSession(document: document, name: "Exact", app: AppModel())
        let controller = PropertiesController(session: session, app: session.app,
                                              prefs: CanvasPreferences(defaults: TestDefaults.make("exact-profile")))
        let view = controller.makeView()
        defer { withExtendedLifetime(view) {} }
        let menu = try #require(controller.view?.content.profileMenu.menu)
        let assign = try #require(menu.items.first { $0.title == "Assign Profile…" })
        let convert = try #require(menu.items.first { $0.title == "Convert to Profile…" })
        menu.update()
        #expect(assign.isEnabled)
        #expect(convert.isEnabled)
        #expect(convert.toolTip == nil)
    }

    @Test func maskSectionFollowsTheMaskAndPaintTarget() {
        let (c, s, ids) = make()
        #expect(c.state.mask == nil)
        s.addMask(ids[0], .revealAll)
        #expect(c.state.mask == .init(isEnabled: true, applyReason: nil, paintsMask: false,
                                     settings: .init(layer: ids[0], value: .standard, reason: nil)))
        s.paintTarget = .mask
        #expect(c.state.mask?.paintsMask == true)
        c.setMaskEnabled(false)
        #expect(s.document.layer(ids[0])?.mask?.isEnabled == false)
        #expect(c.state.mask?.isEnabled == false)
        c.deleteMask()
        #expect(c.state.mask == nil)
    }

    @Test func sectionOpenStatePersists() throws {
        let prefs = CanvasPreferences(defaults: TestDefaults.make("sections"))
        let (c, _, _) = make(prefs: prefs)
        let content = try #require(c.view?.content)
        #expect(content.isOpen(.canvas))
        content.headers[.canvas]?.toggle()
        #expect(!content.isOpen(.canvas))
        #expect(prefs.isSectionOpen("canvas") == false)
        content.layoutSubtreeIfNeeded()
        #expect(content.widthField.isHidden, "a closed section hides its rows")
        let (c2, _, _) = make(prefs: prefs)
        #expect(c2.view?.content.isOpen(.canvas) == false, "a new panel opens the section as the user left it")
        #expect(c2.view?.content.isOpen(.guides) == true)
    }

    // MARK: Canvas

    @Test func canvasWidthResizesAboutTheCenterAsOneUndoStep() throws {
        let (c, s, _) = make(size: IntSize(width: 200, height: 100))
        let steps = s.history.entries.count
        c.setCanvasWidth(400)
        #expect(s.document.size == IntSize(width: 400, height: 200), "the chain keeps 2:1")
        #expect(s.history.entries.count == steps + 1)
        #expect(s.history.current.name == "Canvas Size")
        // Centered: the red layer at (0, 20) moved by half the added width and height.
        #expect(s.document.layer(s.document.activeLayerID!)?.raster?.contentBounds() == IntRect(x: 100, y: 70, width: 32, height: 16))
        // The Background layer was extended with its white fill.
        #expect(s.document.backgroundFill == .white)
        let corner = try #require(s.document.layers.first?.raster).pixel(atDocument: IntPoint(x: 399, y: 199))
        #expect(corner.w == 1)
        s.undo()
        #expect(s.document.size == IntSize(width: 200, height: 100))
        s.redo()
        #expect(s.document.size == IntSize(width: 400, height: 200))

        c.setAspectLocked(false)
        c.setCanvasHeight(150)
        #expect(s.document.size == IntSize(width: 400, height: 150), "unchained: only the height changes")
    }

    @Test func canvasFieldsUseTheRulerUnit() throws {
        let prefs = CanvasPreferences(defaults: TestDefaults.make("units"))
        prefs.rulerUnit = .inches
        let (c, s, _) = make(size: IntSize(width: 144, height: 72), prefs: prefs)
        let content = try #require(c.view?.content)
        #expect(content.widthField.text == "2", "144 px at 72 ppi")
        content.widthField.enter("3")
        #expect(s.document.size == IntSize(width: 216, height: 108))
        prefs.rulerUnit = .percent
        c.refresh(force: false)
        #expect(content.widthField.text == "100")
        content.heightField.enter("50")
        #expect(s.document.size == IntSize(width: 108, height: 54))
        content.heightField.enter("abc")
        #expect(s.document.size == IntSize(width: 108, height: 54), "invalid text changes nothing")
    }

    @Test func orientationSwapsWidthAndHeight() throws {
        let (c, s, _) = make(size: IntSize(width: 300, height: 200))
        let content = try #require(c.view?.content)
        #expect(content.landscape.isSelected && !content.portrait.isSelected)
        let steps = s.history.entries.count
        c.setOrientation(portrait: true)
        #expect(s.document.size == IntSize(width: 200, height: 300))
        #expect(s.history.entries.count == steps + 1)
        #expect(content.portrait.isSelected && !content.landscape.isSelected)
        c.setOrientation(portrait: true)
        #expect(s.history.entries.count == steps + 1, "already portrait: no step")
        s.undo()
        #expect(s.document.size == IntSize(width: 300, height: 200))
        let (sq, ss, _) = make(size: IntSize(width: 100, height: 100))
        #expect(sq.view?.content.portrait.isEnabled == false, "a square canvas has no orientation to switch")
        sq.setOrientation(portrait: false)
        #expect(ss.document.size == IntSize(width: 100, height: 100))
    }

    @Test func resolutionChangesWithoutResampling() throws {
        let prefs = CanvasPreferences(defaults: TestDefaults.make("res"))
        let (c, s, _) = make(prefs: prefs)
        c.setResolution(300)
        #expect(s.document.resolution == 300)
        #expect(s.document.size == IntSize(width: 256, height: 256))
        c.setResolutionUnit(.pixelsPerCentimeter)
        #expect(c.view?.content.resolutionField.text == NumberText.format(300 / 2.54, precision: 2))
        c.setResolution(100)
        #expect(abs(s.document.resolution - 254) < 1e-9)
        s.undo()
        #expect(s.document.resolution == 300)
    }

    @Test func modeAndDepthCallConvertMode() async throws {
        let (c, s, _) = make()
        let content = try #require(c.view?.content)
        content.modePopup.choose(ColorMode.grayscale.rawValue)
        try await waitForDocumentConversion(s)
        #expect(s.document.colorMode == .grayscale)
        content.depthPopup.choose("16")
        try await waitForDocumentConversion(s)
        #expect(s.document.bitDepth == .sixteen)
        content.modePopup.choose(ColorMode.bitmap.rawValue)
        try await waitForDocumentConversion(s)
        #expect(s.document.bitDepth == .one)
        #expect(content.depthPopup.isEnabled == false, "Bitmap has one depth")
    }

    @Test func backgroundFillIsOneUndoableStep() throws {
        let (c, s, ids) = make()
        let layers = s.document.layers.count
        c.setFill(.black)
        #expect(s.document.backgroundFill == .black)
        #expect(s.document.layers.count == layers)
        #expect(s.history.current.name == "Background Fill")
        #expect(c.view?.content.fillPopup.selectedID == "black")
        s.undo()
        #expect(s.document.backgroundFill == .white)

        c.setFill(.transparent)
        #expect(s.document.backgroundFill == .transparent)
        #expect(s.document.layers[0].name == "Layer 0")
        #expect(!s.document.layers[0].locks.contains(.position))
        #expect(s.document.layer(ids[0]) != nil, "other layers are untouched")
        #expect(c.view?.content.fillPopup.selectedID == "transparent")

        let custom = RGBA(r: 0.2, g: 0.4, b: 0.6)
        c.setFill(.color(custom))
        #expect(s.document.layers.count == layers + 1, "no Background layer: a new one at the bottom")
        #expect(s.document.layers[0].name == "Background")
        guard case .color(let got) = s.document.backgroundFill else { Issue.record("expected a color"); return }
        #expect(abs(got.r - 0.2) < 0.01 && abs(got.b - 0.6) < 0.01)
        #expect(c.view?.content.fillPopup.selectedID == "custom")
        s.undo()
        #expect(s.document.layers.count == layers)
    }

    // MARK: Rulers, grid, guides

    @Test func viewToggleButtonsDriveTheSession() async throws {
        let prefs = CanvasPreferences(defaults: TestDefaults.make("aids"))
        let (c, s, _) = make(prefs: prefs)
        let content = try #require(c.view?.content)
        let (rulers, grid) = (s.showRulers, s.showGrid)
        defer { s.showRulers = rulers; s.showGrid = grid }   // both persist app-wide
        s.showRulers = false
        s.showGrid = false
        c.refresh(force: false)
        content.rulersButton.accessibilityPerformPress()
        #expect(s.showRulers && content.rulersButton.isSelected)
        content.rulersButton.accessibilityPerformPress()
        #expect(!s.showRulers)
        content.gridButton.accessibilityPerformPress()
        #expect(s.showGrid && c.state.aids.grid)
        content.guidesButton.accessibilityPerformPress()
        #expect(!s.showGuides)
        content.lockGuidesButton.accessibilityPerformPress()
        #expect(s.guidesLocked)
        let smart = SnapPreferences.shared.settings.showsSmartGuides
        content.smartGuidesButton.accessibilityPerformPress()
        #expect(SnapPreferences.shared.settings.showsSmartGuides == !smart)
        content.smartGuidesButton.accessibilityPerformPress()
        #expect(SnapPreferences.shared.settings.showsSmartGuides == smart)
        content.unitPopup.choose(LengthUnit.centimeters.rawValue)
        #expect(prefs.rulerUnit == .centimeters)
        content.guideStylePopup.choose(GuideLineStyle.dotted.rawValue)
        #expect(prefs.guides.style == .dotted)
        // A change from the menu (outside the panel) reaches it too.
        s.showGrid = false
        #expect(await eventually { c.state.aids.grid == false })
    }

    @Test func pixelFactsFollowTheRulerUnit() async {
        let prefs = CanvasPreferences(defaults: TestDefaults.make("facts"))
        let (c, s, _) = make(prefs: prefs)
        #expect(await eventually { c.state.body == .pixels(.bounds(IntRect(x: 0, y: 20, width: 32, height: 16))) })
        s.modifyWithoutHistory { $0.resolution = 16 }
        c.setRulerUnit(.inches)
        #expect(PropertiesContentView.length(32, .inches, 16, 256) == "2")
        #expect(PropertiesContentView.length(20, .percent, 72, 256) == "7.81")
    }

    // MARK: Artboards

    private let frame = IntRect(x: 20, y: 30, width: 60, height: 40)

    /// Two boards with a pixel layer in each, a plain group and a loose layer. The first board is active.
    private func boards(_ first: IntRect? = nil, canvas: IntSize = IntSize(width: 240, height: 160), background: Artboard.Background = .white,
                        mode: ColorMode = .rgb, depth: BitDepth = .eight) -> (Document, [LayerID]) {
        let first = first ?? frame
        func paint(_ name: String, at p: IntPoint) -> Layer {
            Layer.pixels(name, buffer: PixelBuffer(width: 8, height: 6, fill: .black), at: p)
        }
        let a = Layer.artboard("A", Artboard(rect: first, background: background), children: [paint("In A", at: first.origin)])
        let b = Layer.artboard("B", Artboard(rect: IntRect(x: 120, y: 10, width: 50, height: 90), background: .black),
                               children: [paint("In B", at: IntPoint(x: 125, y: 15))])
        let group = Layer.group("Group", children: [paint("In group", at: .zero)])
        var d = Document(size: canvas, layers: [group, a, b], background: nil)
        if mode != .rgb || depth != .eight { d.convertColorMode(to: mode, depth: depth) }
        d.setActiveLayer(a.id)
        return (d, [a.id, b.id, group.id, a.children![0].id, b.children![0].id])
    }

    private func offset(_ id: LayerID, _ p: ArtboardPanel) -> IntPoint? { p.session.document.layer(id)?.raster?.offset }

    @Test func onlyAnArtboardShowsTheArtboardSection() throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        func titled() -> Bool { p.panel.elements.contains { $0.label == "Artboard" && $0.role.rawValue == "AXHeading" } }
        func shows() -> Bool { titled() && ArtboardPanel.edges.allSatisfy { p.panel.field($0) != nil } }
        #expect(p.panel.wait { shows() }, "the active board's section")
        try p.requireSection()
        #expect(p.reads(frame))
        #expect(p.agreement.0, "\(p.agreement.1)")
        for (name, id) in [("a plain group", ids[2]), ("a layer in a board", ids[3])] {
            p.session.selectLayer(id)
            #expect(p.panel.wait { p.panel.field("Artboard X") == nil && !titled() }, "\(name) has no Artboard section")
        }
        p.session.selectLayer(ids[2])
        #expect(p.panel.wait { p.panel.elements.contains { $0.label == "Layers inside, 1" } }, "and a plain group keeps its own facts")
        p.session.selectLayer(ids[1])
        #expect(p.reads(IntRect(x: 120, y: 10, width: 50, height: 90)))
        #expect(p.agreement.0, "\(p.agreement.1)")
        // Every control has a name and says what it does.
        let x = try #require(p.panel.field("Artboard X")), well = try #require(p.panel.button("Artboard Background Color"))
        for e in p.panel.elements where [.button, .popUpButton, .menuButton, .textField].contains(e.role)
            && e.frame.maxY <= x.frame.maxY + 60 && e.frame.minY >= well.frame.minY - 10 {
            #expect(!e.label.isEmpty && !e.help.isEmpty, "\(e.role.rawValue) “\(e.label)”: \(e.help)")
        }
    }

    @Test(arguments: ArtboardModes.all) func eachArtboardFieldIsOneStep(_ mode: ColorMode, _ depth: BitDepth) throws {
        let (d, ids) = boards(mode: mode, depth: depth)
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        let edits: [(String, String, IntRect, IntPoint, String)] = [
            ("Artboard X", "50", IntRect(x: 50, y: 30, width: 60, height: 40), IntPoint(x: 50, y: 30), "Move Artboard"),
            ("Artboard Y", "7", IntRect(x: 50, y: 7, width: 60, height: 40), IntPoint(x: 50, y: 7), "Move Artboard"),
            ("Artboard width", "90", IntRect(x: 50, y: 7, width: 90, height: 40), IntPoint(x: 50, y: 7), "Resize Artboard"),
            ("Artboard height", "25", IntRect(x: 50, y: 7, width: 90, height: 25), IntPoint(x: 50, y: 7), "Resize Artboard"),
        ]
        for (i, (field, text, rect, inside, step)) in edits.enumerated() {
            #expect(p.type(text, into: field))
            #expect(p.board(ids[0])?.rect == rect, "\(field)")
            #expect(offset(ids[3], p) == inside, "\(field): only a move takes the contents along")
            #expect(p.steps.count == i + 1 && p.steps.last == step, "\(p.steps)")
            #expect(p.reads(rect))
            #expect(p.agreement.0, "\(p.agreement.1)")
        }
        #expect(p.session.document.colorMode == mode && p.session.document.bitDepth == depth)
        #expect(p.board(ids[1]) == d.layer(ids[1])?.artboard && offset(ids[4], p) == d.layer(ids[4])?.raster?.offset, "the other board stays")
        for (_, _, rect, inside, _) in [(String, String, IntRect, IntPoint, String)](edits.dropLast().reversed()) {
            p.session.undo()
            #expect(p.board(ids[0])?.rect == rect && offset(ids[3], p) == inside)
            #expect(p.reads(rect))
            #expect(p.agreement.0, "\(p.agreement.1)")
        }
        p.session.undo()
        #expect(p.reads(frame) && offset(ids[3], p) == frame.origin)
        for (_, _, rect, inside, _) in edits {
            p.session.redo()
            #expect(p.reads(rect) && offset(ids[3], p) == inside)
            #expect(p.agreement.0, "\(p.agreement.1)")
        }
    }

    @Test func anArtboardEditThatChangesNothingMakesNoStep() throws {
        let (d, _) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        for (field, shown) in zip(ArtboardPanel.edges, ["20", "30", "60", "40"]) {
            #expect(p.type(nil, into: field))
            #expect(p.type(shown, into: field))
            #expect(p.type("lots", into: field))
            #expect(p.type(shown, into: field))
        }
        #expect(p.choose("Custom", from: "Size"))
        #expect(p.choose("Landscape", from: "Orientation"))
        #expect(p.choose("White", from: "Background"))
        #expect(p.steps.isEmpty, "\(p.steps)")
        #expect(p.reads(frame))
    }

    /// A board stops at the canvas edge, as it does under the pointer, and its size at the canvas's.
    @Test func artboardFieldsStopAtTheCanvas() throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        #expect(p.type("9999", into: "Artboard X"))
        #expect(p.reads(IntRect(x: 180, y: 30, width: 60, height: 40)))
        #expect(p.type("-50", into: "Artboard Y"))
        #expect(p.reads(IntRect(x: 180, y: 0, width: 60, height: 40)))
        #expect(offset(ids[3], p) == IntPoint(x: 180, y: 0))
        #expect(p.type("0", into: "Artboard height"))
        #expect(p.reads(IntRect(x: 180, y: 0, width: 60, height: 1)))
        // Widening at the right edge pushes the board left, as the options bar does.
        #expect(p.type("9999", into: "Artboard width"))
        #expect(p.reads(IntRect(x: 0, y: 0, width: 240, height: 1)))
        #expect(p.agreement.0, "\(p.agreement.1)")
    }

    /// A crop can leave a board partly outside. It can come back in, and not go further out.
    @Test func aBoardOutsideTheCanvasCanComeBack() throws {
        let (d, ids) = boards(IntRect(x: -25, y: 30, width: 60, height: 40))
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        #expect(p.reads("Artboard X", "-25 px"))
        #expect(p.type("-40", into: "Artboard X"))
        #expect(p.steps.isEmpty && p.reads("Artboard X", "-25 px"))
        #expect(p.type("-10", into: "Artboard X"))
        #expect(p.board(ids[0])?.rect.x == -10 && p.reads("Artboard X", "-10 px"))
        #expect(p.type("12", into: "Artboard X"))
        #expect(p.board(ids[0])?.rect.x == 12 && p.steps.count == 2)
    }

    /// In another unit the fields still land on whole pixels, and then show where the board is.
    @Test func artboardFieldsFollowTheRulerUnitInWholePixels() throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        p.prefs.rulerUnit = .inches   // 72 ppi
        #expect(p.reads("Artboard X", "0.278 in") && p.reads("Artboard Y", "0.417 in"))
        #expect(p.reads("Artboard width", "0.833 in") && p.reads("Artboard height", "0.556 in"))
        for field in ArtboardPanel.edges { #expect(p.type(nil, into: field)) }
        #expect(p.steps.isEmpty && p.board(ids[0])?.rect == frame)
        #expect(p.type("1.5", into: "Artboard X"))
        #expect(p.board(ids[0])?.rect.x == 108 && p.reads("Artboard X", "1.5 in"))
        #expect(p.type("0.51", into: "Artboard Y"))   // 36.72 pixels
        #expect(p.board(ids[0])?.rect.y == 37 && p.reads("Artboard Y", "0.514 in"))
        // The same again is the same pixel.
        #expect(p.type("0.51", into: "Artboard Y"))
        #expect(p.steps.count == 2 && p.reads("Artboard Y", "0.514 in"))
        #expect(p.type("1", into: "Artboard width"))
        #expect(p.board(ids[0])?.rect == IntRect(x: 108, y: 37, width: 72, height: 40))
        p.prefs.rulerUnit = .percent   // of the 240 × 160 canvas
        #expect(p.reads("Artboard X", "45 %") && p.reads("Artboard width", "30 %"))
        #expect(p.type("50", into: "Artboard height"))
        #expect(p.board(ids[0])?.rect == IntRect(x: 108, y: 37, width: 72, height: 80))
        p.prefs.rulerUnit = .millimeters
        #expect(p.type("0", into: "Artboard X"))
        #expect(p.board(ids[0])?.rect.x == 0 && p.reads("Artboard X", "0 mm"))
        p.prefs.rulerUnit = .pixels
        #expect(p.reads(IntRect(x: 0, y: 37, width: 72, height: 80)))
        #expect(p.agreement.0, "\(p.agreement.1)")
    }

    @Test func artboardPresetsAndOrientationMatchTheOptionsBar() throws {
        let (d, ids) = boards(IntRect(x: 100, y: 200, width: 60, height: 40), canvas: IntSize(width: 4000, height: 3600))
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        #expect(p.menu("Size", in: p.panel)?.value == "Custom")
        #expect(p.menu("Orientation", in: p.panel)?.value == "Landscape")
        for preset in ArtboardPreset.allCases {
            guard let size = preset.size else { continue }
            let before = p.steps.count
            #expect(p.choose(preset.rawValue, from: "Size"), "\(preset)")
            #expect(p.board(ids[0])?.rect == IntRect(origin: IntPoint(x: 100, y: min(200, 3600 - size.height)), size: size), "\(preset)")
            #expect(p.steps.count == before + 1 && p.steps.last == "Resize Artboard")
            #expect(p.agreement.0, "\(preset): \(p.agreement.1)")
            p.session.undo()
        }
        #expect(p.choose("iPad", from: "Size"))
        #expect(p.menu("Orientation", in: p.panel)?.value == "Portrait")
        #expect(p.choose("Landscape", from: "Orientation"))
        #expect(p.board(ids[0])?.rect.size == IntSize(width: 2360, height: 1640))
        #expect(p.panel.wait { p.menu("Size", in: p.panel)?.value == "iPad" && p.menu("Orientation", in: p.panel)?.value == "Landscape" }, "a preset either way up")
        #expect(p.agreement.0, "\(p.agreement.1)")
        #expect(p.steps == ["Resize Artboard", "Resize Artboard"])
        p.session.undo()
        #expect(p.panel.wait { p.menu("Orientation", in: p.panel)?.value == "Portrait" })
        #expect(p.agreement.0, "\(p.agreement.1)")
        // From the options bar, and Custom in either one.
        #expect(p.choose("Letter", from: "Size", in: p.bar))
        #expect(p.panel.wait { p.menu("Size", in: p.panel)?.value == "Letter" })
        #expect(p.choose("Custom", from: "Size", in: p.bar))
        #expect(p.panel.wait { p.menu("Size", in: p.panel)?.value == "Custom" })
        #expect(p.agreement.0, "\(p.agreement.1)")
        #expect(p.choose("A4", from: "Size"))
        #expect(p.agreement.0, "\(p.agreement.1)")
        #expect(p.choose("Custom", from: "Size"))
        #expect(p.agreement.0, "\(p.agreement.1)")
        p.session.selectLayer(ids[1])
        #expect(p.agreement.0, "\(p.agreement.1)")
    }

    @Test func aSquareBoardHasNoOrientationToSwitch() throws {
        let (d, ids) = boards(IntRect(x: 20, y: 30, width: 50, height: 50))
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        let menu = try #require(p.menu("Orientation", in: p.panel))
        #expect(!menu.isEnabled && menu.help == "The artboard is square: change its width or height first.", "\(menu.help)")
        #expect(p.type("51", into: "Artboard width"))
        #expect(p.panel.wait { p.menu("Orientation", in: p.panel)?.value == "Landscape" && p.menu("Orientation", in: p.panel)?.isEnabled == true })
        #expect(p.choose("Portrait", from: "Orientation") && p.board(ids[0])?.rect.size == IntSize(width: 50, height: 51))
    }

    @Test(arguments: ArtboardModes.all) func artboardBackgroundsAreOneStepEach(_ mode: ColorMode, _ depth: BitDepth) throws {
        let (d, ids) = boards(mode: mode, depth: depth)
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        for (title, background) in [("Black", Artboard.Background.black), ("Transparent", .transparent), ("White", .white)] {
            let before = p.steps.count
            #expect(p.choose(title, from: "Background"))
            #expect(p.board(ids[0]) == Artboard(rect: frame, background: background))
            #expect(p.steps.count == before + 1 && p.steps.last == "Artboard Background")
            #expect(p.panel.wait { p.menu("Background", in: p.panel)?.value == title })
            #expect(p.agreement.0, "\(p.agreement.1)")
        }
        // Other changes nothing until a color is chosen in the picker.
        let before = p.steps.count
        #expect(p.choose("Other", from: "Background"))
        #expect(p.panel.press("Artboard Background Color"))
        let picker = try #require(p.panel.popover())
        #expect(p.steps.count == before && p.board(ids[0])?.background == .white)
        #expect(picker.type("336699", into: "Hex"))
        let color = try #require(RGBA(hex: "336699"))
        let expected = ArtboardTools.background(.color(mode == .grayscale ? d.grayCodeFromInterface(color) : color), in: d)
        #expect(p.board(ids[0])?.background == expected, "\(mode): \(String(describing: p.board(ids[0])?.background))")
        #expect(p.steps.count == before + 1 && p.steps.last == "Artboard Background")
        p.panel.closePopover()
        #expect(p.steps.count == before + 1, "closing the picker adds nothing")
        #expect(p.panel.wait { p.menu("Background", in: p.panel)?.value == "Other" })
        #expect(p.agreement.0, "\(p.agreement.1)")
        p.session.undo()
        #expect(p.board(ids[0])?.background == .white)
        #expect(p.panel.wait { p.menu("Background", in: p.panel)?.value == "White" })
        #expect(p.agreement.0, "\(p.agreement.1)")
        p.session.redo()
        #expect(p.board(ids[0])?.background == expected)
        #expect(p.agreement.0, "\(p.agreement.1)")
    }

    /// Boards need an RGB-backed document, so nothing converts one to inks. If one is there anyway, it is only shown.
    @Test func aBoardInInksIsShownAndNotEdited() throws {
        var d = try Document(size: IntSize(width: 240, height: 160), background: nil).convertedInks(profile: .generic(), format: .cmyk8)
        let board = Layer.artboard("Board", Artboard(rect: frame, background: .color(RGBA(r: 0.2, g: 0.4, b: 0.6))))
        d.layers = [board]
        d.setActiveLayer(board.id)
        let p = try ArtboardPanel(d, tool: .move)
        defer { p.close() }
        try p.requireSection()
        #expect(p.reads(frame) && p.menu("Background", in: p.panel)?.value == "Other")
        let reason = try #require(ToolID.artboard.unavailableReason(mode: .cmyk, depth: .eight))
        for name in ArtboardPanel.edges {
            #expect(p.panel.field(name)?.isEnabled == false && p.panel.field(name)?.help == reason, "\(name)")
        }
        for name in ["Size", "Orientation", "Background"] {
            #expect(p.menu(name, in: p.panel)?.isEnabled == false && p.menu(name, in: p.panel)?.help == reason, "\(name)")
        }
        #expect(p.panel.button("Artboard Background Color")?.isEnabled == false)
        p.session.setArtboardBackground(board.id, to: .color(RGBA(r: 1, g: 0, b: 0)))
        #expect(p.session.statusMessage == reason && p.steps.isEmpty && p.board(board.id) == board.artboard)
    }

    @Test(arguments: [LayerLocks.position, .all]) func aLockedBoardKeepsItsPlaceAndSize(_ locks: LayerLocks) throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        let reason = "The artboard position is locked."
        // Locked with a number still being typed: the engine refuses it.
        #expect(p.typeWithoutLeaving("50", into: "Artboard X"))
        p.session.setLocks(ids[0], locks)
        p.panel.window.makeFirstResponder(nil)
        #expect(p.panel.wait { p.session.statusMessage == reason })
        #expect(p.steps == ["Lock Layer"] && p.board(ids[0])?.rect == frame && offset(ids[3], p) == frame.origin)
        #expect(p.reads(frame))

        #expect(p.panel.wait { ArtboardPanel.edges.allSatisfy { p.panel.field($0)?.isEnabled == false } })
        for name in ArtboardPanel.edges { #expect(p.panel.field(name)?.help == reason, "\(name)") }
        for name in ["Size", "Orientation"] {
            #expect(p.menu(name, in: p.panel)?.isEnabled == false && p.menu(name, in: p.panel)?.help == reason, "\(name)")
        }
        // The background follows no lock, here or in the options bar.
        #expect(p.menu("Fill below the artboard’s layers", in: p.bar)?.isEnabled == true)
        #expect(p.choose("Black", from: "Background") && p.board(ids[0]) == Artboard(rect: frame, background: .black))
        #expect(p.agreement.0, "\(p.agreement.1)")

        p.session.setLocks(ids[0], [])
        #expect(p.panel.wait { ArtboardPanel.edges.allSatisfy { p.panel.field($0)?.isEnabled == true } })
        #expect(p.type("50", into: "Artboard X") && p.board(ids[0])?.rect.x == 50)
    }

    /// A number belongs to the board it was typed for, however the next board becomes active.
    @Test(arguments: [true, false]) func switchingBoardsMidEditKeepsTheNumberOnItsBoard(_ leavesTheFieldFirst: Bool) throws {
        for (field, rect) in [("Artboard X", IntRect(x: 50, y: 30, width: 60, height: 40)), ("Artboard height", IntRect(x: 20, y: 30, width: 60, height: 50))] {
            let (d, ids) = boards()
            let p = try ArtboardPanel(d)
            defer { p.close() }
            try p.requireSection()
            let other = try #require(p.board(ids[1]))
            #expect(p.typeWithoutLeaving("50", into: field))
            #expect(p.steps.isEmpty && p.board(ids[0])?.rect == frame, "nothing moves until the number is finished")
            if leavesTheFieldFirst { p.panel.window.makeFirstResponder(nil) }
            p.session.selectLayer(ids[1])
            #expect(p.reads(other.rect))
            #expect(p.board(ids[1]) == other && offset(ids[4], p) == IntPoint(x: 125, y: 15), "\(field) reached the other board")
            #expect(p.board(ids[0])?.rect == rect, "\(field): \(String(describing: p.board(ids[0])?.rect))")
            #expect(p.steps.count == 1 && p.session.document.activeLayerID == ids[1])
            #expect(p.agreement.0, "\(p.agreement.1)")
            // Nothing more comes of it.
            for _ in 0..<35 { p.panel.settle() }
            #expect(p.steps.count == 1)
            p.session.selectLayer(ids[0])
            #expect(p.reads(rect))
            p.session.undo()
            #expect(p.board(ids[0])?.rect == frame)
        }
    }

    /// The options bar's numbers belong to their board too.
    @Test(arguments: ["W", "H"], [true, false]) func anOptionsBarNumberStaysWithItsBoard(_ field: String, _ leavesTheFieldFirst: Bool) throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        let other = try #require(p.board(ids[1]))
        let size = field == "W" ? IntSize(width: 50, height: frame.height) : IntSize(width: frame.width, height: 50)
        #expect(p.typeWithoutLeaving("50", into: field, in: p.bar))
        #expect(p.steps.isEmpty && p.board(ids[0])?.rect == frame)
        if leavesTheFieldFirst { p.bar.window.makeFirstResponder(nil) }
        p.session.selectLayer(ids[1])
        #expect(p.bar.wait { p.board(ids[0])?.rect.size == size }, "\(String(describing: p.board(ids[0])?.rect))")
        for _ in 0..<35 { p.bar.settle() }
        #expect(p.board(ids[1]) == other && p.steps == ["Resize Artboard"] && p.session.document.activeLayerID == ids[1])
        #expect(p.agreement.0, "\(p.agreement.1)")
    }

    /// Undo that leaves the board isn't followed by the number that was being typed for it in the options bar.
    @Test func undoAwayFromABoardDropsTheOptionsBarsNumber() throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        p.session.perform("Select B") { $0.setActiveLayer(ids[1]) }
        p.session.perform("Select A") { $0.setActiveLayer(ids[0]) }
        #expect(p.agreement.0, "\(p.agreement.1)")
        #expect(p.typeWithoutLeaving("50", into: "W", in: p.bar))
        p.session.undo()
        for _ in 0..<35 { p.bar.settle() }
        #expect(p.session.document.activeLayerID == ids[1] && p.session.undoRedo.canRedo)
        #expect(p.board(ids[0])?.rect == frame && p.board(ids[1])?.rect.width == 50)
        #expect(p.agreement.0, "\(p.agreement.1)")
    }

    /// Arrow keys step a pixel and are recorded a moment later, once, on the board they were pressed for.
    @Test(arguments: [true, false]) func arrowKeysStepABoardByPixels(_ switches: Bool) async throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        #expect(p.typeWithoutLeaving("20", into: "Artboard X"))
        for key in [HostedPanel.Key.upArrow, .upArrow, .upArrow, .downArrow] { p.panel.key(key) }
        if switches { p.session.selectLayer(ids[1]) }
        #expect(await ChromaTestSupport.eventually(step: p.panel.settle) { !p.steps.isEmpty })
        try await Task.sleep(for: .milliseconds(700))   // Past the moment the keys are recorded.
        p.panel.settle()
        #expect(p.steps == ["Move Artboard"] && p.board(ids[0])?.rect.x == 22 && offset(ids[3], p)?.x == 22, "\(p.steps)")
        #expect(p.board(ids[1])?.rect.x == 120)
    }

    /// The same goes for the color picker.
    @Test func switchingBoardsWithTheColorPickerOpenLeavesTheOtherBoardAlone() throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        #expect(p.panel.press("Artboard Background Color"))
        let picker = try #require(p.panel.popover())
        #expect(picker.type("336699", into: "Hex"))
        let color = try #require(p.board(ids[0])?.background)
        p.session.selectLayer(ids[1])
        for _ in 0..<35 { p.panel.settle() }
        #expect(p.board(ids[1])?.background == .black && p.board(ids[0])?.background == color && color != .white)
        #expect(p.steps == ["Artboard Background"])
        #expect(p.agreement.0, "\(p.agreement.1)")
    }

    /// Undo that leaves the board isn't followed by the number that was being typed for it.
    @Test func undoAwayFromABoardDropsItsUnfinishedNumber() throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        p.session.perform("Select B") { $0.setActiveLayer(ids[1]) }
        p.session.perform("Select A") { $0.setActiveLayer(ids[0]) }
        #expect(p.reads(frame))
        #expect(p.typeWithoutLeaving("50", into: "Artboard X"))
        p.session.undo()
        #expect(p.panel.wait { p.text("Artboard X") == "\(p.session.document.activeLayer?.artboard?.rect.x ?? -1) px" })
        for _ in 0..<35 { p.panel.settle() }
        #expect(p.session.document.activeLayerID == ids[1] && p.session.undoRedo.canRedo)
        #expect(p.board(ids[0])?.rect == frame && p.board(ids[1])?.rect.x == 120)
    }

    @Test func artboardFieldsFollowTheCanvasAndTheActiveBoard() throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        let tool = p.session.activeTool
        p.session.viewport = Viewport(zoom: 1, center: .zero)
        func drag(from a: CGPoint, to b: CGPoint) {
            tool.mouseDown(ToolEvent(location: a), p.session)
            for e in [ToolEvent(location: b, modifiers: .control)] { tool.mouseDragged(e, p.session); tool.mouseUp(e, p.session) }
        }
        drag(from: CGPoint(x: 50, y: 45), to: CGPoint(x: 61, y: 52))
        let moved = IntRect(x: 31, y: 37, width: 60, height: 40)
        #expect(p.board(ids[0])?.rect == moved && p.reads(moved))
        #expect(p.agreement.0, "\(p.agreement.1)")
        drag(from: CGPoint(x: 91, y: 77), to: CGPoint(x: 100, y: 90))
        let resized = IntRect(x: 31, y: 37, width: 69, height: 53)
        #expect(p.board(ids[0])?.rect == resized && p.reads(resized))
        #expect(p.agreement.0, "\(p.agreement.1)")
        p.session.undo()
        #expect(p.reads(moved))
        // A press on the other board makes it the active one.
        drag(from: CGPoint(x: 140, y: 50), to: CGPoint(x: 140, y: 55))
        #expect(p.session.document.activeLayerID == ids[1] && p.reads(IntRect(x: 120, y: 15, width: 50, height: 90)))
        #expect(p.agreement.0, "\(p.agreement.1)")
        // The options bar's own fields.
        #expect(p.bar.type("33", into: "W"))
        #expect(p.reads(IntRect(x: 120, y: 15, width: 33, height: 90)))
        #expect(p.agreement.0, "\(p.agreement.1)")
    }

    /// A drag still held when a field is finished ends first: the Artboard tool's is dropped, as before any command, and
    /// the Move tool's is kept as its own step.
    @Test(arguments: [ToolID.artboard, .move]) func aPendingDragSettlesBeforeAnArtboardField(_ id: ToolID) throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d, tool: id)
        defer { p.close() }
        try p.requireSection()
        let tool = p.session.activeTool
        tool.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 45)), p.session)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 57, y: 60), modifiers: .control), p.session)
        #expect(tool.hasPendingState && p.steps.isEmpty)
        #expect(p.type("90", into: "Artboard X"))
        tool.mouseUp(ToolEvent(location: CGPoint(x: 57, y: 60), modifiers: .control), p.session)
        let rect = IntRect(x: 90, y: id == .move ? 45 : 30, width: 60, height: 40)
        #expect(p.board(ids[0])?.rect == rect && offset(ids[3], p) == rect.origin, "\(String(describing: p.board(ids[0])?.rect))")
        #expect(p.steps == (id == .move ? ["Move", "Move Artboard"] : ["Move Artboard"]), "\(p.steps)")
        #expect(p.reads(rect))
    }

    @Test func aHiddenBoardCanStillBeEdited() throws {
        let (d, ids) = boards()
        let p = try ArtboardPanel(d)
        defer { p.close() }
        try p.requireSection()
        p.session.setVisibility(ids[0], false)
        #expect(p.type("50", into: "Artboard X") && p.type("70", into: "Artboard width"))
        #expect(p.board(ids[0])?.rect == IntRect(x: 50, y: 30, width: 70, height: 40) && p.session.document.layer(ids[0])?.isVisible == false)
    }
}
