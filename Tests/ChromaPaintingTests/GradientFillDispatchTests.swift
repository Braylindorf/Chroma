import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// The session's own refusals for Gradient Fill layers, for callers that get past a control.
@MainActor @Suite(.serialized) struct GradientFillDispatchTests {
    private func session(_ mode: ColorMode = .rgb, _ depth: BitDepth = .eight, fill: GradientFill = GradientFill()) -> (EditorSession, LayerID) {
        var d = GradientFillPanel.document(mode, depth)
        let layer = Layer(name: "Sky", content: .gradientFill(fill))
        d.layers.append(layer)
        d.setActiveLayer(layer.id)
        let app = AppModel(swatchDefaults: TestDefaults.make("gradient-fill-dispatch"))
        app.openWindow = nil
        return (EditorSession(document: d, name: "Dispatch", app: app, viewDefaults: TestDefaults.make("gradient-fill-dispatch-view")), layer.id)
    }
    private func fill(_ s: EditorSession, _ id: LayerID) -> GradientFill? {
        if case .gradientFill(let f)? = s.document.layer(id)?.content { f } else { nil }
    }

    @Test func aLockedLayerRefusesWithTheReason() throws {
        let (s, id) = session()
        for locks: LayerLocks in [.pixels, .all] {
            s.setLocks(id, locks)
            let count = s.history.entries.count, before = fill(s, id)
            s.statusMessage = nil
            s.updateGradientFill(id, GradientFill(style: .radial), commit: true)
            #expect(fill(s, id) == before && s.history.entries.count == count)
            #expect(s.statusMessage == s.document.layer(id).flatMap(EditorSession.contentLockReason) && s.statusMessage != nil)
        }
        // The other locks and a hidden layer don't refuse it, as for a Solid Color layer.
        s.setLocks(id, .position)
        s.setVisibility(id, false)
        s.updateGradientFill(id, GradientFill(style: .radial), commit: true)
        #expect(fill(s, id)?.style == .radial && s.history.current.name == "Modify Fill Layer")
    }

    @Test func nativeCMYKRefusesBoth() throws {
        let app = AppModel(swatchDefaults: TestDefaults.make("gradient-fill-dispatch-ink"))
        app.openWindow = nil
        let s = try app.createInkDocument(NewDocumentSpec(size: IntSize(width: 24, height: 16), colorMode: .cmyk), profile: CMYKProfile.generic())
        let layers = s.document.allLayers.map(\.id), count = s.history.entries.count
        s.addGradientFillLayer()
        #expect(s.statusMessage == "Adjustment and fill layers are unavailable for native CMYK plates.")
        s.statusMessage = nil
        s.updateGradientFill(try #require(layers.first), GradientFill(), commit: true)
        #expect(s.statusMessage == "Adjustment and fill layers are unavailable for native CMYK plates.")
        #expect(s.document.allLayers.map(\.id) == layers && s.history.entries.count == count)
    }

    /// Each step of a drag asks the canvas for a new frame.
    @Test func liveEditsRedrawTheCanvas() throws {
        let (s, id) = session()
        var redraws = 0
        s.onInvalidate = { if $0 == nil { redraws += 1 } }
        for step in 1...3 {
            s.updateGradientFill(id, GradientFill(angle: Double(step)), commit: false)
            #expect(redraws == step)
        }
    }

    /// A late edit can arrive for a layer that is gone, or that holds something else by then.
    @Test func onlyAGradientFillTakesSettings() throws {
        let (s, id) = session()
        s.updateGradientFill(LayerID(), GradientFill(style: .radial), commit: true)
        let below = s.document.layers[0].id
        s.updateGradientFill(below, GradientFill(style: .radial), commit: true)
        #expect(s.document.layer(below)?.kind == .pixels && s.document.layers.count == 2)
        var broken = GradientFill()
        broken.scale = 0
        s.updateGradientFill(id, broken, commit: true)
        broken.scale = .nan
        s.updateGradientFill(id, broken, commit: true)
        s.updateGradientFill(id, GradientFill(), commit: true)
        #expect(fill(s, id) == GradientFill() && s.history.entries.count == 1, "\(s.history.entries.map(\.name))")
    }

    @Test(arguments: GradientFillPanel.modes) func stopsTakeColorsTheModeHolds(_ m: (ColorMode, BitDepth)) throws {
        let (s, id) = session(m.0, m.1)
        let pink = RGBA(r: 1.4, g: 0.1, b: 0.4, a: 0.5)
        s.updateGradientFill(id, GradientFill(gradient: .twoColor(pink, .white)), commit: false)
        let live = fill(s, id)?.gradient.stops.first?.color
        #expect(live == s.document.constrainColor(pink) && live?.a == 0.5)
        s.updateGradientFill(id, GradientFill(gradient: .twoColor(pink, .white)), commit: true)
        #expect(fill(s, id)?.gradient.stops.first?.color == live && s.history.entries.count == 2, "the commit keeps what was shown")
    }

    /// Solid Color layers are numbered too, and the color they already have is no step.
    @Test func solidColorLayersFollowTheSameRules() throws {
        let (s, _) = session(.grayscale)
        s.addSolidColorLayer(.black)
        s.addSolidColorLayer(.black)
        #expect(s.document.layers.suffix(2).map(\.name) == ["Color Fill 1", "Color Fill 2"])
        let id = try #require(s.document.activeLayerID), count = s.history.entries.count
        s.updateSolidColor(id, .white, commit: false)
        s.updateSolidColor(id, .black, commit: true)
        #expect(s.history.entries.count == count)
        s.updateSolidColor(id, RGBA(r: 1, g: 0, b: 0), commit: true)
        guard case .solidColor(let gray)? = s.document.activeLayer?.content else { Issue.record("Not a fill layer"); return }
        #expect(gray.r == gray.g && gray.g == gray.b && gray.r > 0 && s.history.entries.count == count + 1)
    }

    /// Only the shared app keeps presets in the person's defaults.
    @Test func eachAppHasItsOwnPresets() {
        let defaults = TestDefaults.make("gradient-fill-presets")
        let app = AppModel(swatchDefaults: defaults), other = AppModel(swatchDefaults: nil)
        app.gradientStore.add(.blackWhite, name: "Mine")
        #expect(GradientPresetStore(defaults: defaults).presets.last?.gradient.name == "Mine")
        #expect(app.gradientStore !== GradientPresetStore.shared && other.gradientStore.presets.map(\.gradient) == GradientEditor.presets)
    }
}
