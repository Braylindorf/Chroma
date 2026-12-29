import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import SwiftUI
import Testing

/// Layer Style UI: the dialog's editing model and the session operations behind the panel and menus.
/// Checks document state and history (styles don't render on this branch).
@MainActor
@Suite(.serialized) struct LayerStyleUITests {
    let app = AppModel()

    func makeSession() -> EditorSession {
        app.openWindow = nil
        let s = app.createDocument(NewDocumentSpec(name: "Styles", size: IntSize(width: 200, height: 120)))
        s.newLayer()
        return s
    }

    func freshDefaults() -> LayerStyleDefaults {
        LayerStyleDefaults(store: TestDefaults.make("tests.styles"))
    }

    func shadowStyle(distance: Double = 12) -> LayerStyle {
        var st = LayerStyle()
        var d = DropShadowEffect(); d.distance = distance
        st.dropShadow = d
        st.stroke = StrokeEffect()
        return st
    }

    // MARK: Dialog model

    @Test func overlayScalePreviewSettlesWithoutChangingTheStoredGrid() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let tile = ChromaCore.Pattern(name: "Tile", width: 2, height: 1, rgba8: Data([0, 0, 0, 255, 255, 0, 0, 255]))
        var style = LayerStyle()
        style.patternOverlay = PatternOverlayEffect(fill: PatternFill(pattern: tile, scale: 6, angle: 90))
        s.setLayerStyle(id, style, commit: "Overlay")
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        var displayed: PatternFill?
        s.onInvalidate = { [weak s] _ in displayed = s?.canvasDocument.layer(id)?.style?.patternOverlay?.fill }
        ed.style.patternOverlay?.fill.scale = 7
        let edited = try #require(s.document.layer(id)?.style?.patternOverlay?.fill)
        #expect(edited.drawsOnPixelGrid && displayed?.drawsOnPixelGrid == false)
        s.finishPatternPreview()
        #expect(displayed == edited)
        ed.style.patternOverlay?.fill.offset.x = 2
        ed.cancel()
        #expect(displayed == style.patternOverlay?.fill)
    }

    @Test func liveEditsChangeTheDocumentWithoutHistory() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let steps = s.history.entries.count
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        ed.setEnabled(.dropShadow, true)
        ed.effect(\.dropShadow, DropShadowEffect()).wrappedValue.distance = 30
        ed.blending.opacity = 40
        ed.light.angle = 45
        #expect(s.document.layer(id)?.style?.dropShadow?.distance == 30)
        #expect(s.document.layer(id)?.opacity == 0.4)
        #expect(s.document.globalLight.angle == 45)
        #expect(s.history.entries.count == steps, "live edits record nothing")
    }

    @Test func okRecordsOneLayerStyleStep() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let steps = s.history.entries.count
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        ed.setEnabled(.stroke, true)
        ed.effect(\.stroke, StrokeEffect()).wrappedValue.size = 8
        ed.setEnabled(.colorOverlay, true)
        ed.blending.mode = .multiply
        ed.light.altitude = 60
        ed.commit()
        #expect(s.history.entries.count == steps + 1)
        #expect(s.history.current.name == "Layer Style")
        let layer = try #require(s.committedDocument.layer(id))
        #expect(layer.style?.stroke?.size == 8)
        #expect(layer.style?.colorOverlay?.isEnabled == true)
        #expect(layer.blendMode == .multiply)
        #expect(s.committedDocument.globalLight.altitude == 60)
        s.undo()
        #expect(s.document.layer(id)?.style == nil, "one undo removes the whole edit")
        #expect(s.document.globalLight.altitude == 30)
    }

    // MARK: Opening it with a transform pending

    /// A layer whose Pattern Overlay is linked, with a Free Transform of it open. A large one is applied on a worker.
    private func transformedOverlay(large: Bool = false) throws -> (session: EditorSession, id: LayerID, overlay: PatternOverlayEffect) {
        app.openWindow = nil
        let side = large ? 700 : 40
        let cells = ChromaCore.Pattern(name: "Cells", width: 2, height: 1, rgba8: Data([255, 0, 0, 255, 0, 0, 255, 255]))
        let overlay = PatternOverlayEffect(pattern: cells, scale: 5, linkWithLayer: true)
        var layer = Layer.pixels("Box", buffer: PixelBuffer(width: side, height: side, fill: .black), at: IntPoint(x: 10, y: 10))
        layer.style = LayerStyle()
        layer.style?.patternOverlay = overlay
        let s = app.createDocument(NewDocumentSpec(name: "Overlay", size: IntSize(width: 800, height: 800)))
        s.addLayer(layer, name: "Add")
        SelectionTools.beginFreeTransform(s)
        let corner = CGPoint(x: 10 + side, y: 10 + side)
        s.activeTool.mouseDown(ToolEvent(location: corner, modifiers: .control), s)
        s.activeTool.mouseDragged(ToolEvent(location: corner - CGPoint(x: 10, y: 10), modifiers: .control), s)
        s.activeTool.mouseUp(ToolEvent(location: corner - CGPoint(x: 10, y: 10), modifiers: .control), s)
        try #require(s.isFreeTransforming && s.document.layer(layer.id)?.style?.patternOverlay == overlay)
        return (s, layer.id, overlay)
    }

    enum Opening: CaseIterable { case openBox, applying }

    @Test(arguments: Opening.allCases)
    func openingFinishesATransformSoItsOverlayStaysMoved(_ opening: Opening) throws {
        let (s, id, overlay) = try transformedOverlay(large: opening == .applying)
        if opening == .applying {
            #expect(s.activeTool.keyDown(.return, modifiers: [], s))
            try #require(SelectionTools.isApplyingTransform(in: s))
        }
        s.openLayerStyle(id)
        #expect(s.activeDialog == .layerStyle(id))
        #expect(s.history.current.name == "Free Transform" && !s.activeTool.hasPendingState)
        let moved = try #require(s.document.layer(id)?.style?.patternOverlay)
        #expect(moved != overlay)

        // The dialog reads the layer now. Its first change writes the whole style back.
        let cancelled = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        cancelled.start()
        cancelled.blending.opacity = 50
        #expect(s.document.layer(id)?.style?.patternOverlay == moved)
        cancelled.cancel()
        #expect(s.document.layer(id)?.style?.patternOverlay == moved && s.document.layer(id)?.opacity == 1)
        #expect(s.history.current.name == "Free Transform")

        let kept = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        kept.start()
        kept.setEnabled(.dropShadow, true)
        kept.commit()
        #expect(s.history.current.name == "Layer Style")
        #expect(s.document.layer(id)?.style?.patternOverlay == moved && s.document.layer(id)?.style?.dropShadow != nil)
    }

    @Test func aRefusedOpeningLeavesTheBoxOpen() throws {
        let (s, id, _) = try transformedOverlay()
        s.activeDialog = .imageSize
        s.openLayerStyle(id)
        #expect(s.activeDialog == .imageSize && s.isFreeTransforming)
        s.activeDialog = nil
        s.openLayerStyle(LayerID())
        #expect(s.activeDialog == nil && s.isFreeTransforming && s.history.current.name == "Add", "that layer is gone")

        // No pattern is left to start a Pattern Overlay from.
        let store = PatternPresetStore(defaults: TestDefaults.make("tests.styles.patterns"))
        for pattern in store.patterns { store.delete(id: pattern.id) }
        let patterns = app.patternStore
        app.patternStore = store
        defer { app.patternStore = patterns }
        s.document.updateLayer(id) { $0.style = nil }
        s.openLayerStyle(id, page: .effect(.patternOverlay), enable: true)
        #expect(s.activeDialog == nil && s.isFreeTransforming && s.history.current.name == "Add")
        #expect(s.statusMessage == "Define a pattern first.")

        // In CMYK the color mode is the reason, with or without a pattern.
        let ink = EditorSession(document: Document(size: IntSize(width: 8, height: 8), inkFormat: .cmyk8, profile: try .generic()),
                                name: "Ink", app: app, viewDefaults: TestDefaults.make("tests.styles.ink"))
        ink.openLayerStyle(try #require(ink.document.activeLayerID), page: .effect(.patternOverlay), enable: true)
        #expect(ink.activeDialog == nil && ink.statusMessage == ink.inkReason(.layerEffects) && ink.statusMessage != nil)
    }

    /// Color Range reads the picture as it opens, so an open box is finished by then, also one being applied on a worker.
    @Test(arguments: [(PixelFormat.rgba8, ColorMode.rgb), (.rgba16u, .rgb), (.rgba32f, .rgb), (.rgba8, .grayscale), (.rgba8, .lab)], Opening.allCases)
    func colorRangeOpensOnTheFinishedTransform(_ kind: (format: PixelFormat, mode: ColorMode), _ opening: Opening) throws {
        let side = opening == .applying ? 700 : 40, size = IntSize(width: 800, height: 800)
        let box = Layer.pixels("Box", buffer: PixelBuffer(width: side, height: side, fill: .black), at: IntPoint(x: 10, y: 10), format: kind.format)
        let ground = Layer.pixels("Ground", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white), format: kind.format)
        var document = Document(size: size, pixelFormat: kind.format, layers: [ground, box])
        document.colorMode = kind.mode
        document.setActiveLayer(box.id)
        let s = EditorSession(document: document, name: "Color Range", app: app, viewDefaults: TestDefaults.make("tests.styles.range"))
        SelectionTools.beginFreeTransform(s)
        let corner = CGPoint(x: 10 + side, y: 10 + side), end = corner - CGPoint(x: 20, y: 20)
        s.activeTool.mouseDown(ToolEvent(location: corner, modifiers: .control), s)
        s.activeTool.mouseDragged(ToolEvent(location: end, modifiers: .control), s)
        s.activeTool.mouseUp(ToolEvent(location: end, modifiers: .control), s)
        try #require(s.isFreeTransforming)
        if opening == .applying {
            #expect(s.activeTool.keyDown(.return, modifiers: [], s))
            try #require(SelectionTools.isApplyingTransform(in: s))
        }
        s.activeDialog = .colorRange
        #expect(s.activeDialog == .colorRange)
        #expect(s.history.entries.map(\.name) == ["Open", "Free Transform"] && !s.activeTool.hasPendingState)

        let samples = ColorRangeSamples(.black), shown = try s.colorRangeSource()().selection(samples, fuzziness: 0)
        s.activeDialog = nil
        #expect(s.selectColorRange(samples, fuzziness: 0, inverted: false))
        let selection = try #require(s.document.selection)
        #expect(shown.mask == selection.mask && shown.bounds == selection.bounds, "OK selects what the dialog showed")
        #expect(shown.bounds?.isEmpty == false)
        #expect(s.history.entries.map(\.name) == ["Open", "Free Transform", "Color Range"])
        s.undo()
        #expect(s.document.selection == nil && s.history.current.name == "Free Transform")
        s.undo()
        #expect(s.history.current.name == "Open")
    }

    /// Where Color Range is refused, the edit under the pointer goes on. With nothing pending it opens without a step.
    @Test func aRefusedColorRangeLeavesTheEditOpen() throws {
        let size = IntSize(width: 32, height: 32)
        let ink = EditorSession(document: Document(size: size, inkFormat: .cmyk8, profile: try .generic()), name: "Ink", app: app,
                                viewDefaults: TestDefaults.make("tests.styles.ink-range"))
        ink.selectTool(.rectangularMarquee)
        ink.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 4, y: 4)), ink)
        ink.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: 20, y: 20)), ink)
        try #require(ink.activeTool.hasPendingState)
        ink.activeDialog = .colorRange
        #expect(ink.activeDialog == nil && ink.statusMessage == ink.inkReason(.colorSelection) && ink.statusMessage != nil)
        #expect(ink.activeTool.hasPendingState && ink.history.entries.count == 1)

        let s = makeSession(), steps = s.history.entries.count
        s.activeDialog = .colorRange
        #expect(s.activeDialog == .colorRange && s.history.entries.count == steps)
    }

    @Test func okWithoutChangesRecordsNothing() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let steps = s.history.entries.count
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        ed.setEnabled(.satin, true)
        ed.setEnabled(.satin, false)
        ed.style = LayerStyle()
        ed.commit()
        #expect(s.history.entries.count == steps)
    }

    @Test func cancelRestoresStyleBlendingAndGlobalLight() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        s.setLayerStyle(id, shadowStyle(), commit: "Setup")
        let before = s.document
        let steps = s.history.entries.count
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        ed.setEnabled(.dropShadow, false)
        ed.setEnabled(.bevelEmboss, true)
        ed.blending.fill = 10
        ed.light = GlobalLight()
        ed.light.angle = -90
        #expect(s.document.layer(id)?.style?.bevelEmboss != nil)
        ed.cancel()
        #expect(s.document.layer(id)?.style == before.layer(id)?.style)
        #expect(s.document.layer(id)?.fillOpacity == 1)
        #expect(s.document.globalLight == before.globalLight)
        #expect(s.history.entries.count == steps, "cancel records nothing")
    }

    @Test func maskEffectFlagsPreviewCancelAndUndo() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let size = s.document.size
        s.document.updateLayer(id) { $0.mask = LayerMask(size: size) }
        s.commit("Add Mask")
        let steps = s.history.entries.count
        let editor = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        editor.start()
        #expect(editor.reasons.layerMask == nil && editor.reasons.vectorMask != nil)
        editor.blending.layerMaskHidesEffects = true
        #expect(s.document.layer(id)?.layerMaskHidesEffects == true)
        editor.preview = false
        #expect(s.document.layer(id)?.layerMaskHidesEffects == false)
        editor.preview = true
        #expect(s.document.layer(id)?.layerMaskHidesEffects == true)
        editor.cancel()
        #expect(s.document.layer(id)?.layerMaskHidesEffects == false)
        #expect(s.history.entries.count == steps)
        let committed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        committed.start()
        committed.blending.layerMaskHidesEffects = true
        committed.commit()
        #expect(s.history.entries.count == steps + 1)
        s.undo()
        #expect(s.document.layer(id)?.layerMaskHidesEffects == false)
        s.redo()
        #expect(s.document.layer(id)?.layerMaskHidesEffects == true)
    }

    @Test func routeOpensOnEffectAndSwitchesItOnLive() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        s.openLayerStyle(id, page: .effect(.outerGlow), enable: true)
        #expect(s.activeDialog == .layerStyle(id))
        let ed = LayerStyleEditor(session: s, layerID: id, route: LayerStyleRouting.pending[s.id], defaults: freshDefaults())
        #expect(ed.page == .effect(.outerGlow))
        #expect(s.document.layer(id)?.style == nil, "init changes nothing")
        ed.start()
        #expect(LayerStyleRouting.pending[s.id] == nil, "route consumed")
        #expect(s.document.layer(id)?.style?.outerGlow?.isEnabled == true)
        ed.cancel()
        #expect(s.document.layer(id)?.style == nil, "cancel takes the added effect away")
        s.activeDialog = nil
    }

    @Test func editingAnAbsentEffectSwitchesItOn() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        let b = ed.effect(\.innerShadow, InnerShadowEffect())
        #expect(b.wrappedValue == InnerShadowEffect(), "absent effect shows defaults")
        #expect(ed.style.innerShadow == nil)
        b.wrappedValue.size = 20
        #expect(ed.style.innerShadow?.isEnabled == true)
        #expect(ed.style.innerShadow?.size == 20)
    }

    @Test func useGlobalLightAngleMovesTheGlobalLight() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        let shadow = ed.effect(\.dropShadow, DropShadowEffect())
        ed.angle(local: shadow.angle, useGlobal: true).wrappedValue = 10
        #expect(s.document.globalLight.angle == 10)
        ed.angle(local: shadow.angle, useGlobal: false).wrappedValue = -30
        #expect(ed.style.dropShadow?.angle == -30)
        #expect(s.document.globalLight.angle == 10)
    }

    @Test func previewOffShowsOriginalAndOkStillApplies() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        ed.setEnabled(.colorOverlay, true)
        ed.preview = false
        #expect(s.document.layer(id)?.style == nil)
        ed.commit()
        #expect(s.committedDocument.layer(id)?.style?.colorOverlay != nil)
    }

    @Test func listKeyboardMovesAndToggles() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: freshDefaults())
        ed.start()
        ed.movePage(by: 1)
        #expect(ed.page == .effect(.bevelEmboss))
        ed.toggleSelected()
        #expect(ed.isEnabled(.bevelEmboss))
        ed.toggleSelected()
        #expect(!ed.isEnabled(.bevelEmboss))
        ed.movePage(by: 100)
        #expect(ed.page == .effect(.dropShadow))
        ed.movePage(by: -100)
        #expect(ed.page == .blending)
    }

    @Test func adjustmentLayersGetBlendingOnly() throws {
        let s = makeSession()
        s.addAdjustmentLayer(AdjustmentKind.allCases.first(where: \.supportsLayer)!.defaultValue)
        let id = try #require(s.document.activeLayerID)
        #expect(s.styleProblem(s.document.layer(id)) != nil)
        let ed = LayerStyleEditor(session: s, layerID: id, route: .init(page: .effect(.dropShadow), enable: true), defaults: freshDefaults())
        ed.start()
        #expect(ed.page == .blending)
        #expect(s.document.layer(id)?.style == nil)
        ed.movePage(by: 1)
        #expect(ed.page == .blending)
    }

    @Test func makeDefaultAndResetToDefault() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        let defaults = freshDefaults()
        let ed = LayerStyleEditor(session: s, layerID: id, route: nil, defaults: defaults)
        ed.start()
        ed.effect(\.dropShadow, DropShadowEffect()).wrappedValue.size = 42
        ed.makeDefault(.dropShadow)
        #expect(defaults.style.dropShadow?.size == 42)
        ed.effect(\.dropShadow, DropShadowEffect()).wrappedValue.size = 3
        ed.resetToDefault(.dropShadow)
        #expect(ed.style.dropShadow?.size == 42)
        // A newly switched-on effect starts from the saved default.
        var fresh = LayerStyle()
        LayerEffectKind.dropShadow.setEnabled(true, in: &fresh, defaults: defaults.style)
        #expect(fresh.dropShadow?.size == 42)
    }

    // MARK: Session operations

    @Test func copyPasteClear() throws {
        let s = makeSession()
        let a = try #require(s.document.activeLayerID)
        s.setLayerStyle(a, shadowStyle(), commit: "Setup")
        s.copyLayerStyle()
        #expect(app.copiedLayerStyle == shadowStyle())
        s.newLayer()
        let b = try #require(s.document.activeLayerID)
        s.pasteLayerStyle()
        #expect(s.document.layer(b)?.style == shadowStyle())
        #expect(s.history.current.name == "Paste Layer Style")
        #expect(s.document.selectionHasStyle)
        s.clearLayerStyle()
        #expect(s.document.layer(b)?.style == nil)
        #expect(s.document.layer(a)?.style != nil)
        #expect(s.history.current.name == "Clear Layer Style")
    }

    @Test func effectEyeAndMasterSwitchEachRecordAStep() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        s.setLayerStyle(id, shadowStyle(), commit: "Setup")
        let steps = s.history.entries.count
        s.setEffectEnabled(id, .dropShadow, false)
        #expect(s.document.layer(id)?.style?.dropShadow?.isEnabled == false)
        #expect(s.history.current.name == "Hide Effect")
        s.setEffectEnabled(id, .dropShadow, false)   // no-op
        #expect(s.history.entries.count == steps + 1)
        s.setLayerEffectsEnabled(id, false)
        #expect(s.document.layer(id)?.style?.isEnabled == false)
        #expect(s.history.current.name == "Hide Effects")
        s.undo(); s.undo()
        #expect(s.document.layer(id)?.style == shadowStyle())
        s.setEffectEnabled(id, .satin, true)         // absent effects aren't added from the eye
        #expect(s.document.layer(id)?.style?.satin == nil)
    }

    @Test func deleteLastEffectRemovesStyle() throws {
        let s = makeSession()
        let id = try #require(s.document.activeLayerID)
        s.setLayerStyle(id, shadowStyle(), commit: "Setup")
        s.deleteEffect(id, .dropShadow)
        #expect(s.document.layer(id)?.style?.dropShadow == nil)
        s.deleteEffect(id, .stroke)
        #expect(s.document.layer(id)?.style == nil)
    }

    @Test func hideAllEffectsToggles() throws {
        let s = makeSession()
        let a = try #require(s.document.activeLayerID)
        s.setLayerStyle(a, shadowStyle(), commit: "Setup")
        s.newLayer()
        let b = try #require(s.document.activeLayerID)
        s.setLayerStyle(b, shadowStyle(distance: 4), commit: "Setup")
        #expect(!s.document.allEffectsHidden)
        s.toggleAllEffects()
        #expect(s.document.allEffectsHidden)
        #expect(s.history.current.name == "Hide All Effects")
        #expect(s.document.layer(a)?.style?.isEnabled == false && s.document.layer(b)?.style?.isEnabled == false)
        s.toggleAllEffects()
        #expect(!s.document.allEffectsHidden)
        #expect(s.history.current.name == "Show All Effects")
    }

    @Test func dragMovesOrCopiesStylesAndEffects() throws {
        let s = makeSession()
        let a = try #require(s.document.activeLayerID)
        s.setLayerStyle(a, shadowStyle(), commit: "Setup")
        s.newLayer()
        let b = try #require(s.document.activeLayerID)

        s.transferLayerStyle(from: a, to: b, copy: true)
        #expect(s.document.layer(a)?.style == shadowStyle())
        #expect(s.document.layer(b)?.style == shadowStyle())

        s.clearLayerStyle()   // b
        s.transferLayerStyle(from: a, to: b, copy: false)
        #expect(s.document.layer(a)?.style == nil)
        #expect(s.document.layer(b)?.style == shadowStyle())
        #expect(s.history.current.name == "Move Layer Style")

        s.transferEffect(.stroke, from: b, to: a, copy: false)
        #expect(s.document.layer(a)?.style?.stroke != nil && s.document.layer(a)?.style?.dropShadow == nil)
        #expect(s.document.layer(b)?.style?.stroke == nil && s.document.layer(b)?.style?.dropShadow != nil)
        s.transferEffect(.dropShadow, from: b, to: a, copy: true)
        #expect(s.document.layer(a)?.style?.dropShadow != nil && s.document.layer(b)?.style?.dropShadow != nil)
        #expect(s.history.current.name == "Copy Effect")
    }

    @Test func stylesDontMoveOntoAdjustmentLayers() throws {
        let s = makeSession()
        let a = try #require(s.document.activeLayerID)
        s.setLayerStyle(a, shadowStyle(), commit: "Setup")
        s.addAdjustmentLayer(AdjustmentKind.allCases.first(where: \.supportsLayer)!.defaultValue)
        let adj = try #require(s.document.activeLayerID)
        let steps = s.history.entries.count
        s.transferLayerStyle(from: a, to: adj, copy: true)
        #expect(s.document.layer(adj)?.style == nil)
        #expect(s.history.entries.count == steps)
    }

    @Test func globalLightRequestAndCommit() throws {
        let s = makeSession()
        s.openGlobalLight()
        #expect(s.activeDialog == .globalLight)
        s.activeDialog = nil
        var l = GlobalLight(); l.angle = 75
        s.setGlobalLight(l, commit: "Global Light")
        #expect(s.history.current.name == "Global Light")
        #expect(s.document.globalLight.angle == 75)
    }

    @Test func angleHelpers() {
        #expect(normalizedAngle(190) == -170)
        #expect(normalizedAngle(-180) == 180)
        #expect(normalizedAngle(540) == 180)
        #expect(normalizedAngle(45) == 45)
        for c in EffectContour.allCases {
            for x in stride(from: 0.0, through: 1.0, by: 0.05) {
                let y = c.previewValue(x)
                #expect(y >= 0 && y <= 1, "\(c) at \(x) = \(y)")
            }
        }
    }
}

