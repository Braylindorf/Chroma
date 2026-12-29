import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

/// What a Move nudge or drag edits when several Layers rows are selected, with and without a pixel selection, and that
/// the transform controls edit the same layers.
@MainActor
@Suite(.serialized) struct MoveSelectedLayersTests {
    enum Gesture: CaseIterable { case nudge, drag }

    enum Storage: CaseIterable {
        case rgb8, rgb16, rgb32, gray8, gray16, lab8, lab16, cmyk8, cmyk16

        var isInk: Bool { self == .cmyk8 || self == .cmyk16 }
        /// The raster format of the modes that aren't CMYK.
        var format: PixelFormat {
            switch self {
            case .rgb16, .gray16, .lab16: .rgba16u
            case .rgb32: .rgba32f
            default: .rgba8
            }
        }
        static let raster = allCases.filter { !$0.isInk }
    }

    /// Everything Move could change in a layer, with every pixel of the canvas.
    private struct Content: Equatable, CustomTestStringConvertible {
        var offset: IntPoint?
        var mask: IntPoint?
        var pixels: [SIMD4<Float>] = []
        var plates: [CMYKSample] = []

        /// Where it paints, not every pixel of the canvas.
        var testDescription: String {
            let filled = pixels.indices.filter { pixels[$0].w > 0 } + plates.indices.filter { plates[$0].alpha > 0 }
            return "offset \(offset as Any), mask \(mask as Any), \(filled.count) pixels from index \(filled.first ?? -1)"
        }
    }

    private static let profile = try? CMYKProfile.generic()
    private static let size = IntSize(width: 24, height: 20)
    /// Where both 8 × 8 squares are.
    private static let square = IntRect(x: 5, y: 4, width: 8, height: 8)
    /// Covers a part of the squares, so lifted pixels and a moved layer look different.
    private static let marquee = IntRect(x: 5, y: 4, width: 3, height: 5)

    private func layer(_ name: String, _ storage: Storage, white: Bool = false) -> Layer {
        if storage.isInk {
            let format: CMYKFormat = storage == .cmyk8 ? .cmyk8 : .cmyk16
            var raster = CMYKRaster(format: format)
            raster.fill(Self.square, with: CMYKSample(ink: [3, 7, white ? 0 : format.maximum, 11], alpha: format.maximum))
            return Layer(name: name, content: .inks(raster))
        }
        return .pixels(name, buffer: PixelBuffer(width: 8, height: 8, fill: white ? .white : .black), at: Self.square.origin,
                       format: storage.format)
    }

