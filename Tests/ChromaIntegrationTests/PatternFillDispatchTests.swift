import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

/// The session's own refusals for Pattern Fill layers, for callers that get past a control.
@MainActor @Suite(.serialized) struct PatternFillDispatchTests {
    private static let cells = GradientFillPanel.cells, bars = GradientFillPanel.bars

    private func session(_ mode: ColorMode = .rgb, _ depth: BitDepth = .eight) throws -> (EditorSession, LayerID) {
        var d = GradientFillPanel.document(mode, depth)
        let layer = Layer(name: "Tiles", content: .patternFill(d.constrainPatternFill(PatternFill(pattern: Self.cells))))
        d.layers.append(layer)
        d.setActiveLayer(layer.id)
        return (EditorSession(document: d, name: "Dispatch", app: app(), viewDefaults: TestDefaults.make("pattern-fill-dispatch-view")), layer.id)
    }
    private func app() -> AppModel {
        let defaults = TestDefaults.make("pattern-fill-dispatch"), app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.patternStore = PatternPresetStore(defaults: defaults)
        return app
    }
    private func fill(_ s: EditorSession, _ id: LayerID) -> PatternFill? {
        if case .patternFill(let f)? = s.document.layer(id)?.content { f } else { nil }
    }

    @Test func aLockedLayerRefusesWithTheReason() throws {
        let (s, id) = try session()
        for locks: LayerLocks in [.pixels, .all] {
            s.setLocks(id, locks)
            let count = s.history.entries.count, before = fill(s, id)
            s.statusMessage = nil
            s.updatePatternFill(id, PatternFill(pattern: Self.bars, scale: 2), commit: true)
            #expect(fill(s, id) == before && s.history.entries.count == count)
            #expect(s.statusMessage == s.document.layer(id).flatMap(EditorSession.contentLockReason) && s.statusMessage != nil)
        }
        // The other locks and a hidden layer don't refuse it, as for a Solid Color layer.
        s.setLocks(id, .position)
        s.setVisibility(id, false)
        s.updatePatternFill(id, PatternFill(pattern: Self.bars, scale: 2), commit: true)
        #expect(fill(s, id) == PatternFill(pattern: Self.bars, scale: 2) && s.history.current.name == "Modify Fill Layer")
    }

    /// Each step of a drag is drawn, and only the last is recorded.
    @Test func aDragRedrawsAndRecordsOneStep() throws {
        let (s, id) = try session()
        var redraws = 0
        s.onInvalidate = { if $0 == nil { redraws += 1 } }
        let count = s.history.entries.count
        for scale in [1.5, 2, 2.5] { s.updatePatternFill(id, PatternFill(pattern: Self.bars, scale: scale), commit: false) }
        #expect(redraws == 3 && s.history.entries.count == count)
        s.updatePatternFill(id, PatternFill(pattern: Self.bars, scale: 2.5), commit: true)
        #expect(fill(s, id)?.scale == 2.5 && s.history.entries.count == count + 1)
    }

