import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

@MainActor
@Test func effectTransfersRespectTargetDrawing() throws {
    for legacy in [false, true] {
        for whole in [false, true] {
            let defaults = TestDefaults.make("effect-drawing")
            let app = AppModel(swatchDefaults: defaults)
            var src = Layer(name: "Source", content: .solidColor(.black))
            src.style = LayerStyle()
            src.style?.usesCoverageDrawing = legacy ? nil : true
            src.style?.stroke = StrokeEffect()
            var dest = Layer.group("Group", children: [])
            dest.style = LayerStyle()
            dest.style?.usesCoverageDrawing = legacy ? true : nil
            dest.style?.innerGlow = InnerGlowEffect()
            let doc = Document(size: .init(width: 16, height: 16), layers: [src, dest])
            let session = EditorSession(document: doc, name: "Effects", app: app, viewDefaults: defaults)
            session.copyLayerStyle(from: src.id)
            session.pasteLayerStyle(to: [dest.id])
            #expect(session.document.layer(dest.id)?.style?.usesCoverageDrawing == dest.style?.usesCoverageDrawing)
            #expect(session.statusMessage != nil)
            session.undo()
            session.statusMessage = nil
            func transfer() {
                if whole { session.transferLayerStyle(from: src.id, to: dest.id, copy: true) }
                else { session.transferEffect(.stroke, from: src.id, to: dest.id, copy: false) }
            }
            transfer()
            let changed = try #require(session.document.layer(dest.id)?.style)
            #expect(changed.stroke != nil && changed.usesCoverageDrawing == dest.style?.usesCoverageDrawing)
            #expect(session.statusMessage != nil)
            session.undo()
            session.deleteEffect(dest.id, .innerGlow)
            transfer()
            #expect(session.document.layer(dest.id)?.style == src.style)
        }
    }
}

/// An overlay blends differently on a layer from an earlier version only where the layer's mode or Fill reaches it.
@MainActor
@Test func overlayTransfersSayWhenTheyLookDifferent() throws {
    let defaults = TestDefaults.make("overlay-drawing")
    let app = AppModel(swatchDefaults: defaults)
    var source = Layer(name: "Source", content: .solidColor(.black))
    source.style = LayerStyle()
    source.style?.colorOverlay = ColorOverlayEffect()
    var target = Layer(name: "Target", content: .solidColor(.white))
    target.style = LayerStyle()
    target.style?.usesCoverageDrawing = nil
    target.style?.satin = SatinEffect()
    for (mode, says) in [(BlendMode.normal, false), (.multiply, true)] {
        target.blendMode = mode
        let document = Document(size: .init(width: 16, height: 16), layers: [source, target])
        let session = EditorSession(document: document, name: "Overlays", app: app, viewDefaults: defaults)
        session.transferEffect(.colorOverlay, from: source.id, to: target.id, copy: true)
        #expect((session.statusMessage != nil) == says, "moved to \(mode)")
        session.statusMessage = nil
        session.copyLayerStyle(from: source.id)
        session.pasteLayerStyle(to: [target.id])
        #expect((session.statusMessage != nil) == says, "pasted to \(mode)")
    }
}