@MainActor @Test(arguments: [ColorScheme.light, .dark])
func missingMasksDisableEffectCheckboxesWithReasons(scheme: ColorScheme) async throws {
    let defaults = TestDefaults.make("layer-style-mask-options")
    let app = AppModel(swatchDefaults: defaults)
    app.preferences = GeneralPreferences(defaults: defaults)
    app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
    let layer = Layer.pixels("Paint")
    let doc = Document(size: IntSize(width: 80, height: 60), layers: [layer])
    let session = EditorSession(document: doc, name: "Mask Options", app: app, viewDefaults: defaults)
    let editor = LayerStyleEditor(session: session, layerID: layer.id, route: nil,
                                  defaults: LayerStyleDefaults(store: defaults))
    let panel = HostedPanel(BlendingOptionsEditor(editor: editor).environment(\.colorScheme, scheme),
                            size: CGSize(width: 500, height: 350))
    defer { panel.close() }
    let labels = ["Layer Mask Hides Effects", "Vector Mask Hides Effects"]
    #expect(await eventually(step: { panel.settle() }) {
        labels.allSatisfy { label in panel.elements.contains { $0.label == label } }
    })
    for (label, reason) in zip(labels, ["This layer has no layer mask.", "This layer has no vector mask."]) {
        let checkbox = try #require(panel.elements.first { $0.label == label })
        let enabled = checkbox.isEnabled
        let help = checkbox.help
        #expect(!enabled, "\(label)")
        #expect(help.contains(reason), "\(label)")
    }
}