    @Test func nativeCMYKRefusesBoth() throws {
        let app = app()
        let s = try app.createInkDocument(NewDocumentSpec(size: IntSize(width: 24, height: 16), colorMode: .cmyk), profile: CMYKProfile.generic())
        let layers = s.document.allLayers.map(\.id), count = s.history.entries.count, reason = "Adjustment and fill layers are unavailable for native CMYK plates."
        #expect(s.newPatternFillReason == reason)
        s.addPatternFillLayer()
        #expect(s.statusMessage == reason)
        s.statusMessage = nil
        s.updatePatternFill(try #require(layers.first), PatternFill(pattern: Self.cells), commit: true)
        #expect(s.statusMessage == reason)
        #expect(s.document.allLayers.map(\.id) == layers && s.history.entries.count == count)
    }

    /// No pattern, one that is too large and one whose file data is damaged.
    @Test func aPatternThatCantFillIsRefusedWithTheReason() throws {
        let (s, id) = try session()
        let store = s.patternStore, count = s.history.entries.count, before = fill(s, id)
        for pattern in store.patterns { store.delete(id: pattern.id) }
        #expect(s.newPatternFillReason == "Define a pattern first.")
        s.addPatternFillLayer()
        #expect(s.statusMessage == "Define a pattern first.")
        let damaged = ChromaCore.Pattern(id: UUID(), name: "Damaged", size: IntSize(width: 1, height: 1), bytes: Data([1, 2, 3, 255]), words: Data([1]), floats: nil)
        for pattern in [ChromaCore.Pattern(name: "Large", width: 2049, height: 2048, rgba8: Data(count: 2049 * 2048 * 4)), damaged] {
            let reason = "“\(pattern.name)” can't fill a layer. Choose a pattern of up to 4 megapixels and 16,384 pixels a side."
            store.add(pattern)
            s.statusMessage = nil
            s.addPatternFillLayer()
            #expect(s.statusMessage == reason)
            s.updatePatternFill(id, PatternFill(pattern: pattern), commit: true)
        }
        #expect(s.document.layers.count == 2 && fill(s, id) == before && s.history.entries.count == count)
    }

    /// Each step of a drag asks the canvas for a new frame, and keeps the pixels the caches know.
    @Test func liveEditsRedrawTheCanvas() throws {
        let (s, id) = try session(.grayscale)
        let pixels = try #require(fill(s, id)?.storage)
        var redraws = 0
        s.onInvalidate = { if $0 == nil { redraws += 1 } }
        for step in 1...3 {
            s.updatePatternFill(id, PatternFill(pattern: try #require(fill(s, id)).pattern, angle: Double(step)), commit: false)
            #expect(redraws == step && fill(s, id)?.storage === pixels)
        }
    }

    /// A late edit can arrive for a layer that is gone, or that holds something else by then.
    @Test func onlyAPatternFillTakesSettings() throws {
        let (s, id) = try session()
        let edit = PatternFill(pattern: Self.bars)
        s.updatePatternFill(LayerID(), edit, commit: true)
        let below = s.document.layers[0].id
        s.updatePatternFill(below, edit, commit: true)
        #expect(s.document.layer(below)?.kind == .pixels && s.document.layers.count == 2)
        for scale in [0, 0.009, 10.1, .nan] { s.updatePatternFill(id, PatternFill(pattern: Self.cells, scale: scale), commit: true) }
        s.updatePatternFill(id, PatternFill(pattern: Self.cells, offset: SIMD2(.infinity, 0)), commit: true)
        s.updatePatternFill(id, PatternFill(pattern: Self.cells), commit: true)
        #expect(fill(s, id) == PatternFill(pattern: Self.cells) && s.history.entries.count == 1, "\(s.history.entries.map(\.name))")
    }

    /// The live edit has the colors of the mode already, so the step that records it changes nothing more.
    @Test(arguments: GradientFillPanel.modes) func anotherPatternTakesColorsTheModeHolds(_ m: (ColorMode, BitDepth)) throws {
        let (s, id) = try session(m.0, m.1)
        s.updatePatternFill(id, PatternFill(pattern: GradientFillPanel.words, scale: 2), commit: false)
        let live = try #require(fill(s, id))
        for y in 0..<2 {
            for x in 0..<2 {
                let kept = RGBA(premultiplied: live.pattern.floatPremultipliedPixel(atX: x, y: y))
                let wanted = s.document.constrainColor(RGBA(premultiplied: GradientFillPanel.words.floatPremultipliedPixel(atX: x, y: y)))
                #expect(GradientFillPanel.gap(kept.simd, wanted.simd) <= (s.document.pixelFormat == .rgba8 ? 1.01 / 255 : 0.0001), "\(m) \(kept) \(wanted)")
            }
        }
        s.updatePatternFill(id, PatternFill(pattern: GradientFillPanel.words, scale: 2), commit: true)
        #expect(fill(s, id) == live && s.history.entries.count == 2, "the commit keeps what was shown")
    }

    /// A document's pattern has its preset's ID and its own colors. Neither picture stands in for the other.
    @Test func thePanelPicturesTheLayersOwnPixels() throws {
        let (s, id) = try session(.grayscale)
        let store = s.patternStore, kept = try #require(fill(s, id))
        store.add(Self.cells)
        func corner(_ image: CGImage?) throws -> NSColor { 
            let picture = try #require(image)
            return try #require(NSBitmapImageRep(cgImage: picture).colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        }
        for _ in 0..<2 {
            let preset = try corner(store.thumbnail(for: Self.cells, colors: .sRGB)), own = try corner(store.thumbnail(for: kept, colors: .sRGB))
            #expect(preset.redComponent - preset.greenComponent > 0.5)
            #expect(abs(own.redComponent - own.greenComponent) < 0.02, "the layer's red is a gray")
        }
        #expect(store.thumbnail(for: kept, colors: .sRGB) === store.thumbnail(for: kept, colors: .sRGB), "drawn once")
    }
}
