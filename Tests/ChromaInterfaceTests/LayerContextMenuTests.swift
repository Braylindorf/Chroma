import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

/// The Layers panel's context menus, built as the list builds them. Every item is enabled only when it does
/// something, says why when it isn't, and acts on the layer (or the selection) it was opened on.
@MainActor
@Suite(.serialized) struct LayerContextMenuTests {
    enum Mode: CaseIterable { case rgb8, rgb16, cmyk8, cmyk16
        var ink: CMYKFormat? { self == .cmyk8 ? .cmyk8 : self == .cmyk16 ? .cmyk16 : nil }
        var pixel: PixelFormat { self == .rgb16 ? .rgba16u : .rgba8 }
    }

    private static let size = IntSize(width: 64, height: 48)
    private let lastLayer = "A document needs at least one layer."
    private let effects = "Layer effects are unavailable for native CMYK plates."

    // MARK: Documents

    private func app() -> AppModel {
        let app = AppModel()
        app.openWindow = nil
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("layer-menu")), files: [])
        return app
    }

    private func pixels(_ name: String, _ mode: Mode, _ rect: IntRect = IntRect(x: 4, y: 4, width: 20, height: 16)) -> Layer {
        if let ink = mode.ink {
            var raster = CMYKRaster(format: ink)
            raster.fill(rect, with: .black(ink))
            return Layer(name: name, content: .inks(raster))
        }
        return .pixels(name, buffer: PixelBuffer(width: rect.width, height: rect.height, fill: .black), at: rect.origin, format: mode.pixel)
    }

    private func text(_ string: String, _ mode: Mode = .rgb8) -> Layer {
        var content = TextContent(string: string, fontSize: 18)
        content.origin = CGPoint(x: 4, y: 4)
        return Layer(name: string, content: .text(content, rendered: TextRenderer.render(content, colorSpace: Document(size: Self.size).colorSpace,
                                                                                        format: mode.pixel)))
    }

    private func session(_ mode: Mode, _ layers: [Layer], active: LayerID? = nil, in shared: AppModel? = nil) throws -> EditorSession {
        var d: Document
        if let ink = mode.ink {
            d = Document(size: Self.size, inkFormat: ink, profile: try .generic())
            d.layers = layers
        } else {
            d = Document(size: Self.size, pixelFormat: mode.pixel, layers: layers)
        }
        d.setActiveLayer(active ?? layers.last?.id)
        return EditorSession(document: d, name: "Menu", app: shared ?? app())
    }

    /// Bottom to top: Bottom, Masked, Group (Low, High), then Type, Invert and Board where the mode has them, then Top.
    private func stack(_ mode: Mode, styled: Bool = false) -> [Layer] {
        var masked = pixels("Masked", mode)
        masked.mask = LayerMask(size: Self.size, fill: 128)
        if mode == .rgb16 { masked.mask?.promoteTo16Bit() }
        var layers = [pixels("Bottom", mode), masked, Layer.group("Group", children: [pixels("Low", mode), pixels("High", mode)])]
        if mode.ink == nil {
            layers += [text("Type", mode), Layer(name: "Invert", content: .adjustment(.invert)),
                       Layer.artboard("Board", Artboard(rect: IntRect(x: 0, y: 0, width: 32, height: 32)), children: [pixels("Card", mode)])]
        }
        layers.append(pixels("Top", mode))
        if styled {
            var style = LayerStyle()
            style.dropShadow = DropShadowEffect()
            style.stroke = StrokeEffect()
            for i in layers.indices where layers[i].kind != .adjustment { layers[i].style = style }
        }
        return layers
    }

    // MARK: Menus

    private func menu(_ id: LayerID, _ s: EditorSession, rename: @escaping @MainActor () -> Void = {}) throws -> NSMenu {
        LayerMenus.layer(try #require(s.layerRows.row(id)), session: s, rename: rename)
    }

    /// What choosing the item does, whether or not the menu would let the person choose it.
    private func run(_ item: NSMenuItem) { _ = (item.target as? NSObject)?.perform(item.action, with: item) }

    private func item(_ title: String, _ id: LayerID, _ s: EditorSession) throws -> (NSMenu, NSMenuItem) {
        let m = try menu(id, s)
        return (m, try #require(m.items.first { $0.title == title }, "\(title) in \(m.items.map(\.title))"))
    }

    private func expect(_ title: String, on layer: String, in s: EditorSession, disabled reason: String?,
                        _ location: SourceLocation = #_sourceLocation) throws {
        let id = try #require(s.document.allLayers.first { $0.name == layer }?.id, sourceLocation: location)
        let (_, found) = try item(title, id, s)
        #expect(found.isEnabled == (reason == nil), "\(title) on \(layer)", sourceLocation: location)
        #expect(found.toolTip == reason, "\(title) on \(layer)", sourceLocation: location)
    }

    /// Everything a person could see change, leaving out which layers are selected.
    private func contents(_ d: Document) -> String {
        func describe(_ l: Layer) -> String {
            var parts = ["\(l.id)", l.name, "\(l.kind)", "\(l.isVisible)", "\(l.locks.rawValue)", "\(l.isClippingMask)", "\(l.opacity)"]
            if let m = l.mask { parts.append("mask \(m.identity) \(m.revision) \(m.isEnabled)") }
            if let m = l.vectorMask { parts.append("vector mask \(m.revision)") }
            if let r = l.raster { parts.append("pixels \(r.surface.tiles.values.map(\.version).sorted())") }
            if let r = l.inkRaster { parts.append("inks \(r.revision)") }
            if let s = l.style { parts.append("style \(s)") }
            parts.append("[" + (l.children ?? []).map(describe).joined(separator: ", ") + "]")
            return parts.joined(separator: " ")
        }
        return d.layers.map(describe).joined(separator: "\n") + "\nselection \(d.selection.map { $0.mask.data.hashValue } ?? 0)"
    }

    // MARK: Every item

    /// Opens the menu of every row of `layers` on a new session, then runs each item on its own session: an enabled one
    /// must change the document, open its dialog or copy; a disabled one must carry its reason and do nothing. It gives
    /// the main actor back between items, because tests running beside it wait on deadlines.
    private func checkEveryItem(_ mode: Mode, _ layers: [Layer], copied: Bool, selected: Bool,
                                menus: (EditorSession, LayerRowModel, @escaping @MainActor () -> Void) -> NSMenu?) async throws {
        let app = app()
        func start() throws -> EditorSession {
            let s = try session(mode, layers, active: layers[0].id, in: app)
            app.copiedLayerStyle = nil
            if copied {
                var style = LayerStyle()
                style.outerGlow = OuterGlowEffect()
                s.app.copiedLayerStyle = style
            }
            if selected { s.document.selection = Selection(rect: IntRect(x: 0, y: 0, width: 9, height: 9), canvas: Self.size) }
            s.commit("Start")
            return s
        }
        let ids = try start().document.allLayers.map(\.id)
        for id in ids {
            let probe = try start()
            let probeRow = try #require(probe.layerRows.row(id))
            guard let count = menus(probe, probeRow, {})?.items.count else { continue }
            for index in 0..<count {
                await Task.yield()
                let s = try start()
                let row = try #require(s.layerRows.row(id))
                var renamed = false
                let focus = (s.document.activeLayerID, s.document.selectedLayerIDs)
                guard let m = menus(s, row, { renamed = true }) else { Issue.record("no menu"); continue }
                #expect(s.document.activeLayerID == focus.0 && s.document.selectedLayerIDs == focus.1, "opening a menu selected a layer")
                let item = m.items[index]
                guard !item.isSeparatorItem else { continue }
                let label = "\(item.title) on \(row.state.name) in \(mode)"
                let before = contents(s.document)
                let steps = s.history.entries.count
                let clipboard = s.app.copiedLayerStyle
                if item.title == "Copy Layer Style", item.isEnabled { s.app.copiedLayerStyle = nil }
                s.statusMessage = nil
                run(item)
                let did = contents(s.document) != before || s.activeDialog == .layerStyle(id) || renamed
                    || (item.title == "Copy Layer Style" && s.app.copiedLayerStyle != nil && item.isEnabled)
                if item.isEnabled {
                    #expect(did, "\(label) is enabled and did nothing")
                    #expect(item.toolTip == nil, "\(label)")
                    #expect(s.statusMessage == nil, "\(label) was refused: \(s.statusMessage ?? "")")
                } else {
                    #expect(item.toolTip?.isEmpty == false, "\(label) is disabled without a reason")
                    #expect(!did && s.history.entries.count == steps, "\(label) is disabled but its command acts")
                    #expect(s.app.copiedLayerStyle == clipboard, "\(label) changed the copied style")
                }
            }
        }
    }

    @Test(arguments: Mode.allCases, [false, true])
    func everyEnabledLayerItemActsAndEveryDisabledOneSaysWhy(_ mode: Mode, _ prepared: Bool) async throws {
        try await checkEveryItem(mode, stack(mode, styled: prepared && mode.ink == nil), copied: prepared, selected: prepared) {
            LayerMenus.layer($1, session: $0, rename: $2)
        }
    }

    @Test func everyItemOfALoneOrEmptyLayerActsOrSaysWhy() async throws {
        for mode in Mode.allCases {
            var empty = mode.ink.map { Layer(name: "Empty", content: .inks(CMYKRaster(format: $0))) } ?? Layer.pixels("Empty", format: mode.pixel)
            for layers in [[empty], [Layer.group("Empty group")], [pixels("Only", mode)]] {
                try await checkEveryItem(mode, layers, copied: false, selected: false) { LayerMenus.layer($1, session: $0, rename: $2) }
            }
            // An empty layer with a shadow: in 16-bit it has an item to rasterize the style.
            guard mode.ink == nil else { continue }
            empty.style = LayerStyle()
            empty.style?.dropShadow = DropShadowEffect()
            try await checkEveryItem(mode, [empty], copied: false, selected: false) { LayerMenus.layer($1, session: $0, rename: $2) }
        }
    }

    @Test(arguments: [Mode.rgb8, .rgb16])
    func everyEffectsItemActsOrSaysWhy(_ mode: Mode) async throws {
        let layers = stack(mode, styled: true)
        try await checkEveryItem(mode, layers, copied: true, selected: false) { s, row, _ in LayerMenus.effects(row, session: s) }
        for kind in [LayerEffectKind.dropShadow, .stroke] {
            try await checkEveryItem(mode, layers, copied: false, selected: false) { s, row, _ in LayerMenus.effect(kind, row, session: s) }
        }
    }

    @Test func labSixteenBitMenusMergeAndBakeStyles() throws {
        let lower = pixels("Lower", .rgb16)
        for styled in [false, true] {
            var upper = pixels("Upper", .rgb16)
            if styled {
                upper.style = LayerStyle()
                upper.style?.dropShadow = DropShadowEffect()
            }
            for title in ["Merge Down"] + (styled ? ["Rasterize Layer"] : []) {
                let s = try session(.rgb16, [lower, upper])
                s.document.colorMode = .lab
                s.commit("Lab")
                let (menu, found) = try item(title, upper.id, s)
                #expect(found.isEnabled && found.toolTip == nil, "\(title)")
                withExtendedLifetime(menu) { run(found) }
                #expect(s.statusMessage == nil)
                if title == "Merge Down" {
                    #expect(s.document.layers.map(\.id) == [lower.id])
                } else {
                    let baked = try #require(s.document.layer(upper.id))
                    #expect(baked.kind == .pixels && baked.style == nil)
                }
                #expect(s.document.activeLayer?.raster?.surface.format == .rgba16u)
            }
        }
    }

    // MARK: Rules, by problem

    @Test func blendingOptionsNeedsAModeWithLayerEffects() throws {
        for mode in [Mode.cmyk8, .cmyk16] {
            let s = try session(mode, stack(mode))
            try expect("Blending Options…", on: "Top", in: s, disabled: effects)
            try expect("Blending Options…", on: "Group", in: s, disabled: effects)
        }
        let s = try session(.rgb8, stack(.rgb8))
        for layer in ["Top", "Group", "Board", "Type"] { try expect("Blending Options…", on: layer, in: s, disabled: nil) }
        // The dialog edits an adjustment layer's blend mode and opacity; only its effect pages are off.
        try expect("Blending Options…", on: "Invert", in: s, disabled: nil)
        try expect("Paste Layer Style", on: "Invert", in: s, disabled: "Adjustment layers can't have effects.")
        try expect("Paste Layer Style", on: "Top", in: s, disabled: "Copy a layer style first.")
        try expect("Copy Layer Style", on: "Top", in: s, disabled: "“Top” has no layer style.")
        try expect("Clear Layer Style", on: "Top", in: s, disabled: "“Top” has no layer style.")
    }

    @Test func arrangeItemsStopAtTheEndsOfTheirOwnStack() throws {
        let top = "The layer is already at the top.", bottom = "The layer is already at the bottom."
        for mode in Mode.allCases {
            let s = try session(mode, stack(mode))
            for (layer, up, down) in [("Bottom", nil, bottom), ("Masked", nil, nil), ("Group", nil, nil), ("Top", top, nil),
                                      ("Low", nil, bottom), ("High", top, nil)] as [(String, String?, String?)] {
                try expect("Bring Forward", on: layer, in: s, disabled: up)
                try expect("Send Backward", on: layer, in: s, disabled: down)
            }
            // The command refuses too, whichever control asks for it.
            let steps = s.history.entries.count
            let id = try #require(s.document.layers.last?.id)
            s.moveLayer(id, by: 1)
            #expect(s.history.entries.count == steps)
            #expect(s.statusMessage == top)
        }
    }

    @Test func mergeDownNeedsAPixelLayerBelow() throws {
        let s = try session(.rgb8, stack(.rgb8))
        try expect("Merge Down", on: "Bottom", in: s, disabled: "There's no layer below to merge into.")
        try expect("Merge Down", on: "Low", in: s, disabled: "There's no layer below to merge into.")
        try expect("Merge Down", on: "High", in: s, disabled: nil)
        try expect("Merge Down", on: "Masked", in: s, disabled: nil)
        for above in ["Type", "Invert", "Board", "Top"] {
            try expect("Merge Down", on: above, in: s, disabled: "The layer below isn't a pixel layer.")
        }
        for mode in [Mode.cmyk8, .cmyk16] {
            let inks = try session(mode, stack(mode))
            try expect("Merge Down", on: "Bottom", in: inks, disabled: "There's no layer below to merge into.")
            try expect("Merge Down", on: "Masked", in: inks, disabled: nil)
            try expect("Merge Down", on: "High", in: inks, disabled: nil)
            try expect("Merge Down", on: "Top", in: inks, disabled: "The layer below isn't a pixel layer.")
            let group = try #require(inks.document.allLayers.first { $0.name == "Group" })
            inks.setVisibility(group.id, false)
            try expect("Merge Down", on: "High", in: inks, disabled: "Show both layers to merge them.")
        }
    }

    @Test func applyLayerMaskRespectsCoverageLocks() throws {
        try expect("Apply Layer Mask", on: "Masked", in: try session(.rgb8, stack(.rgb8)), disabled: nil)
        try expect("Apply Layer Mask", on: "Masked", in: try session(.rgb16, stack(.rgb16)), disabled: nil)
        for mode in [Mode.cmyk8, .cmyk16] {
            let inks = try session(mode, stack(mode))
            try expect("Apply Layer Mask", on: "Masked", in: inks, disabled: nil)
            let masked = try #require(inks.document.layers.first { $0.name == "Masked" })
            inks.setLocks(masked.id, [.transparency])
            try expect("Apply Layer Mask", on: "Masked", in: inks,
                       disabled: "Unlock pixels and transparency to apply the layer mask.")
        }
        for locks in [LayerLocks.transparency, .pixels] {
            var layers = stack(.rgb16)
            layers[1].locks = locks
            try expect("Apply Layer Mask", on: "Masked", in: try session(.rgb16, layers),
                       disabled: "Unlock pixels and transparency to change exact 16-bit coverage.")
        }
    }

    @Test func groupLayersRefusesArtboards() throws {
        let top = "Artboards must stay at the top level."
        let s = try session(.rgb8, stack(.rgb8))
        try expect("Group Layers", on: "Board", in: s, disabled: top)
        try expect("Group Layers", on: "Card", in: s, disabled: nil)
        let board = try #require(s.document.layers.first { $0.name == "Board" }?.id)
        let other = try #require(s.document.layers.last?.id)
        s.selectLayer(board, extend: true)
        #expect(s.document.selectedLayerIDs == [board, other])
        let (_, both) = try item("Group 2 Layers", other, s)
        #expect(!both.isEnabled)
        #expect(both.toolTip == top)
    }

    // MARK: What a command acts on

    @Test(arguments: [Mode.rgb8, .cmyk8])
    func groupTakesTheClickedLayerOrTheSelectionItIsIn(_ mode: Mode) throws {
        let layers = [pixels("A", mode), pixels("B", mode), pixels("C", mode), pixels("D", mode)]
        let ids = layers.map(\.id)
        let s = try session(mode, layers, active: ids[0])
        s.selectLayer(ids[1], extend: true)
        try #require(s.document.selectedLayerIDs == [ids[0], ids[1]])
        let (alone, group) = try item("Group Layers", ids[3], s)
        withExtendedLifetime(alone) { run(group) }
        let made = try #require(s.document.layers.last)
        #expect(made.children?.map(\.id) == [ids[3]], "the clicked layer is grouped, not the selection")
        #expect(s.document.layers.dropLast().map(\.id) == Array(ids.prefix(3)))
        s.undo()

        s.selectLayer(ids[0])
        s.selectLayer(ids[2], extend: true)
        let (many, both) = try item("Group 2 Layers", ids[0], s)
        withExtendedLifetime(many) { run(both) }
        #expect(s.document.layers.count == 3)
        #expect(s.document.layers[1].children?.map(\.id) == [ids[0], ids[2]])
        #expect(s.document.activeLayerID == s.document.layers[1].id)
    }

    @Test(arguments: [Mode.rgb8, .cmyk8])
    func deleteTakesTheClickedLayerOrTheSelectionItIsIn(_ mode: Mode) throws {
        let layers = (0..<5).map { pixels("\($0)", mode) }
        let ids = layers.map(\.id)
        let s = try session(mode, layers, active: ids[0])
        s.selectLayer(ids[1], extend: true)
        s.selectLayer(ids[2], extend: true)
        let (alone, one) = try item("Delete Layer", ids[4], s)
        withExtendedLifetime(alone) { run(one) }
        #expect(s.document.layers.map(\.id) == Array(ids.prefix(4)))
        s.undo()
        s.selectLayer(ids[0])
        s.selectLayer(ids[1], extend: true)
        s.selectLayer(ids[2], extend: true)
        let (many, three) = try item("Delete 3 Layers", ids[1], s)
        #expect(s.document.selectedLayerIDs == Set(ids.prefix(3)))
        withExtendedLifetime(many) { run(three) }
        #expect(s.document.layers.map(\.id) == [ids[3], ids[4]])
        s.undo()
        #expect(s.document.layers.map(\.id) == ids)
    }

    @Test func styleItemsSayHowManyLayersTheyChange() throws {
        var layers = [pixels("A", .rgb8), pixels("B", .rgb8), Layer(name: "Invert", content: .adjustment(.invert)), pixels("D", .rgb8)]
        var shadow = LayerStyle()
        shadow.dropShadow = DropShadowEffect()
        layers[3].style = shadow
        let ids = layers.map(\.id)
        let s = try session(.rgb8, layers, active: ids[0])
        s.selectLayer(ids[1], extend: true)
        s.selectLayer(ids[2], extend: true)
        // Copying takes the clicked row's style, which isn't in the selection.
        let (copyMenu, copy) = try item("Copy Layer Style", ids[3], s)
        withExtendedLifetime(copyMenu) { run(copy) }
        #expect(s.app.copiedLayerStyle == shadow)
        s.selectLayer(ids[0])
        s.selectLayer(ids[1], extend: true)
        s.selectLayer(ids[2], extend: true)
        let (pasteMenu, paste) = try item("Paste Layer Style to 2 Layers", ids[0], s)
        withExtendedLifetime(pasteMenu) { run(paste) }
        #expect(s.document.layers.map { $0.style != nil } == [true, true, false, true], "an adjustment layer takes no effects")
        let (clearMenu, clear) = try item("Clear Layer Style from 2 Layers", ids[1], s)
        withExtendedLifetime(clearMenu) { run(clear) }
        #expect(s.document.layers.map { $0.style != nil } == [false, false, false, true])
        let (lastMenu, last) = try item("Clear Layer Style", ids[3], s)
        withExtendedLifetime(lastMenu) { run(last) }
        #expect(s.document.layers.allSatisfy { $0.style == nil })
    }

    @Test func singleLayerItemsActOnTheClickedLayerInsideASelection() throws {
        let layers = (0..<4).map { pixels("\($0)", .rgb8) }
        let ids = layers.map(\.id)
        func make() throws -> EditorSession {
            let s = try session(.rgb8, layers, active: ids[1])
            s.selectLayer(ids[2], extend: true)
            return s
        }
        for (title, order) in [("Bring Forward", [0, 2, 1, 3]), ("Send Backward", [1, 0, 2, 3]), ("Merge Down", [0, 2, 3])] {
            let s = try make()
            let (m, found) = try item(title, ids[1], s)
            withExtendedLifetime(m) { run(found) }
            #expect(s.document.layers.map(\.id) == order.map { ids[$0] }, "\(title)")
        }
        let s = try make()
        let (m, found) = try item("Duplicate Layer", ids[1], s)
        withExtendedLifetime(m) { run(found) }
        #expect(s.document.layers.map(\.name) == ["0", "1", "1 copy", "2", "3"])
    }

    // MARK: Select Pixels

    @Test(arguments: [CMYKFormat.cmyk8, .cmyk16])
    func selectingAnInkLayersPixelsLoadsItsAlpha(_ ink: CMYKFormat) throws {
        let mode: Mode = ink == .cmyk8 ? .cmyk8 : .cmyk16
        // Coverage in steps across a tile edge, on a layer moved partly off the canvas, with ink under zero alpha.
        let size = IntSize(width: 300, height: 40)
        var raster = CMYKRaster(format: ink, at: IntPoint(x: -5, y: 3))
        let painted = IntRect(x: -5, y: 3, width: 290, height: 20)
        raster.edit(painted) { p, _ in
            CMYKSample(ink: SIMD4(9, 8, 7, 6), alpha: UInt16(UInt32(ink.maximum) * UInt32((p.x + 5) % 256) / 255))
        }
        var d = Document(size: size, inkFormat: ink, profile: try .generic())
        d.layers = [pixels("Under", mode), Layer(name: "Ramp", content: .inks(raster))]
        let id = d.layers[1].id
        d.setActiveLayer(d.layers[0].id)
        let s = EditorSession(document: d, name: "Ramp", app: app())
        var expected = GrayBuffer(size: size)
        for y in painted.minY..<painted.maxY { for x in 0..<painted.maxX { expected[x, y] = UInt8((x + 5) % 256) } }

        let (m, select) = try item("Select Pixels", id, s)
        #expect(select.isEnabled)
        withExtendedLifetime(m) { run(select) }
        #expect(s.document.selection?.mask == expected)
        #expect(s.document.selection?.bounds == expected.nonZeroBounds())
        #expect(s.history.current.name == "Load Selection")
        #expect(s.document.activeLayerID == d.layers[0].id, "loading a selection leaves the layer selection alone")
        s.undo()
        #expect(s.document.selection == nil)

        // ⌘-click on the thumbnail, and Select ▸ Load Selection from Layer.
        s.selectLayerPixels(id)
        #expect(s.document.selection?.mask == expected)
        s.undo()
        s.selectLayer(id)
        s.loadSelectionFromActiveLayer()
        #expect(s.document.selection?.mask == expected)
    }

    @Test(arguments: Mode.allCases)
    func layersWithNoPixelsOnTheCanvasCannotBeLoaded(_ mode: Mode) throws {
        let empty = mode.ink.map { Layer(name: "Empty", content: .inks(CMYKRaster(format: $0))) } ?? Layer.pixels("Empty", format: mode.pixel)
        let away = pixels("Away", mode, IntRect(x: 500, y: 500, width: 8, height: 8))
        var erased = pixels("Erased", mode)
        erased.withInks { $0.edit(IntRect(size: Self.size)) { _, old in CMYKSample(ink: old.ink, alpha: 0) } }
        erased.withPixels { PixelOps.clear(&$0, canvas: Self.size, selection: nil) }
        let s = try session(mode, [pixels("Full", mode), empty, away, erased])
        let kept = Selection(rect: IntRect(x: 1, y: 1, width: 4, height: 4), canvas: Self.size)
        s.setSelection(kept, name: "Select")
        let steps = s.history.entries.count
        for layer in [empty, away, erased] {
            let reason = "The layer has no pixels to select."
            try expect("Select Pixels", on: layer.name, in: s, disabled: reason)
            s.statusMessage = nil
            s.selectLayerPixels(layer.id)
            #expect(s.statusMessage == reason)
            s.statusMessage = nil
            s.selectLayer(layer.id)
            s.loadSelectionFromActiveLayer()
            #expect(s.statusMessage == reason)
        }
        #expect(s.document.selection?.mask == kept.mask)
        #expect(s.history.entries.count == steps)
        try expect("Select Pixels", on: "Full", in: s, disabled: nil)
    }

    /// One faint pixel, on the last pixel of the canvas or just past it, at alphas either side of where coverage rounds to nothing.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f])
    func selectPixelsIsOfferedExactlyWhenItLoadsCoverage(_ format: PixelFormat) throws {
        var offered: Set<Bool> = []
        for (x, y) in [(63, 47), (64, 47), (63, 48)] {
            for alpha in [0, 0.4 / 255, 0.6 / 255, 1] as [Float] {
                var buffer = PixelBuffer(width: 300, height: 60)
                buffer.setPixel(x + 7, y + 2, SIMD4(0, 0, 0, alpha))
                let layer = Layer.pixels("Dot", buffer: buffer, at: IntPoint(x: -7, y: -2), format: format)
                let s = EditorSession(document: Document(size: Self.size, pixelFormat: format, layers: [layer]), name: "Dot", app: app())
                let loaded = SelectionOps.fromAlpha(of: try #require(layer.raster), canvas: Self.size)
                let covered = loaded.mask.data.contains { $0 != 0 }
                try expect("Select Pixels", on: "Dot", in: s, disabled: covered ? nil : "The layer has no pixels to select.")
                s.selectLayerPixels(layer.id)
                #expect(s.document.selection?.mask == (covered ? loaded.mask : nil), "\(format) \(x),\(y) alpha \(alpha)")
                offered.insert(covered)
            }
        }
        #expect(offered == [true, false])
    }

    @Test(arguments: [(CMYKFormat.cmyk8, UInt16(0), UInt8(0)), (.cmyk8, 1, 1), (.cmyk16, 128, 0), (.cmyk16, 129, 1)])
    func faintInkAlphaIsOfferedWhenItRoundsToCoverage(_ ink: CMYKFormat, _ alpha: UInt16, _ coverage: UInt8) throws {
        for (p, visible) in [(IntPoint(x: 63, y: 47), true), (IntPoint(x: 64, y: 47), false)] {
            var raster = CMYKRaster(format: ink, at: IntPoint(x: -7, y: -2))
            raster.fill(IntRect(x: p.x, y: p.y, width: 1, height: 1), with: CMYKSample(ink: SIMD4(1, 2, 3, 4), alpha: alpha))
            let layer = Layer(name: "Dot", content: .inks(raster))
            let s = try session(ink == .cmyk8 ? .cmyk8 : .cmyk16, [layer])
            let covered = visible && coverage > 0
            try expect("Select Pixels", on: "Dot", in: s, disabled: covered ? nil : "The layer has no pixels to select.")
            s.selectLayerPixels(layer.id)
            #expect(s.document.selection?.mask[63, 47] == (covered ? coverage : nil))
        }
    }

    // MARK: Dropping a file on the canvas

    @Test(arguments: Mode.allCases)
    func theCanvasOffersToTakeAFileOnlyWhenItWill(_ mode: Mode) async throws {
        _ = NSApplication.shared
        let s = try session(mode, [pixels("Only", mode)])
        let canvas = CanvasNSView(session: s)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        let png = try #require(DocumentIO.encodePNG(PixelBuffer(width: 2, height: 2, fill: .white), workingProfile: .sRGB))
        try png.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let drag = FileDrag(url)
        defer { drag.draggingPasteboard.releaseGlobally() }

        #expect(canvas.draggingEntered(drag) == .copy)
        #expect(canvas.performDragOperation(drag))
        try #require(await eventually { !s.isConvertingMode })
        #expect(s.history.current.name == "Place")
        #expect(s.document.layers.count == 2)
        if let format = mode.ink {
            let placed = try #require(s.document.activeLayer?.inkRaster)
            #expect(placed.format == format && placed.sample(at: placed.offset) == .paper(format))
        } else {
            #expect(s.document.activeLayer?.raster?.surface.format == mode.pixel)
        }

        s.isConvertingMode = true
        let history = s.history.current.id
        #expect(canvas.draggingEntered(drag) == [])
        #expect(!canvas.performDragOperation(drag))
        #expect(s.statusMessage == "Wait for the running conversion to finish.")
        #expect(s.history.current.id == history)
        s.isConvertingMode = false
    }

    // MARK: A document keeps a layer

    @Test(arguments: [Mode.rgb8, .cmyk8])
    func ungroupingTheOnlyEmptyGroupIsRefused(_ mode: Mode) throws {
        let group = Layer.group("Group")
        let s = try session(mode, [group])
        let steps = s.history.entries.count
        s.ungroup(group.id)
        #expect(s.document.layers.map(\.id) == [group.id])
        #expect(s.history.entries.count == steps)
        #expect(s.statusMessage == lastLayer)
        try expect("Ungroup Layers", on: "Group", in: s, disabled: lastLayer)
        #expect(s.availability.ungroup == lastLayer)

        // With a child, or beside another layer, nothing is in the way.
        s.newLayer()
        let child = try #require(s.document.activeLayerID)
        try #require(s.document.parentID(of: child) == group.id)
        try expect("Ungroup Layers", on: "Group", in: s, disabled: nil)
        s.ungroup(group.id)
        #expect(s.document.layers.map(\.id) == [child])
        let beside = try session(mode, [pixels("Other", mode), group])
        try expect("Ungroup Layers", on: "Group", in: beside, disabled: nil)
        beside.ungroup(group.id)
        #expect(beside.document.layers.map(\.name) == ["Other"])
    }

    @Test(arguments: [Mode.rgb8, .rgb16])
    func emptyingTheOnlyTypeLayerLeavesAnEmptyPixelLayer(_ mode: Mode) throws {
        _ = NSApplication.shared
        for others in [0, 1] {
            let type = text("Hi", mode)
            let s = try session(mode, (0..<others).map { pixels("Other \($0)", mode) } + [type], active: type.id)
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
            s.beginTextEditing(layerID: type.id)
            let editor = InlineTextEditorController(session: s, layerID: type.id, hostView: host)
            editor.selectAll()
            editor.deleteBackward()
            try #require(s.document.layer(type.id) != nil)
            let steps = s.history.entries.count
            s.endTextEditing(commit: true)
            #expect(s.textEditingLayerID == nil)
            #expect(s.document.layer(type.id) == nil)
            #expect(s.history.entries.count == steps + 1, "one step, however it ends")
            #expect(s.document.layers.count == 1)
            let left = try #require(s.document.layers.first)
            #expect(left.kind == .pixels)
            #expect(s.document.activeLayerID == left.id && s.document.selectedLayerIDs == [left.id])
            if others == 0 {
                #expect(left.name == "Layer 1")
                #expect(left.raster?.contentBounds() == nil)
                #expect(left.raster?.surface.format == mode.pixel)
            } else {
                #expect(left.name == "Other 0")
            }
            #expect(s.committedDocument.layers.map(\.id) == [left.id])
            s.undo()
            guard case .text(let back, _)? = s.document.layer(type.id)?.content else { Issue.record("undo brings the text back"); continue }
            #expect(back.string == "Hi")
        }
    }
}

/// One file dragged over a view.
private final class FileDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    @MainActor init(_ url: URL) {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
        draggingPasteboard = pasteboard
    }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { NSPoint(x: 10, y: 10) }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation { get { .none } set {} }
    var animatesToDestination: Bool { get { false } set {} }
    var numberOfValidItemsForDrop: Int { get { 1 } set {} }
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

extension LayerContextMenuTests {
    @Test(arguments: [Mode.cmyk8, .cmyk16])
    func clippingUsesTheSameContextMenuReasons(mode: Mode) throws {
        let base = pixels("Base", mode)
        var upper = pixels("Upper", mode)
        upper.locks = [.pixels]
        let s = try session(mode, [base, upper])
        try expect("Create Clipping Mask", on: "Base", in: s, disabled: "There's no layer below to clip to.")
        let (menu, create) = try item("Create Clipping Mask", upper.id, s)
        #expect(create.isEnabled)
        withExtendedLifetime(menu) { run(create) }
        #expect(s.document.layer(upper.id)?.isClippingMask == true)
        let (updated, release) = try item("Release Clipping Mask", upper.id, s)
        #expect(release.isEnabled)
        withExtendedLifetime(updated) { run(release) }
        #expect(s.document.layer(upper.id)?.isClippingMask == false)
    }
}
