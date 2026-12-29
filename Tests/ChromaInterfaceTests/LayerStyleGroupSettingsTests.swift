import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaUI
import Metal
import SwiftUI
import simd
import Testing

/// Blend Clipped Layers as Group and Blend Interior Effects as Group in Layer Style's Blending Options.
@MainActor @Suite(.serialized) struct LayerStyleGroupSettingsTests {
    private static let names = ["Blend Clipped Layers as Group", "Blend Interior Effects as Group"]
    private static let size = IntSize(width: 600, height: 560)
    /// The base ends inside the canvas and crosses the edges of tiles and display chunks. The clipped layer covers the canvas.
    private static let baseRect = IntRect(x: 200, y: 210, width: 340, height: 330)

    enum Setting: CaseIterable, Sendable {
        case clippedLayers, interiorEffects

        @MainActor var layer: WritableKeyPath<Layer, Bool> { self == .clippedLayers ? \.blendsClippedLayersAsGroup : \.blendsInteriorEffectsAsGroup }
        @MainActor var dialog: ReferenceWritableKeyPath<LayerStyleEditor, Bool> {
            self == .clippedLayers ? \.blending.blendsClippedLayersAsGroup : \.blending.blendsInteriorEffectsAsGroup
        }
        var usual: Bool { self == .clippedLayers }
    }

    private static func fill(_ name: String, _ color: RGBA, _ rect: IntRect, _ format: PixelFormat) -> Layer {
        .pixels(name, buffer: PixelBuffer(width: rect.width, height: rect.height, fill: color), at: rect.origin, format: format)
    }

    /// A half-filled Multiply base with an overlay in Screen and a clipped layer, so that all four combinations look different.
    private static func document(_ format: PixelFormat = .rgba8, nested: Bool = false, size: IntSize = size, base rect: IntRect = baseRect,
                                 change: (inout Layer) -> Void = { _ in }) -> (document: ChromaCore.Document, base: LayerID, clip: LayerID) {
        let canvas = IntRect(size: size)
        var base = fill("Base", RGBA(r: 0.3, g: 0.55, b: 0.9), rect, format), clip = fill("Clip", RGBA(r: 0.2, g: 0.9, b: 0.6), canvas, format)
        (base.blendMode, base.fillOpacity) = (.multiply, 0.5)
        var overlay = ColorOverlayEffect()
        (overlay.color, overlay.opacity, overlay.blendMode) = (RGBA(r: 1, g: 0.2, b: 0.4), 0.6, .screen)
        base.style = LayerStyle()
        base.style?.colorOverlay = overlay
        (clip.isClippingMask, clip.opacity) = (true, 0.7)
        change(&base)
        let run = [base, clip], ground = fill("Ground", RGBA(r: 0.8, g: 0.6, b: 0.4), canvas, format)
        var document = Document(size: size, pixelFormat: format, layers: [ground] + (nested ? [.group("Group", children: run)] : run))
        document.setActiveLayer(base.id)
        return (document, base.id, clip.id)
    }

    private func session(_ document: ChromaCore.Document) -> EditorSession {
        let defaults = TestDefaults.make("layer-style-groups"), app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        return EditorSession(document: document, name: "Groups", app: app, viewDefaults: defaults)
    }

    private func open(_ session: EditorSession, _ id: LayerID) -> LayerStyleEditor {
        let editor = LayerStyleEditor(session: session, layerID: id, route: nil, defaults: LayerStyleDefaults(store: TestDefaults.make("layer-style-groups-effects")))
        editor.start()
        return editor
    }

    private func settings(_ layer: Layer?) -> [Bool] { layer.map { [$0.blendsClippedLayersAsGroup, $0.blendsInteriorEffectsAsGroup] } ?? [] }

    private func color(_ document: ChromaCore.Document, _ point: IntPoint = IntPoint(x: 4, y: 4)) -> SIMD4<Float> { Compositor().flatten(document).pixel(point.x, point.y) }

    private static func small(_ format: PixelFormat = .rgba8, change: (inout Layer) -> Void = { _ in }) -> (document: ChromaCore.Document, base: LayerID, clip: LayerID) {
        let size = IntSize(width: 8, height: 8)
        return document(format, size: size, base: IntRect(size: size), change: change)
    }

    // MARK: The dialog's edit

    @Test(arguments: Setting.allCases) func changesAreLiveAndOKIsOneStep(_ setting: Setting) throws {
        for usual in [true, false] {
            let start = usual ? setting.usual : !setting.usual
            let (document, id, _) = Self.small { $0[keyPath: setting.layer] = start }, s = session(document), before = color(document)
            func value() -> Bool? { s.document.layer(id)?[keyPath: setting.layer] }

            let cancelled = open(s, id)
            #expect(cancelled[keyPath: setting.dialog] == start, "the box shows the layer's own value")
            cancelled[keyPath: setting.dialog] = !start
            #expect(value() == !start && s.history.entries.count == 1)
            #expect(simd_distance(color(s.document), before) > 0.02, "the picture changes at once")
            cancelled.preview = false
            #expect(value() == start && color(s.document) == before)
            cancelled.preview = true
            #expect(value() == !start)
            cancelled.cancel()
            #expect(value() == start && s.history.entries.count == 1 && color(s.document) == before)
            cancelled[keyPath: setting.dialog] = !start
            #expect(value() == start, "a control that reports late changes nothing")

            let unchanged = open(s, id)
            unchanged[keyPath: setting.dialog] = !start
            unchanged[keyPath: setting.dialog] = start
            unchanged.commit()
            #expect(s.history.entries.count == 1 && value() == start)

            let kept = open(s, id)
            kept[keyPath: setting.dialog] = !start
            kept.preview = false
            kept.commit()
            #expect(s.history.entries.map(\.name) == ["Open", "Layer Style"] && s.committedDocument.layer(id)?[keyPath: setting.layer] == !start)
            let after = color(s.document)
            s.undo()
            #expect(value() == start && color(s.document) == before)
            s.redo()
            #expect(value() == !start && color(s.document) == after)
            #expect(settings(s.document.layer(id)).count { $0 } == (setting == .clippedLayers ? [!start, false] : [true, !start]).count { $0 }, "only its own setting changed")
        }
    }

