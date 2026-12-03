import AppKit
import ChromaCore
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
        #expect(c.state.mask == .init(isEnabled: true, applyReason: nil, paintsMask: false))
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
}