@MainActor
@Test func effectDefaultsAndDuplicatesKeepDrawing() throws {
    let store = TestDefaults.make("effect-defaults")
    let app = AppModel(swatchDefaults: store)
    var old = Layer(name: "Old", content: .solidColor(.black))
    old.style = LayerStyle()
    old.style?.usesCoverageDrawing = nil
    old.style?.stroke = StrokeEffect()
    let fresh = Layer(name: "New", content: .solidColor(.white))
    let doc = Document(size: .init(width: 16, height: 16), layers: [old, fresh])
    let session = EditorSession(document: doc, name: "Presets", app: app, viewDefaults: store)
    session.duplicateLayer(old.id)
    #expect(session.document.layers.filter { $0.style == old.style }.count == 2)
    let defaults = LayerStyleDefaults(store: store)
    defaults.makeDefault(.stroke, from: try #require(old.style))
    var current = LayerStyle()
    current.outerGlow = OuterGlowEffect()
    defaults.makeDefault(.outerGlow, from: current)
    let editor = LayerStyleEditor(session: session, layerID: fresh.id, route: nil, defaults: defaults)
    editor.setEnabled(.stroke, true)
    #expect(editor.style.usesCoverageDrawing == nil)
    session.statusMessage = nil
    editor.resetToDefault(.outerGlow)
    #expect(editor.style.outerGlow != nil && editor.style.usesCoverageDrawing == nil)
    #expect(session.statusMessage != nil)
    editor.cancel()
    let edit = LayerStyleEditor(session: session, layerID: fresh.id, route: nil, defaults: defaults)
    edit.effect(\.stroke, StrokeEffect()).wrappedValue.size = 12
    #expect(edit.style.usesCoverageDrawing == nil)
    edit.cancel()
}

@MainActor
@Test func absentEffectDefaultKeepsCurrentDrawing() {
    let store = TestDefaults.make("absent-effect")
    let app = AppModel(swatchDefaults: store)
    var layer = Layer(name: "Old", content: .solidColor(.white))
    layer.style = LayerStyle()
    layer.style?.usesCoverageDrawing = nil
    layer.style?.stroke = StrokeEffect()
    let doc = Document(size: .init(width: 4, height: 4), layers: [layer])
    let session = EditorSession(document: doc, name: "Defaults", app: app, viewDefaults: store)
    let defaults = LayerStyleDefaults(store: store)
    let editor = LayerStyleEditor(session: session, layerID: layer.id, route: nil, defaults: defaults)
    editor.makeDefault(.outerGlow)
    editor.makeDefault(.stroke)
    #expect(defaults.usesCoverageDrawing(for: .outerGlow) == true)
    #expect(defaults.usesCoverageDrawing(for: .stroke) == nil)
    editor.cancel()
}

@MainActor
@Test func patternOverlayDefaultKeepsItsSampling() {
    let defaults = LayerStyleDefaults(store: TestDefaults.make("pattern-default"))
    let tile = Pattern(name: "Tile", width: 1, height: 1, rgba8: Data([1, 2, 3, 255]))
    for sampling in [nil, true] {
        var style = LayerStyle()
        style.patternOverlay = PatternOverlayEffect(fill: PatternFill(pattern: tile, scale: 0.5))
        style.patternOverlay?.fill.placement.usesPixelGrid = sampling
        defaults.makeDefault(.patternOverlay, from: style)
        #expect(defaults.patternOverlay?.fill.placement.usesPixelGrid == sampling)
    }
}

@MainActor
@Test func effectDrawingMessageOnlyForChangedEffects() {
    let store = TestDefaults.make("effect-message")
    let app = AppModel(swatchDefaults: store)
    var source = Layer(name: "Source", content: .solidColor(.white))
    source.style = LayerStyle()
    source.style?.colorOverlay = ColorOverlayEffect()
    var old = Layer(name: "Old", content: .solidColor(.black))
    old.style = LayerStyle()
    old.style?.usesCoverageDrawing = nil
    old.style?.stroke = StrokeEffect()
    let fresh = Layer(name: "Empty", content: .solidColor(.black))
    let doc = Document(size: .init(width: 4, height: 4), layers: [source, old, fresh])
    let session = EditorSession(document: doc, name: "Notice", app: app, viewDefaults: store)
    session.transferEffect(.colorOverlay, from: source.id, to: old.id, copy: true)
    #expect(session.statusMessage == nil)
    session.undo()
    session.statusMessage = nil
    session.copyLayerStyle(from: source.id)
    session.pasteLayerStyle(to: [old.id, fresh.id])
    #expect(session.statusMessage == nil)
    session.undo()
    session.statusMessage = nil
    let editor = LayerStyleEditor(session: session, layerID: old.id, route: nil, defaults: LayerStyleDefaults(store: store))
    editor.resetToDefault(.stroke)
    #expect(session.statusMessage == nil)
    editor.cancel()
    session.copyLayerStyle(from: old.id)
    session.pasteLayerStyle(to: [source.id, fresh.id])
    #expect(session.statusMessage?.contains("layers") == true)
}