    /// Only a value that is still as the dialog left it goes back, and it goes back to the last commit.
    @Test(arguments: Setting.allCases) func cancelLeavesNewerValuesAlone(_ setting: Setting) throws {
        let (document, id, _) = Self.small(), changed = !setting.usual
        func value(_ s: EditorSession) -> Bool? { s.document.layer(id)?[keyPath: setting.layer] }

        let live = session(document), first = open(live, id)
        first.blending.opacity = 50
        live.document.updateLayer(id) { $0[keyPath: setting.layer] = changed }
        first.cancel()
        #expect(value(live) == changed && live.document.layer(id)?.opacity == 1)

        let committed = session(document), second = open(committed, id)
        second[keyPath: setting.dialog] = changed
        committed.perform("Rename Layer") { $0.updateLayer(id) { $0.name = "Renamed" } }
        second[keyPath: setting.dialog] = !changed
        second.cancel()
        #expect(value(committed) == changed && committed.history.entries.count == 2, "back to the commit, not to how the dialog opened")
    }

    // MARK: Where they are unavailable

    @Test(arguments: [ColorScheme.light, .dark]) func theBoxesHaveNamesHelpAndReasons(_ scheme: ColorScheme) throws {
        func boxes(_ s: EditorSession, _ id: LayerID, _ body: (HostedPanel, [HostedPanel.Element]) throws -> Void) throws {
            let panel = HostedPanel(BlendingOptionsEditor(editor: open(s, id)).environment(s).environment(s.app).environment(\.colorScheme, scheme),
                                    size: CGSize(width: 500, height: 400), hasKeyboard: true)
            defer { panel.close() }
            func found() -> [HostedPanel.Element] { Self.names.compactMap { name in panel.elements.first { $0.label == name } } }
            try #require(panel.wait { found().count == 2 })
            try body(panel, found())
        }
        // Neither clipped layers nor interior effects are needed: both can come later.
        let plain = Self.fill("Plain", .black, IntRect(x: 0, y: 0, width: 8, height: 8), .rgba8), size = IntSize(width: 8, height: 8)
        var passThrough = Layer.group("Pass Through", children: [plain])
        passThrough.blendMode = .passThrough
        let board = Layer.artboard("Board", Artboard(rect: IntRect(size: size), background: .color(.white)), children: [plain])
        for layer in [plain, .group("Group", children: [plain]), passThrough, board] {
            let s = session(Document(size: size, layers: [layer]))
            try boxes(s, layer.id) { panel, boxes in
                let areOn = boxes.map { $0.isChecked ?? ($0.value == "On") }, areEnabled = boxes.allSatisfy(\.isEnabled), help = boxes.map(\.help)
                #expect(areEnabled && areOn == [true, false], "\(layer.name)")
                #expect(help[0].contains("layers clipped to it") && help[1].contains("overlays, Satin and Inner Glow"), "\(help)")
                for box in boxes {
                    _ = (box.node as AnyObject).accessibilityPerformPress?()
                    panel.settle()
                }
                #expect(panel.wait { settings(s.document.layer(layer.id)) == [false, true] }, "\(layer.name): pressing them changes the layer")
            }
        }

        let adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        let ink = Document(size: size, inkFormat: .cmyk8, profile: try .generic()), inkLayer = try #require(ink.layers.first?.id)
        let inkReason = try #require(session(ink).availability.layerStyleDialog)
        for (document, id, reasons) in [
            (Document(size: size, layers: [plain, adjustment]), adjustment.id, ["Layers can't be clipped to an adjustment layer.", "Adjustment layers can't have effects."]),
            (ink, inkLayer, [inkReason, inkReason])
        ] {
            let s = session(document)
            try boxes(s, id) { _, boxes in
                for (box, reason) in zip(boxes, reasons) {
                    let isEnabled = box.isEnabled, help = box.help
                    #expect(!isEnabled && help.contains(reason), "\(box.label): \(help)")
                }
            }
            // The edit and the session refuse them too.
            let editor = open(s, id)
            for setting in Setting.allCases { editor[keyPath: setting.dialog] = !setting.usual }
            if document.colorMode == .cmyk { editor.blending.mode = .multiply }
            #expect(settings(s.document.layer(id)) == [true, false])
            if document.colorMode == .cmyk { #expect(s.document.layer(id)?.blendMode == .normal) }
            editor.cancel()
            s.setLayerBlendingLive(id, blendMode: document.colorMode == .cmyk ? .multiply : .normal, opacity: 1, fillOpacity: 1,
                                   blendsClippedLayersAsGroup: false, blendsInteriorEffectsAsGroup: true,
                                   layerMaskHidesEffects: nil, vectorMaskHidesEffects: nil)
            #expect(settings(s.document.layer(id)) == [true, false] && s.history.entries.count == 1)
            if document.colorMode == .cmyk { #expect(s.document.layer(id)?.blendMode == .normal) }
        }
    }

    /// The real dialog has room for every control of Blending Options: nothing is cut off, covered or needs scrolling.
    @Test func blendingOptionsFitTheDialog() throws {
        let (document, id, _) = Self.small(), s = session(document)
        s.openLayerStyle(id)
        let panel = HostedPanel(DialogHost(request: .layerStyle(id)).environment(s).environment(s.app), size: CGSize(width: 760, height: 660))
        defer { panel.close() }
        let names = ["Blend mode"] + Self.names + ["Layer Mask Hides Effects", "Vector Mask Hides Effects"]
        func frame(_ name: String) -> NSRect? { panel.elements.first { $0.label == name }?.frame }
        try #require(panel.wait { names.allSatisfy { frame($0) != nil } && panel.button("Cancel") != nil })
        let frames = names.compactMap(frame), cancel = try #require(panel.button("Cancel")).frame, window = panel.window.frame
        for (name, frame) in zip(names, frames) {
            #expect(window.contains(frame) && frame.minY > cancel.maxY && frame.width > 40, "\(name): \(frame)")
        }
        for (upper, lower) in zip(frames, frames.dropFirst()) { #expect(upper.minY >= lower.maxY - 0.5) }
    }

    // MARK: Drawing

    /// The display keeps what it can between frames. After each live change it shows what a new display draws, also around the base,
    /// where the clipped layer has pixels and nothing may change.
    @Test(arguments: ["legacy", "metal4"], [false, true]) func aLiveChangeEqualsAFreshDrawing(_ backend: String, _ nested: Bool) throws {
        if backend == "metal4", MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) != true { return }
        let context = try MetalContext(frameBackend: backend)
        for factor in [1, 2] {
            let (document, id, clip) = Self.document(nested: nested), s = session(document), display = Compositor(context: context)
            let target = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: factor))
            var shown: PixelBuffer?, frames = 0, failure: (any Error)?
            s.onInvalidate = { dirty in
                do {
                    shown = try Self.read(try display.renderForDisplay(s.document, dirty: dirty, target: target), context)
                    frames += 1
                } catch { failure = error }
            }
            s.invalidate(nil)
            func check(_ note: String) throws -> PixelBuffer {
                if let failure { throw failure }
                let live = try #require(shown), fresh = try Self.read(try Compositor(context: context).renderForDisplay(s.document, dirty: nil, target: target), context)
                var worst: Float = 0
                for y in 0..<live.height { for x in 0..<live.width { worst = max(worst, simd_reduce_max(simd_abs(live.pixel(x, y) - fresh.pixel(x, y)))) } }
                #expect(live.size == fresh.size && worst < 0.5 / 255, "\(note), 1/\(factor): off by \(worst)")
                return live
            }
            let inside = (x: 370 / factor, y: 370 / factor), outside = [(4, 4), (190, 300), (590, 550)].map { (x: $0.0 / factor, y: $0.1 / factor) }
            let start = try check("opened"), editor = open(s, id)
            var seen = [start.pixel(inside.x, inside.y)]
            for (clipped, interior) in [(false, false), (false, true), (true, true)] {
                let last = frames
                (editor.blending.blendsClippedLayersAsGroup, editor.blending.blendsInteriorEffectsAsGroup) = (clipped, interior)
                #expect(frames > last)
                let live = try check("\(clipped), \(interior)"), color = live.pixel(inside.x, inside.y)
                #expect(!seen.contains { simd_distance($0, color) < 0.02 }, "\(clipped), \(interior) changes nothing")
                seen.append(color)
                for point in outside { #expect(live.pixel(point.x, point.y) == start.pixel(point.x, point.y)) }
                // A small edit of the clipped layer across the base's edge, as a dab makes it.
                let dab = IntRect(x: 190, y: 250 + 20 * seen.count, width: 40, height: 12)
                s.document.updateLayer(clip) {
                    $0.withPixels { $0.write(PixelBuffer(width: dab.width, height: dab.height, fill: .white), atDocument: dab.origin) }
                }
                s.invalidate(dab)
                _ = try check("a dab after \(clipped), \(interior)")
            }
            editor.preview = false
            #expect(simd_distance(try check("Preview off").pixel(inside.x, inside.y), seen[0]) < 0.01)
            editor.preview = true
            #expect(simd_distance(try check("Preview on").pixel(inside.x, inside.y), seen[3]) < 0.01)
            editor.cancel()
            #expect(simd_distance(try check("Cancel").pixel(inside.x, inside.y), seen[0]) < 0.01)
        }
    }

    private static func read(_ texture: any MTLTexture, _ context: MetalContext) throws -> PixelBuffer {
        let copy = try context.makeTexture(width: texture.width, height: texture.height, format: .rgba16Float)
        let command = try context.makeFrameCommand(label: "Read group settings")
        try ViewportComposite.copy(IntRect(x: 0, y: 0, width: copy.width, height: copy.height), from: CompositePlane(texture: texture, origin: .zero),
                                   to: CompositePlane(texture: copy, origin: .zero), command: command)
        try command.complete()
        return context.readback(copy)
    }

    // MARK: Files

    /// Values set in the dialog are saved. A file that has them opens the dialog with them, and OK keeps the one left alone.
    @Test(arguments: ["chroma", "psd", "psb"], [PixelFormat.rgba8, .rgba16u, .rgba32f]) func theDialogAndFilesAgree(_ type: String, _ format: PixelFormat) throws {
        func reopen(_ document: ChromaCore.Document) throws -> ChromaCore.Document {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("group-settings-\(UUID().uuidString).\(type)")
            defer { try? FileManager.default.removeItem(at: url) }
            if type == "chroma" { try DocumentIO.writeNative(document, to: url) }
            else { try DocumentIO.writePSD(document, flattened: Compositor().flatten(document), to: url) }
            return try DocumentIO.read(from: url)
        }
        func base(_ document: ChromaCore.Document) throws -> Layer { try #require(document.allLayers.first { $0.name == "Base" }) }

        let (document, id, _) = Self.small(format), s = session(document), editor = open(s, id)
        (editor.blending.blendsClippedLayersAsGroup, editor.blending.blendsInteriorEffectsAsGroup) = (false, true)
        editor.commit()
        let opened = try reopen(s.document)
        #expect(try settings(base(opened)) == [false, true])
        #expect(simd_reduce_max(simd_abs(color(opened) - color(s.document))) < 1.5 / 255)

        let next = session(opened), layer = try base(opened).id, second = open(next, layer)
        #expect(!second.blending.blendsClippedLayersAsGroup && second.blending.blendsInteriorEffectsAsGroup && second.reasons.clippedLayers == nil)
        second.commit()
        #expect(next.history.entries.count == 1, "OK without a change records nothing")
        let third = open(next, layer)
        third.blending.blendsInteriorEffectsAsGroup = false
        third.commit()
        #expect(try settings(base(next.document)) == [false, false])
        #expect(try settings(base(reopen(next.document))) == [false, false])
    }

    // MARK: Other commands

    /// Copy, Paste, Clear and a dragged style take only the effects along, as for the two mask options. Duplicate keeps everything.
    @Test func onlyDuplicateTakesTheSettingsAlong() throws {
        func options(_ layer: Layer?) -> [Bool] { settings(layer) + (layer.map { [$0.layerMaskHidesEffects, $0.vectorMaskHidesEffects] } ?? []) }
        let (document, id, clip) = Self.small {
            ($0.blendsClippedLayersAsGroup, $0.blendsInteriorEffectsAsGroup, $0.layerMaskHidesEffects, $0.vectorMaskHidesEffects) = (false, true, true, true)
        }
        let s = session(document), usual = [true, false, false, false], changed = [false, true, true, true]
        s.copyLayerStyle(from: id)
        s.pasteLayerStyle(to: [clip])
        #expect(s.document.layer(clip)?.style != nil && options(s.document.layer(clip)) == usual)
        s.clearLayerStyle(from: [id])
        #expect(s.document.layer(id)?.style == nil && options(s.document.layer(id)) == changed)
        s.undo()
        for copy in [true, false] {
            s.transferLayerStyle(from: id, to: clip, copy: copy)
            #expect(options(s.document.layer(clip)) == usual && options(s.document.layer(id)) == changed, "copy \(copy)")
            s.undo()
        }
        s.duplicateLayer(id)
        #expect(s.document.activeLayerID != id && options(s.document.activeLayer) == changed)
    }

    /// The reason names the box, and turning it on allows the merge.
    @Test func mergeDownSaysWhichBoxAllowsIt() throws {
        let (document, id, clip) = Self.small(), s = session(document)
        s.document.setActiveLayer(clip)
        #expect(s.availability.mergeDown == nil)
        let off = open(s, id)
        off.blending.blendsClippedLayersAsGroup = false
        off.commit()
        let reason = try #require(s.availability.mergeDown)
        #expect(reason.contains("turn on \(Self.names[0]) in Blending Options for “Base”"), "\(reason)")
        #expect(s.menuFacts.reasons.contains(reason), "the menu follows the setting")
        let on = open(s, id)
        on.blending.blendsClippedLayersAsGroup = true
        on.commit()
        #expect(s.availability.mergeDown == nil && !s.menuFacts.reasons.contains(reason))
        s.mergeDown(clip)
        #expect(s.document.layer(clip) == nil && s.history.current.name == "Merge Down")
    }

    /// Doing what the reason says, layer by layer, allows the merge, however many bases need it and wherever they are.
    @Test(arguments: 1...3, [false, true]) func mergeDownCountsEveryBaseThatNeedsTheBox(_ count: Int, _ nested: Bool) throws {
        let rect = IntRect(x: 0, y: 0, width: 8, height: 8)
        func layer(_ name: String, clipped: Bool = false) -> Layer {
            var layer = Self.fill(name, .white, rect, .rgba8)
            layer.isClippingMask = clipped
            return layer
        }
        // Two layers clipped to one base count once. A base with the setting on doesn't count, nor does a hidden one.
        func run(_ name: String) -> [Layer] {
            var base = layer(name)
            (base.blendMode, base.blendsClippedLayersAsGroup) = (.multiply, false)
            return [base, layer("Clip", clipped: true), layer("Clip", clipped: true)]
        }
        let names = Array(["A", "B", "C"].prefix(count))
        var grouped = run("Grouped"), hidden = run("Hidden")
        (grouped[0].blendsClippedLayersAsGroup, hidden[0].isVisible) = (true, false)
        var children = grouped + hidden
        for name in names { children += nested ? [.group("Inner \(name)", children: [.group("Innermost", children: run(name))])] : run(name) }
        let group = Layer.group("Group", children: children), s = session(Document(size: rect.size, layers: [layer("Ground"), layer("Target"), group]))

        var left = Set(names)
        while !left.isEmpty {
            let reason = try #require(s.availability.mergeDown(for: group.id)), tail = "in Blending Options for "
            let ending = left.count == 1 ? "”." : left.count == 2 ? "” and 1 other layer being merged." : "” and 2 other layers being merged."
            let name = try #require(left.first { reason.hasSuffix("turn on \(Self.names[0]) \(tail)“\($0)\(ending)") }, "\(left): \(reason)")
            s.mergeDown(group.id)
            #expect(s.document.layer(group.id) != nil && s.statusMessage == reason)
            let editor = open(s, try #require(s.document.allLayers.first { $0.name == name }).id)
            editor.blending.blendsClippedLayersAsGroup = true
            editor.commit()
            left.remove(name)
        }
        #expect(s.availability.mergeDown(for: group.id) == nil)
        s.mergeDown(group.id)
        #expect(s.document.layer(group.id) == nil && s.history.current.name == "Merge Down")
    }

    /// The reason asks for as few layers as possible, compared with trying every choice. Turning on the base below can take the
    /// other layers clipped to it out of the merge, with the bases in them.
    @Test func mergeDownAsksForNoMoreThanNeeded() throws {
        let rect = IntRect(x: 0, y: 0, width: 8, height: 8), s = session(Document(size: rect.size, layers: []))
        func reason(_ document: ChromaCore.Document, _ id: LayerID) -> String? { EditorSession.Availability(doc: document, session: s).mergeDown(for: id) }
        func group(_ ids: some Sequence<LayerID>, in document: ChromaCore.Document) -> ChromaCore.Document {
            var document = document
            for id in ids { document.updateLayer(id) { $0.blendsClippedLayersAsGroup = true } }
            return document
        }
        func base(_ name: String, separate: Bool = true) -> Layer {
            var layer = Self.fill(name, .white, rect, .rgba8)
            (layer.blendMode, layer.blendsClippedLayersAsGroup) = (.multiply, !separate)
            return layer
        }
        func clipped(_ layer: Layer) -> Layer {
            var layer = layer
            layer.isClippingMask = true
            return layer
        }
        func inside(_ name: String, _ base: Layer) -> Layer { .group(name, children: [base, clipped(Self.fill("Clip", .white, rect, .rgba8))]) }
        let endings = ["”.": 1, "” and 1 other layer being merged.": 2, "” and 2 other layers being merged.": 3, "” and 3 other layers being merged.": 4]

        var smaller = 0, refused = 0
        for flags in 0..<64 {
            func on(_ bit: Int) -> Bool { flags & (1 << bit) != 0 }
            var a = base("A", separate: !on(0))
            if on(1) { a.opacity = 0 }
            let b = base("B", separate: !on(2)), c = base("C"), d = base("D")
            // The merged layer is a clipped layer or a clipped group, right above the base or one higher.
            let first = clipped(on(3) ? inside("First", d) : Self.fill("First", .white, rect, .rgba8))
            var second = inside("Second", b)
            if !on(4) { second = clipped(second) }
            let above = on(5) ? [clipped(inside("Third", c))] : []
            let start = Document(size: rect.size, layers: [Self.fill("Ground", .white, rect, .rgba8), a, first, second] + above)
            for target in [first.id, second.id] {
                let bases = [a, b, c, d]
                let least = (0..<16).filter { choice in
                    reason(group(bases.indices.filter { choice & (1 << $0) != 0 }.map { bases[$0].id }, in: start), target) == nil
                }.map(\.nonzeroBitCount).min()
                // A layer below without pixels to merge into is another reason.
                guard let least, var text = reason(start, target) else { continue }
                refused += 1
                if start.basesLosingTheirBackdrop(ifMerging: EditorSession.mergeDownPlan(in: start.layers, index: target == first.id ? 2 : 3).range,
                                                  besides: target).count > least { smaller += 1 }
                var document = start
                for left in (1...max(least, 1)).reversed() {
                    let ending = try #require(endings.first { text.hasSuffix($0.key) && $0.value == left }, "\(flags): \(text)").key
                    let named = try #require(bases.first { text.hasSuffix("for “\($0.name)\(ending)") }, "\(flags): \(text)")
                    document = group([named.id], in: document)
                    guard left > 1 else { break }
                    text = try #require(reason(document, target), "\(flags)")
                }
                #expect(reason(document, target) == nil, "\(flags)")
            }
        }
        #expect(refused > 20 && smaller > 4, "\(refused) \(smaller)")
    }

    // MARK: Values the document refuses

    /// Whether everything the dialog can write is the same, exactly.
    private func same(_ a: ChromaCore.Document, _ b: ChromaCore.Document, _ id: LayerID) -> Bool {
        guard let x = a.layer(id), let y = b.layer(id) else { return false }
        return a.globalLight == b.globalLight && x.style == y.style && settings(x) == settings(y)
            && (x.blendMode, x.opacity, x.fillOpacity) == (y.blendMode, y.opacity, y.fillOpacity)
            && (x.layerMaskHidesEffects, x.vectorMaskHidesEffects) == (y.layerMaskHidesEffects, y.vectorMaskHidesEffects)
    }

    /// Files can bring in an adjustment layer with a style. The dialog leaves it alone, so OK changes nothing that no step records.
    @Test(arguments: [false, true]) func okLeavesTheStyleOfAnAdjustmentLayer(_ real: Bool) throws {
        var adjustment = Layer(name: "Invert", content: .adjustment(.invert)), style = LayerStyle()
        if real { style.dropShadow = DropShadowEffect() }
        adjustment.style = style
        let id = adjustment.id, edits: [(LayerStyleEditor) -> Void] = [
            { _ in },
            { $0.effect(\.dropShadow, DropShadowEffect()).wrappedValue.distance = 30 },
            { $0.resetToDefault(.stroke) },
            { $0.style = LayerStyle() },
        ]
        for edit in edits {
            let s = session(Document(size: IntSize(width: 8, height: 8), layers: [adjustment])), start = s.document
            for cancels in [true, false] {
                let editor = open(s, id)
                edit(editor)
                #expect(same(s.document, start, id) && !editor.hasChanges)
                editor.preview = false
                #expect(same(s.document, start, id))
                if cancels { editor.cancel() } else { editor.commit() }
                #expect(same(s.document, start, id) && same(s.committedDocument, start, id) && s.history.entries.count == 1)
            }
            // What the layer does take is recorded without the style.
            let editor = open(s, id)
            edit(editor)
            editor.blending.opacity = 40
            editor.commit()
            #expect(s.document.layer(id)?.opacity == 0.4 && s.document.layer(id)?.style == style)
            #expect(same(s.document, s.committedDocument, id) && s.history.entries.count == 2)
        }
    }

    /// The reasons belong to the dialog's own layer, wherever it goes and whatever takes its place.
    @Test func theReasonsFollowTheLayerWhenItMoves() throws {
        let (document, id, _) = Self.small { $0.mask = LayerMask(size: IntSize(width: 8, height: 8)) }, s = session(document), editor = open(s, id)
        let invert = Layer(name: "Invert", content: .adjustment(.invert)), index = try #require(document.siblings(of: id)?.index)
        #expect(editor.reasons.effects == nil && editor.reasons.layerMask == nil)
        s.perform("New Layer") { $0.layers.insert(invert, at: index) }
        #expect(editor.reasons.effects == nil && editor.reasons.layerMask == nil)
        s.perform("Group") { $0.layers = [invert, .group("Outer", children: [.group("Inner", children: $0.layers.filter { $0.id != invert.id })])] }
        #expect(editor.reasons.effects == nil && editor.reasons.layerMask == nil)
        editor.blending.opacity = 30
        editor.commit()
        #expect(s.committedDocument.layer(id)?.opacity == 0.3 && s.committedDocument.layer(invert.id)?.opacity == 1)
        s.perform("Delete Layer") { $0.layers = [invert] }
        #expect(editor.reasons.layerIsGone && editor.reasons.effects == "That layer no longer exists.")
    }

    /// The dialog's percentages can't hold every opacity a file can have.
    @Test func okWithoutAnEditKeepsTheExactOpacities() throws {
        for value in 0...255 {
            let exact = Float(value) / 255
            let (document, id, _) = Self.small { ($0.opacity, $0.fillOpacity) = (exact, 1 - exact) }, s = session(document)
            open(s, id).commit()
            #expect(same(s.document, s.committedDocument, id) && s.document.layer(id)?.opacity == exact && s.history.entries.count == 1, "\(value)")
        }
    }

    // MARK: Fill on groups and adjustment layers

    enum Holder: CaseIterable, Sendable { case group, passThrough, artboard, adjustment }

    /// The compositor draws Fill on them, so the dialog and its live edits change it too.
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f], Holder.allCases)
    func fillChangesGroupsAndAdjustments(_ format: PixelFormat, _ holder: Holder) throws {
        for mode in format == .rgba32f ? [ColorMode.rgb] : [.rgb, .grayscale, .lab] {
            let size = IntSize(width: 8, height: 8), rect = IntRect(size: size)
            let child = Self.fill("Child", RGBA(r: 0.1, g: 0.1, b: 0.1), rect, format)
            var layer: Layer = switch holder {
            case .group, .passThrough: .group("Holder", children: [child])
            case .artboard: .artboard("Holder", Artboard(rect: rect, background: .transparent), children: [child])
            case .adjustment: Layer(name: "Holder", content: .adjustment(.invert))
            }
            if holder != .artboard, holder != .adjustment { layer.blendMode = holder == .passThrough ? .passThrough : .normal }
            var document = Document(size: size, pixelFormat: format,
                                    layers: [Self.fill("Ground", RGBA(r: 0.8, g: 0.8, b: 0.8), rect, format), layer])
            document.colorMode = mode
            let s = session(document), id = layer.id, before = color(s.document)

            let editor = open(s, id)
            let panel = HostedPanel(BlendingOptionsEditor(editor: editor).environment(s).environment(s.app), size: CGSize(width: 500, height: 400))
            #expect(panel.wait { panel.slider("Fill opacity") != nil })
            #expect(panel.slider("Fill opacity")?.isEnabled == true, "\(mode)")
            panel.close()

            editor.blending.fill = 25
            #expect(s.document.layer(id)?.fillOpacity == 0.25 && s.history.entries.count == 1)
            let after = color(s.document)
            #expect(simd_distance(after, before) > 0.1, "\(mode): the picture changes at once")
            editor.commit()
            #expect(s.history.entries.map(\.name) == ["Open", "Layer Style"] && color(s.document) == after)
            s.undo()
            #expect(s.document.layer(id)?.fillOpacity == 1 && color(s.document) == before)
            s.redo()
            #expect(s.document.layer(id)?.fillOpacity == 0.25 && color(s.document) == after)
        }
    }

    // MARK: Values changed elsewhere while the dialog is open

    /// The layer's values that another command can change, in the order `outside` changes them.
    private func outside(_ s: EditorSession, _ id: LayerID) {
        s.perform("Outside") { d in
            if d.colorMode != .cmyk {
                d.globalLight.angle = 12
                d.updateLayer(id) { layer in
                    var style = LayerStyle()
                    style.dropShadow = DropShadowEffect()
                    (layer.style, layer.blendMode) = (style, .screen)
                    (layer.blendsClippedLayersAsGroup, layer.blendsInteriorEffectsAsGroup, layer.layerMaskHidesEffects) = (false, true, true)
                }
            }
            d.updateLayer(id) { ($0.opacity, $0.fillOpacity) = (0.7, 0.3) }
        }
    }

    private func masked(_ mode: ColorMode) throws -> (session: EditorSession, id: LayerID) {
        var document: ChromaCore.Document
        if mode == .cmyk {
            document = Document(size: IntSize(width: 8, height: 8), inkFormat: .cmyk8, profile: try .generic())
        } else {
            document = Self.small().document
            document.colorMode = mode
        }
        let id = try #require(document.activeLayerID)
        document.updateLayer(id) { $0.mask = LayerMask(size: IntSize(width: 8, height: 8)) }
        return (session(document), id)
    }

    /// OK writes what was changed in the dialog. What a command or a finished conversion changed meanwhile stays.
    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .cmyk]) func okLeavesChangesMadeElsewhereAlone(_ mode: ColorMode) throws {
        // Nothing changed in the dialog, or changed and changed back, before and after the other change.
        let edits: [(LayerStyleEditor) -> Void] = [
            { _ in },
            { editor in
                let opacity = editor.blending.opacity
                editor.blending.opacity = 20
                editor.blending.opacity = opacity
            },
            { editor in
                editor.preview = false
                editor.preview = true
            },
        ]
        for before in edits {
            for after in edits {
                let (s, id) = try masked(mode), editor = open(s, id)
                before(editor)
                outside(s, id)
                let changed = s.document
                after(editor)
                #expect(same(s.document, changed, id))
                editor.commit()
                #expect(same(s.document, changed, id) && same(s.committedDocument, changed, id))
                #expect(s.history.entries.map(\.name) == ["Open", "Outside"], "OK records nothing")
            }
        }

        let (s, id) = try masked(mode), editor = open(s, id)
        editor.blending.fill = 90
        outside(s, id)
        var expected = s.document
        editor.blending.opacity = 40
        expected.updateLayer(id) { ($0.opacity, $0.fillOpacity) = (0.4, 0.9) }
        editor.commit()
        #expect(same(s.document, expected, id) && same(s.committedDocument, expected, id))
        #expect(s.history.entries.map(\.name) == ["Open", "Outside", "Layer Style"])
        s.undo()
        #expect(s.document.layer(id)?.opacity == 0.7 && s.document.layer(id)?.fillOpacity == 0.3)
        s.redo()
        #expect(same(s.document, expected, id))

        // Cancel, and Preview off, go back to the other command's values.
        let (other, layer) = try masked(mode), cancelled = open(other, layer)
        outside(other, layer)
        let changed = other.document
        cancelled.blending.opacity = 40
        cancelled.preview = false
        #expect(same(other.document, changed, layer))
        cancelled.preview = true
        #expect(other.document.layer(layer)?.opacity == 0.4)
        cancelled.cancel()
        #expect(same(other.document, changed, layer) && other.history.entries.count == 2)
    }

    // MARK: A conversion that finishes while the dialog is open

    /// A masked layer that CMYK can hold.
    private func convertible() -> (session: EditorSession, id: LayerID) {
        let (document, id, _) = Self.small {
            ($0.style, $0.blendMode, $0.fillOpacity, $0.mask) = (nil, .normal, 1, LayerMask(size: IntSize(width: 8, height: 8)))
        }
        return (session(document), id)
    }

    @Test(arguments: [LayerStylePage.blending, .effect(.dropShadow)]) func theOpenDialogFollowsAConversion(_ page: LayerStylePage) async throws {
        let (s, id) = convertible(), profile = try CMYKProfile.generic(), gate = DispatchSemaphore(value: 0)
        s.runDocumentConversion("Convert Mode") { input in
            gate.wait()
            return try input.convertedInks(profile: profile, format: .cmyk8)
        }
        s.openLayerStyle(id, page: page)
        let panel = HostedPanel(DialogHost(request: .layerStyle(id)).environment(s).environment(s.app), size: CGSize(width: 760, height: 660))
        defer { gate.signal(); panel.close() }
        let boxes = Self.names + ["Layer Mask Hides Effects"], effects = LayerEffectKind.allCases.filter { $0 != .patternOverlay }.map(\.displayName)
        /// Every element with one of the names: a row of the list and its box share one.
        func elements(_ names: [String]) -> [HostedPanel.Element] { panel.elements.filter { names.contains($0.label) && ($0.isChecked != nil || ["On", "Off"].contains($0.value)) } }
        try #require(panel.wait { elements(effects).count == effects.count })
        #expect(elements(effects).allSatisfy(\.isEnabled) && s.isConvertingMode)
        if page == .blending { #expect(elements(boxes).count == boxes.count && elements(boxes).allSatisfy(\.isEnabled)) }

        gate.signal()
        try await waitForDocumentConversion(s)
        try #require(panel.wait { elements(boxes).count == boxes.count })
        #expect(s.document.colorMode == .cmyk && s.activeDialog == .layerStyle(id))
        let reason = try #require(s.availability.layerStyleDialog)
        let blendReason = "CMYK layers support Normal blending. Groups also support Pass Through."
        func blend() -> HostedPanel.Element? { panel.elements.first { $0.label == "Blend mode" } }
        #expect(panel.wait { (elements(boxes) + elements(effects)).allSatisfy { !$0.isEnabled } && blend()?.isEnabled == false })
        for box in elements(boxes) { #expect(box.help.contains(reason), "\(box.label): \(box.help)") }
        #expect(blend()?.help.contains(blendReason) == true, "Blend mode: \(blend()?.help ?? "missing")")
        #expect(panel.shows(reason))
        #expect(panel.press("OK") && panel.wait { s.activeDialog == nil })
        #expect(s.history.entries.map(\.name) == ["Open", "Convert Mode"] && !s.isPreviewing)
    }

    /// The dialog's values that the document refuses record nothing. Opacity is still recorded.
    @Test func okRecordsOnlyWhatTheConvertedDocumentTakes() async throws {
        for opacity in [nil, 40.0] {
            let (s, id) = convertible()
            s.convertMode(to: .cmyk, depth: .eight)
            let editor = open(s, id)
            #expect(s.isConvertingMode && editor.reasons.effects == nil && editor.reasons.layerMask == nil && editor.pages.count > 1)
            editor.page = .effect(.dropShadow)
            try await waitForDocumentConversion(s)
            try #require(s.document.colorMode == .cmyk)
            let reason = s.availability.layerStyleDialog
            #expect(reason != nil && [editor.reasons.effects, editor.reasons.clippedLayers, editor.reasons.layerMask, editor.reasons.vectorMask].allSatisfy { $0 == reason })
            #expect(editor.reasons.blendMode == "CMYK layers support Normal blending. Groups also support Pass Through.")
            #expect(editor.page == .blending && editor.pages == [.blending])

            for setting in Setting.allCases { editor[keyPath: setting.dialog] = !setting.usual }
            editor.blending.mode = .multiply
            editor.blending.layerMaskHidesEffects = true
            editor.setEnabled(.stroke, true)
            editor.effect(\.dropShadow, DropShadowEffect()).wrappedValue.distance = 30
            if let opacity { editor.blending.opacity = opacity }
            s.statusMessage = nil
            editor.commit()
            let layer = try #require(s.document.layer(id))
            #expect(layer.blendMode == .normal && s.statusMessage == nil)
            #expect(settings(layer) == [true, false] && !layer.layerMaskHidesEffects && layer.style == nil)
            #expect(s.history.entries.map(\.name) == ["Open", "Convert Mode"] + (opacity == nil ? [] : ["Layer Style"]))
            #expect(layer.opacity == Float((opacity ?? 100) / 100) && s.committedDocument.layer(id)?.opacity == layer.opacity)
        }
    }

    /// Undoing the conversion makes everything available again.
    @Test func theReasonsGoAwayWithTheConversion() async throws {
        let (s, id) = convertible()
        s.convertMode(to: .cmyk, depth: .eight)
        let editor = open(s, id)
        try await waitForDocumentConversion(s)
        #expect(editor.reasons.effects != nil && editor.reasons.blendMode != nil)
        s.undo()
        #expect(s.document.colorMode == .rgb && editor.reasons.effects == nil && editor.reasons.blendMode == nil
            && editor.reasons.clippedLayers == nil && editor.reasons.layerMask == nil)
        editor.blending.blendsClippedLayersAsGroup = false
        editor.commit()
        #expect(settings(s.document.layer(id)) == [false, false] && s.history.current.name == "Layer Style")
    }

    /// An adjustment or a deleted layer takes none of these values either.
    @Test func okRecordsNothingForALayerThatRefuses() throws {
        let (document, id, _) = Self.small(), s = session(document), deleted = open(s, id)
        s.perform("Delete Layer") { $0.layers.removeAll { $0.id == id } }
        deleted.blending.blendsInteriorEffectsAsGroup = true
        deleted.commit()
        #expect(deleted.reasons.effects == "That layer no longer exists." && s.history.entries.map(\.name) == ["Open", "Delete Layer"])

        let adjustment = Layer(name: "Invert", content: .adjustment(.invert)), other = session(Document(size: document.size, layers: [adjustment]))
        let editor = open(other, adjustment.id)
        editor.blending.blendsClippedLayersAsGroup = false
        editor.commit()
        #expect(settings(other.document.layer(adjustment.id)) == [true, false] && other.history.entries.count == 1)
    }
}