    /// The layers bottom to top, with nothing selected on the canvas and Move active at 800%.
    private func session(_ layers: [Layer], _ storage: Storage = .rgb8) throws -> EditorSession {
        var doc: ChromaCore.Document
        if storage.isInk {
            doc = Document(size: Self.size, inkFormat: storage == .cmyk8 ? .cmyk8 : .cmyk16, profile: try #require(Self.profile))
            doc.layers = layers
            doc.setActiveLayer(layers.last?.id)
        } else {
            doc = Document(size: Self.size, pixelFormat: storage.format, layers: layers)
            doc.colorMode = switch storage {
            case .gray8, .gray16: .grayscale
            case .lab8, .lab16: .lab
            default: .rgb
            }
        }
        let defaults = TestDefaults.make("move-selected-layers")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        let s = EditorSession(document: doc, name: "Move Selected Layers", app: app, viewDefaults: defaults)
        s.viewport = Viewport(zoom: 8)
        s.setActiveTool(.move)
        s.options.selection.autoSelectLayer = false
        s.options.selection.showTransformControls = false
        return s
    }

    /// Selects the rows as clicks in the Layers panel do. The last one becomes active.
    private func selectRows(_ s: EditorSession, _ rows: [Layer]) {
        for (index, row) in rows.enumerated() { s.selectLayer(row.id, extend: index > 0) }
    }

    private func select(_ rect: IntRect, _ s: EditorSession) {
        s.perform("Marquee") { $0.selection = Selection(rect: rect, canvas: Self.size) }
    }

    /// Moves by the returned distance.
    @discardableResult
    private func move(_ s: EditorSession, _ gesture: Gesture) -> IntPoint {
        let tool = s.activeTool
        switch gesture {
        case .nudge:
            #expect(tool.keyDown(.right, modifiers: [], s))
            return IntPoint(x: 1, y: 0)
        case .drag:
            let delta = IntPoint(x: 4, y: 3)
            drag(s, by: delta)
            return delta
        }
    }

    /// Drags from the middle of the squares with snapping off.
    private func drag(_ s: EditorSession, by delta: IntPoint) {
        let start = CGPoint(x: 9.5, y: 8.5)
        let end = ToolEvent(location: start + delta.cgPoint, modifiers: .control)
        s.activeTool.mouseDown(ToolEvent(location: start, modifiers: .control), s)
        s.activeTool.mouseDragged(end, s)
        s.activeTool.mouseUp(end, s)
    }

    private func content(_ s: EditorSession, _ id: LayerID) throws -> Content {
        let layer = try #require(s.document.layer(id))
        var content = Content(offset: layer.raster?.offset ?? layer.inkRaster?.offset, mask: layer.mask?.origin)
        for y in 0..<Self.size.height {
            for x in 0..<Self.size.width {
                if let raster = layer.raster { content.pixels.append(raster.pixel(atDocument: IntPoint(x: x, y: y))) }
                if let raster = layer.inkRaster { content.plates.append(raster.sample(at: IntPoint(x: x, y: y))) }
            }
        }
        return content
    }

    private func contents(_ s: EditorSession) throws -> [Content] {
        try s.document.allLayers.map { try content(s, $0.id) }
    }

    /// `content` with every pixel at its place `delta` further on. The squares never reach the edge of the canvas.
    private func shifted(_ content: Content, by delta: IntPoint, mask: Bool = true) -> Content {
        func shift<Value>(_ values: [Value]) -> [Value] {
            values.indices.map { index in
                let x = index % Self.size.width - delta.x, y = index / Self.size.width - delta.y
                return x < 0 || y < 0 ? values[0] : values[y * Self.size.width + x]
            }
        }
        return Content(offset: content.offset.map { $0 + delta }, mask: content.mask.map { mask ? $0 + delta : $0 },
                       pixels: shift(content.pixels), plates: shift(content.plates))
    }

    /// Nothing moved, the reason is on show, and Undo takes back the step before the refused move. The transform controls
    /// refuse the same rows for the same reason, or for `controls`, except on native plates, which they never edit.
    private func expectRefused(_ s: EditorSession, _ reason: String, controls: String? = nil, _ gesture: Gesture, _ note: Comment? = nil,
                               sourceLocation: SourceLocation = #_sourceLocation) throws {
        let before = try contents(s), selection = s.document.selection, steps = s.history.entries.map(\.name)
        if s.document.inkFormat == nil { #expect(s.layerTransformReason() == controls ?? reason, note, sourceLocation: sourceLocation) }
        s.statusMessage = nil
        move(s, gesture)
        #expect(try contents(s) == before, note, sourceLocation: sourceLocation)
        #expect(s.document.selection == selection, note, sourceLocation: sourceLocation)
        #expect(s.history.entries.map(\.name) == steps, note, sourceLocation: sourceLocation)
        #expect(s.statusMessage == reason, note, sourceLocation: sourceLocation)
        #expect(!s.activeTool.hasPendingState, note, sourceLocation: sourceLocation)
        s.undo()
        #expect(try contents(s) == before, note, sourceLocation: sourceLocation)
        #expect(s.history.current.name == steps.dropLast().last, note, sourceLocation: sourceLocation)
        s.redo()
    }

    // MARK: With a pixel selection

    /// The black layer shows and the white one under it is hidden. Selecting the hidden row last makes it active.
    @Test(arguments: Storage.allCases, Gesture.allCases)
    func aHiddenRowRefusesTheMove(storage: Storage, gesture: Gesture) throws {
        for hiddenIsActive in [true, false] {
            var white = layer("White", storage, white: true)
            white.isVisible = false
            let black = layer("Black", storage)
            let s = try session([white, black], storage)
            s.selectAll()
            selectRows(s, hiddenIsActive ? [black, white] : [white, black])
            #expect(s.document.selectedLayerIDs == [white.id, black.id])
            try expectRefused(s, "“White” is hidden.", gesture, "hidden row active: \(hiddenIsActive)")
        }
    }

    /// Whichever row is active, a locked one keeps the set where it is, as it does for the transform controls.
    @Test(arguments: Storage.allCases, Gesture.allCases)
    func aLockedRowRefusesTheMove(storage: Storage, gesture: Gesture) throws {
        for (locks, reason) in [(LayerLocks.position, "“White” is position-locked."), (.pixels, "“White” is locked.")] {
            for lockedIsActive in [true, false] {
                var white = layer("White", storage, white: true)
                white.locks = locks
                let black = layer("Black", storage)
                let s = try session([white, black], storage)
                select(Self.marquee, s)
                selectRows(s, lockedIsActive ? [black, white] : [white, black])
                try expectRefused(s, reason, gesture, "locked row active: \(lockedIsActive)")
            }
        }
    }

    /// A row that isn't a pixel layer moves whole too, so it follows the same locks alone as it does beside another row.
    @Test(arguments: Storage.allCases, Gesture.allCases)
    func oneLockedGroupOrShapeRefusesTheMove(storage: Storage, gesture: Gesture) throws {
        for (locks, state) in [(LayerLocks.position, "position-locked"), (.pixels, "locked")] {
            var white = layer("White", storage, white: true)
            white.locks = locks
            let group = Layer.group("Group", children: [white, layer("Black", storage)])
            let ellipse = ShapeContent(kind: .ellipse, rect: Self.square.cgRect)
            var shape = Layer(name: "Shape", content: .shape(ellipse, rendered: ShapeRenderer.render(
                ellipse, colorSpace: ColorProfile.sRGB.cgColorSpace, format: storage.format)))
            shape.locks = locks
            let other = layer("Other", storage)
            for (row, name) in storage.isInk ? [(group, "White")] : [(group, "White"), (shape, "Shape")] {
                for rows in [[row], [other, row]] {
                    let s = try session([other, row], storage)
                    select(Self.marquee, s)
                    selectRows(s, rows)
                    try expectRefused(s, "“\(name)” is \(state).", gesture, "\(rows.map(\.name))")
                }
            }
        }
    }

    /// Two rows move as whole layers in one step and the selection stays. Locked transparency only protects lifted pixels.
    @Test(arguments: Storage.allCases, Gesture.allCases)
    func visibleRowsMoveWholeAndTheSelectionStays(storage: Storage, gesture: Gesture) throws {
        for locks in [LayerLocks(), .transparency] {
            var white = layer("White", storage, white: true)
            white.mask = LayerMask(size: Self.size)
            var black = layer("Black", storage)
            black.mask = LayerMask(size: Self.size)
            black.mask?.isLinked = false
            black.locks = locks
            let other = layer("Not selected", storage)
            let s = try session([other, white, black], storage)
            select(Self.marquee, s)
            selectRows(s, [white, black])
            let before = try contents(s), selection = s.document.selection, steps = s.history.entries.count
            drag(s, by: .zero)
            #expect(s.history.entries.count == steps, "a click moves nothing")
            let delta = move(s, gesture)
            let after = [before[0], shifted(before[1], by: delta), shifted(before[2], by: delta, mask: false)]
            #expect(try contents(s) == after)
            #expect(s.document.selection == selection)
            #expect(s.history.entries.count == steps + 1)
            #expect(s.history.current.name == "Move")
            s.undo()
            #expect(try contents(s) == before)
            #expect(s.document.selection == selection)
            #expect(s.history.current.name == "Marquee")
            s.redo()
            #expect(try contents(s) == after)
            #expect(s.document.selection == selection)
        }
    }

    /// One row lifts its selected pixels, and the selection goes along.
    @Test(arguments: Storage.allCases, Gesture.allCases)
    func oneVisibleRowLiftsItsSelectedPixels(storage: Storage, gesture: Gesture) throws {
        let white = layer("White", storage, white: true), black = layer("Black", storage)
        let s = try session([white, black], storage)
        select(Self.marquee, s)
        selectRows(s, [black])
        let before = try contents(s), selection = s.document.selection, steps = s.history.entries.count
        let delta = move(s, gesture)
        let after = try contents(s)
        #expect(after[0] == before[0])
        for y in 0..<Self.size.height {
            for x in 0..<Self.size.width {
                let point = IntPoint(x: x, y: y)
                // The squares are one color, so a pixel is either that color or clear.
                let wasInside = Self.square.contains(point) && !Self.marquee.contains(point)
                let isFilled = wasInside || Self.marquee.offset(by: delta).contains(point)
                let index = y * Self.size.width + x, inside = Self.square.y * Self.size.width + Self.square.x
                if storage.isInk {
                    #expect(after[1].plates[index] == (isFilled ? before[1].plates[inside] : .clear), "\(point)")
                } else {
                    #expect(isFilled ? after[1].pixels[index] == before[1].pixels[inside] : after[1].pixels[index].w == 0, "\(point)")
                }
            }
        }
        #expect(s.document.selection?.bounds == Self.marquee.offset(by: delta))
        #expect(s.history.entries.count == steps + 1)
        #expect(s.history.current.name == (storage.isInk ? "Move Selection" : "Move"))
        s.undo()
        #expect(try contents(s) == before)
        #expect(s.document.selection == selection)
        s.redo()
        #expect(try contents(s) == after)
    }

    /// The same distance dragged with Move and in the Free Transform box, whose handles edit the same set.
    @Test(arguments: Storage.raster)
    func moveAndTheTransformControlsEditTheSameLayers(storage: Storage) throws {
        let delta = IntPoint(x: 4, y: 3)
        for selected in [true, false] {
            var hidden = layer("Hidden in the group", storage, white: true)
            hidden.isVisible = false
            let group = Layer.group("Group", children: [hidden, layer("In the group", storage)])
            let black = layer("Black", storage)
            func scene() throws -> EditorSession {
                let s = try session([group, black], storage)
                if selected { select(Self.marquee, s) }
                selectRows(s, [group, black])
                return s
            }
            let moved = try scene(), boxed = try scene()
            drag(moved, by: delta)
            SelectionTools.beginFreeTransform(boxed)
            #expect(boxed.isFreeTransforming)
            drag(boxed, by: delta)
            boxed.activeTool.commitPending(boxed)
            #expect(boxed.history.current.name == "Free Transform")
            #expect(try contents(moved) == contents(boxed))
            #expect(moved.document.selection?.mask == boxed.document.selection?.mask)
            #expect(moved.document.selection?.bounds == (selected ? Self.marquee : nil))
            #expect(try content(moved, black.id) == shifted(content(scene(), black.id), by: delta))
            #expect(try content(moved, hidden.id) == shifted(content(scene(), hidden.id), by: delta), "it goes along with its group")
        }
    }

    /// With the controls on, a set that can't move has no handles, and a drag where they would be is refused too.
    @Test func theControlsShowNoHandlesForASetMoveRefuses() throws {
        for (change, reason) in [({ $0.isVisible = false }, "“White” is hidden."),
                                 ({ $0.locks = .position }, "“White” is position-locked.")] as [((inout Layer) -> Void, String)] {
            var white = layer("White", .rgb8, white: true)
            let black = layer("Black", .rgb8)
            let ready = try session([white, black])
            change(&white)
            let s = try session([white, black])
            for s in [s, ready] {
                select(Self.marquee, s)
                s.options.selection.showTransformControls = true
                selectRows(s, [black, white])
            }
            guard case .rect(let box, .solid)? = ready.activeTool.overlay(ready).first else { Issue.record("Expected the box"); return }
            #expect(box == Self.square.cgRect, "around the layers, not the selection")
            #expect(s.activeTool.overlay(s).isEmpty)
            let before = try contents(s)
            let end = ToolEvent(location: CGPoint(x: 16, y: 15), modifiers: .control)
            s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 13, y: 12), modifiers: .control), s)
            s.activeTool.mouseUp(end, s)
            #expect(try contents(s) == before)
            #expect(s.statusMessage == reason)
            #expect(!s.isFreeTransforming && !s.activeTool.hasPendingState)
        }
    }

    /// A board moves as a unit, so a lock on something in it doesn't hold it back.
    @Test(arguments: Gesture.allCases)
    func aBoardMovesAsAUnitBesideALayer(gesture: Gesture) throws {
        var inside = layer("Inside", .rgb8, white: true)
        inside.locks = .position
        let rect = IntRect(x: 2, y: 2, width: 14, height: 12)
        var board = Layer.artboard("Board", Artboard(rect: rect), children: [inside])
        let black = layer("Black", .rgb8)
        let s = try session([board, black])
        select(Self.marquee, s)
        selectRows(s, [board, black])
        let before = try [inside.id, black.id].map { try content(s, $0) }
        let delta = move(s, gesture)
        #expect(s.document.layer(board.id)?.artboard?.rect == rect.offset(by: delta))
        #expect(try [inside.id, black.id].map { try content(s, $0) } == before.map { shifted($0, by: delta) })
        #expect(s.document.selection?.bounds == Self.marquee)
        s.undo()
        #expect(s.document.layer(board.id)?.artboard?.rect == rect)
        #expect(try [inside.id, black.id].map { try content(s, $0) } == before)

        board.locks = .position
        let locked = try session([board, black])
        select(Self.marquee, locked)
        selectRows(locked, [board, black])
        try expectRefused(locked, "“Board” is position-locked.", gesture)
    }

    // MARK: With and without a pixel selection

    /// A hidden layer goes along with its group only when something on show moves too.
    @Test(arguments: Storage.allCases, Gesture.allCases)
    func aGroupWithNothingOnShowStaysPut(storage: Storage, gesture: Gesture) throws {
        var hidden = layer("Hidden", storage, white: true)
        hidden.isVisible = false
        let group = Layer.group("Group", children: [hidden])
        var outlined = group
        outlined.vectorMask = VectorMask(path: VectorPath(name: "Vector Mask"))
        let empty = storage.isInk
            ? Layer(name: "Empty", content: .inks(CMYKRaster(format: storage == .cmyk8 ? .cmyk8 : .cmyk16)))
            : Layer(name: "Empty", content: .pixels(RasterContent(format: storage.format)))
        for (rows, controls) in [([group], "The group has no content to transform."),
                                 ([outlined], "The group has no content to transform."),
                                 ([empty, group], "The selected layers have no content to transform.")] {
            for selected in [true, false] {
                let s = try session([empty, rows.last ?? group], storage)
                if selected { select(Self.marquee, s) } else { s.setOpacity(empty.id, 0.5, commit: true) }
                selectRows(s, rows)
                try expectRefused(s, "The selected layers have no visible content to move.", controls: controls, gesture,
                                  "\(rows.map(\.name)), pixel selection: \(selected)")
            }
        }
    }

    /// Adjustments, fills without a linked mask and empty pixel layers have nothing on the canvas. Only a position lock is called a lock.
    @Test(arguments: [Storage.rgb8, .rgb16, .rgb32, .gray8, .lab8, .cmyk8, .cmyk16], Gesture.allCases)
    func rowsWithNothingToMoveSaySo(storage: Storage, gesture: Gesture) throws {
        let empty = storage.isInk
            ? Layer(name: "Empty", content: .inks(CMYKRaster(format: storage == .cmyk8 ? .cmyk8 : .cmyk16)))
            : Layer(name: "Empty", content: .pixels(RasterContent(format: storage.format)))
        let emptyGroup = Layer.group("Empty Group", children: [empty])
        let levels = Layer(name: "Levels", content: .adjustment(AdjustmentKind.levels.defaultValue))
        var unlinked = Layer(name: "Unlinked", content: .adjustment(AdjustmentKind.levels.defaultValue))
        unlinked.mask = LayerMask(size: Self.size, fill: 255)
        unlinked.mask?.isLinked = false
        let color = Layer(name: "Color", content: .solidColor(.white))
        var locked = layer("Locked", storage)
        locked.locks = .position
        let group = Layer.group("Group", children: [locked])
        let nothing = "The selected layers have no content to move.", lock = "There are no unlocked layers to move."
        for (rows, reason) in [([empty], nothing), ([emptyGroup], nothing), ([empty, levels], nothing),
                               ([levels], nothing), ([unlinked], nothing), ([color], nothing), ([levels, color], nothing),
                               ([locked], lock), ([levels, locked], lock), ([group], lock), ([color, group], lock)] {
            let s = try session([layer("Base", storage)] + rows, storage)
            selectRows(s, rows)
            s.setOpacity(s.document.layers[0].id, 0.5, commit: true)
            let before = try contents(s), steps = s.history.entries.map(\.name)
            s.statusMessage = nil
            move(s, gesture)
            #expect(s.statusMessage == reason, "\(rows.map(\.name))")
            #expect(try contents(s) == before && s.history.entries.map(\.name) == steps && !s.activeTool.hasPendingState)
        }
    }

    // MARK: Without a pixel selection

    /// A hidden row refuses here too. A position-locked one is left behind.
    @Test(arguments: Storage.allCases, Gesture.allCases)
    func withoutASelectionOnlyAHiddenRowRefuses(storage: Storage, gesture: Gesture) throws {
        var white = layer("White", storage, white: true)
        white.isVisible = false
        let black = layer("Black", storage)
        let s = try session([white, black], storage)
        selectRows(s, [black, white])
        s.setOpacity(black.id, 0.5, commit: true)
        try expectRefused(s, "“White” is hidden.", gesture)

        white.isVisible = true
        white.locks = .position
        let mixed = try session([white, black], storage)
        selectRows(mixed, [black, white])
        let before = try contents(mixed)
        let delta = move(mixed, gesture)
        #expect(try contents(mixed) == [before[0], shifted(before[1], by: delta)])
        #expect(mixed.history.current.name == "Move")
        mixed.undo()
        #expect(try contents(mixed) == before)
    }
}
