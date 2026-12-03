import ChromaCore
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized)
struct SelectionBrushAndMarqueeTests {
    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee], SelectionMode.allCases)
    func fixedSizeClickCommitsThePreviewInOneStep(_ id: ToolID, _ mode: SelectionMode) {
        let session = makeSession()
        let tool = selectFixedSizeMarquee(id, in: session)
        let size = session.document.size
        let base = Selection(rect: IntRect(x: 12, y: 12, width: 16, height: 20), canvas: size)
        session.setSelection(base, name: "Initial Selection")
        let modifiers: ToolModifiers = switch mode {
        case .replace: []
        case .add: [.shift]
        case .subtract: [.option]
        case .intersect: [.shift, .option]
        }
        let click = event(20, 16, modifiers.union(.control))
        let rect = CGRect(x: 20, y: 16, width: 16, height: 12)
        let make = id == .ellipticalMarquee ? SelectionOps.ellipse : SelectionOps.rectangle
        let shape = make(rect, size, true, 0)
        var expected = base
        expected.combine(shape, mode: mode)

        tool.mouseDown(click, session)
        #expect(previewBounds(tool, in: session) == rect)
        #expect(session.document.selection?.mask == base.mask)
        #expect(session.history.entries.count == 2)
        tool.mouseUp(click, session)
        #expect(!tool.hasPendingState)
        #expect(tool.overlay(session).isEmpty)
        #expect(session.document.selection?.mask == expected.mask)
        #expect(session.history.current.name == id.displayName)
        #expect(session.history.entries.count == 3)
        session.undo()
        #expect(session.document.selection?.mask == base.mask)
        session.redo()
        #expect(session.document.selection?.mask == expected.mask)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee])
    func fixedSizeGeometryModifiersApplyOnceDragged(_ id: ToolID) {
        let session = makeSession()
        let tool = selectFixedSizeMarquee(id, in: session)
        let click = event(20, 16, [.control])
        let anchored = CGRect(x: 20, y: 16, width: 16, height: 12)
        let centered = CGRect(x: 12, y: 10, width: 16, height: 12)
        let modifiers: ToolModifiers = [.shift, .option, .control]
        let make = id == .ellipticalMarquee ? SelectionOps.ellipse : SelectionOps.rectangle

        tool.mouseDown(click, session)
        tool.modifiersChanged(modifiers, session)
        #expect(previewBounds(tool, in: session) == anchored)
        tool.mouseUp(event(20, 16, modifiers), session)
        #expect(session.document.selection?.mask == make(anchored, session.document.size, true, 0).mask)

        tool.mouseDown(click, session)
        let drag = event(30, 27, modifiers)
        tool.mouseDragged(drag, session)
        #expect(previewBounds(tool, in: session) == centered)
        tool.mouseUp(drag, session)
        #expect(session.document.selection?.mask == make(centered, session.document.size, true, 0).mask)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee], [MarqueeStyle.normal, .fixedRatio])
    func otherMarqueeClicksOnlyDeselectInNewSelectionMode(_ id: ToolID, _ style: MarqueeStyle) {
        let session = makeSession()
        let tool = select(id, in: session)
        session.options.selection.marqueeStyle = style
        let base = Selection(rect: IntRect(x: 8, y: 8, width: 12, height: 12), canvas: session.document.size)
        session.setSelection(base, name: "Initial Selection")
        let click = event(24, 24)
        for mode in [SelectionMode.add, .subtract, .intersect, .replace] {
            session.options.selection.mode = mode
            tool.mouseDown(click, session)
            #expect(tool.overlay(session).isEmpty)
            tool.mouseUp(click, session)
            #expect(!tool.hasPendingState)
            #expect(session.document.selection?.mask == (mode == .replace ? nil : base.mask))
            #expect(session.history.entries.count == (mode == .replace ? 3 : 2))
        }
        session.undo()
        #expect(session.document.selection?.mask == base.mask)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee])
    func fixedSizeClicksClipToTheCanvas(_ id: ToolID) throws {
        let session = makeSession()
        let tool = selectFixedSizeMarquee(id, in: session)
        let edge = event(-8, 10, [.control])
        tool.mouseDown(edge, session)
        tool.mouseUp(edge, session)
        let clipped = try #require(session.document.selection)
        #expect(clipped.bounds == IntRect(x: 0, y: 10, width: 8, height: 12))
        #expect(clipped.mask[0, 16] == 255 && clipped.mask[8, 16] == 0)

        let outside = event(-20, 10, [.control])
        tool.mouseDown(outside, session)
        tool.mouseUp(outside, session)
        #expect(session.document.selection == nil)
        #expect(session.history.entries.count == 3)
        tool.mouseDown(outside, session)
        tool.mouseUp(outside, session)
        #expect(session.document.selection == nil)
        #expect(session.history.entries.count == 3)
    }

    @Test(arguments: [ToolID.singleRowMarquee, .singleColumnMarquee])
    func stripClickDragModifiersFeatherAndUndo(_ id: ToolID) throws {
        let session = makeSession()
        let size = session.document.size
        let tool = select(id, in: session)
        let row = id == .singleRowMarquee
        func strip(_ position: Int) -> IntRect {
            row ? IntRect(x: 0, y: position, width: size.width, height: 1)
                : IntRect(x: position, y: 0, width: 1, height: size.height)
        }
        let first = event(8.6, 8.6)
        tool.mouseDown(first, session)
        #expect(!tool.overlay(session).isEmpty)
        tool.mouseUp(first, session)
        #expect(session.document.selection?.bounds == strip(8))
        #expect(session.history.entries.count == 2)
        let addition = event(8.6, 8.6, [.shift])
        tool.mouseDown(addition, session)
        tool.mouseUp(event(20.9, 20.9), session)
        let added = try #require(session.document.selection)
        #expect(added.mask[8, 8] == 255 && added.mask[20, 20] == 255 && added.mask[14, 14] == 0)

        let intersect = event(20.9, 20.9, [.shift, .option])
        tool.mouseDown(intersect, session)
        tool.mouseUp(intersect, session)
        #expect(session.document.selection?.bounds == strip(20))
        session.undo()
        #expect(session.document.selection?.mask == added.mask)
        session.redo()
        #expect(session.document.selection?.bounds == strip(20))
        let subtract = event(20.9, 20.9, [.option])
        tool.mouseDown(subtract, session)
        tool.mouseUp(subtract, session)
        #expect(session.document.selection == nil)

        session.options.selection.feather = 8
        tool.mouseDown(first, session)
        tool.mouseUp(first, session)
        let feathered = try #require(session.document.selection)
        #expect(feathered.mask[8, 8] > feathered.mask[13, 13])
        #expect(feathered.mask[8, 8] < 255)
        #expect(feathered.mask[9, 9] > 0)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .bitmap])
    func brushCoverageAndUndoAcrossDepths(_ mode: ColorMode) throws {
        for depth in mode.supportedDepths {
            let session = makeSession(mode: mode, depth: depth)
            let tool = select(.selectionBrush, in: session)
            session.options.selection.selectionBrushDiameter = 8
            session.options.selection.selectionBrushHardness = 0.5
            session.stepBrushSize(up: true)
            #expect(tool.cursor(session) == .brush(diameter: 9))
            session.stepBrushSize(up: false)
            let start = event(8.5, 12.5), end = event(39.5, 12.5)
            tool.mouseDown(start, session)
            #expect(!tool.overlay(session).isEmpty)
            tool.mouseDragged(end, session)
            tool.mouseUp(end, session)
            let added = try #require(session.document.selection)
            #expect(added.mask[22, 12] == 255)
            #expect((1..<255).contains(added.mask[22, 15]))
            #expect(added.mask[22, 18] == 0)
            #expect(session.history.entries.count == 2)
            let subtract = event(22.5, 12.5, [.option])
            tool.mouseDown(subtract, session)
            tool.mouseUp(subtract, session)
            #expect(session.document.selection?.mask[22, 12] == 0)
            #expect(session.document.selection?.mask[8, 12] == 255)
            session.undo()
            #expect(session.document.selection?.mask == added.mask)
            session.redo()
            #expect(session.document.selection?.mask[22, 12] == 0)
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func geometryAndBrushSelectNativeInkWithoutChangingPlates(_ format: CMYKFormat) throws {
        let size = IntSize(width: 64, height: 48)
        let document = Document(size: size, inkFormat: format, profile: try .generic())
        let session = EditorSession(document: document, name: "Ink selection", app: AppModel())
        let version = session.document.activeLayer?.inkRaster?.revision
        for id in [ToolID.singleRowMarquee, .singleColumnMarquee] {
            let tool = select(id, in: session)
            let e = inkEvent(8.5, 11.5, tool: tool, format: format, in: session)
            tool.mouseDown(e, session)
            tool.mouseUp(e, session)
            #expect(session.document.selection?.bounds?.size ==
                    (id == .singleRowMarquee ? IntSize(width: 64, height: 1) : IntSize(width: 1, height: 48)))
        }
        let brush = select(.selectionBrush, in: session)
        let e = inkEvent(30.5, 15.5, tool: brush, format: format, in: session)
        brush.mouseDown(e, session)
        brush.mouseUp(e, session)
        #expect(session.document.selection?.mask[30, 15] == 255)
        #expect(session.document.selection?.mask[8, 31] == 255)
        #expect(session.document.selection?.mask[50, 30] == 0)
        #expect(session.document.activeLayer?.inkRaster?.revision == version)
    }

    @Test func queuedLargeStrokesCommitInInputOrderAndCommandsWaitForThem() async throws {
        let session = EditorSession(document: Document(size: IntSize(width: 650, height: 420), background: nil),
                                    name: "Large selection", app: AppModel())
        let tool = select(.selectionBrush, in: session)
        for point in [event(15.5, 15.5), event(155.5, 155.5)] {
            tool.mouseDown(point, session)
            tool.mouseUp(point, session)
        }
        try await waitForSelectionTool(tool)
        #expect(session.history.entries.count == 3)
        #expect(session.document.selection?.mask[15, 15] == 255)
        #expect(session.document.selection?.mask[155, 155] == 255)
        session.undo()
        #expect(session.document.selection?.mask[15, 15] == 255)
        #expect(session.document.selection?.mask[155, 155] == 0)
        let third = event(250.5, 15.5)
        tool.mouseDown(third, session)
        tool.mouseUp(third, session)
        #expect(tool.hasPendingState)
        // A command waits for the released stroke: it lands as its own step, then the command runs on it.
        session.deselect()
        #expect(!tool.hasPendingState)
        #expect(session.document.selection == nil)
        #expect(session.history.current.name == "Deselect")
        #expect(session.history.entries.map(\.name).suffix(2) == ["Selection Brush", "Deselect"])
        await Task.yield()
        #expect(session.document.selection == nil)
        session.undo()
        #expect(session.document.selection?.mask[250, 15] == 255, "the released stroke was kept")
        #expect(session.document.selection?.mask[15, 15] == 255)

        // Switching tools right after a stroke keeps it too.
        let fourth = event(400.5, 300.5)
        tool.mouseDown(fourth, session)
        tool.mouseUp(fourth, session)
        #expect(tool.hasPendingState)
        session.setActiveTool(.lasso)
        #expect(!tool.hasPendingState)
        #expect(session.document.selection?.mask[400, 300] == 255)
        #expect(session.history.current.name == "Selection Brush")
        await Task.yield()
        #expect(session.document.selection?.mask[400, 300] == 255)

        // Undo while a stroke is still building consumes that stroke only.
        session.setActiveTool(.selectionBrush)
        let fifth = event(500.5, 100.5)
        tool.mouseDown(fifth, session)
        tool.mouseUp(fifth, session)
        #expect(tool.hasPendingState)
        session.undo()
        #expect(!tool.hasPendingState)
        #expect(session.document.selection?.mask[500, 100] == 0)
        #expect(session.document.selection?.mask[400, 300] == 255)
    }

    @Test func queuedLargeStripsCombineInInputOrder() async throws {
        let size = IntSize(width: 650, height: 420)
        let session = EditorSession(document: Document(size: size, background: nil), name: "Large marquee", app: AppModel())
        let tool = select(.singleColumnMarquee, in: session)
        for point in [event(15.5, 15.5), event(155.5, 155.5, [.shift])] {
            tool.mouseDown(point, session)
            tool.mouseUp(point, session)
        }
        try await waitForSelectionTool(tool)
        #expect(session.history.entries.count == 3)
        #expect(session.document.selection?.mask[15, 0] == 255)
        #expect(session.document.selection?.mask[155, size.height - 1] == 255)
        #expect(session.document.selection?.mask[70, 10] == 0)
    }

    // MARK: Selection Brush modes

    /// Keys held at pointer-down.
    nonisolated private static let keys: [ToolModifiers] = [[], [.shift], [.option], [.shift, .option]]

    /// What a stroke does for each setting (row) and `keys` entry (column).
    nonisolated private static let strokeModes: [(setting: SelectionMode, strokes: [SelectionMode])] = [
        (.replace, [.replace, .add, .subtract, .intersect]),
        (.add, [.add, .add, .subtract, .intersect]),
        (.subtract, [.subtract, .add, .add, .intersect]),
        (.intersect, [.intersect, .add, .subtract, .intersect]),
    ]

    /// Every mode combines the stroke's strongest coverage with the selection, on a path that crosses and retraces itself.
    @Test(arguments: SelectionMode.allCases, [1, 0.5, 0])
    func brushModeCombinesTheWholeStrokeOnce(_ mode: SelectionMode, _ hardness: Double) throws {
        let path = [CGPoint(x: 8.5, y: 14.5), CGPoint(x: 40.5, y: 14.5), CGPoint(x: 24.5, y: 30.25),
                    CGPoint(x: 24.5, y: 6.5), CGPoint(x: 24.5, y: 30.25)]
        for base in [nil, Self.softSelection(IntSize(width: 64, height: 48))] {
            let session = makeSession()
            session.setSelection(base, name: "Initial Selection")
            let steps = session.history.entries.count
            let tool = try selectBrush(mode, diameter: 11, hardness: hardness, in: session)
            paint(path, with: tool, in: session)
            let footprint = Self.footprint(path, diameter: 11, hardness: hardness, size: session.document.size)
            let expected = Self.combine(footprint, with: base, mode: mode)
            #expect(session.document.selection?.mask == expected)
            #expect(session.document.selection?.bounds == expected?.nonZeroBounds())
            // Without a selection there is nothing to subtract from or to share.
            let changes = base != nil || mode == .replace || mode == .add
            #expect(session.history.entries.count == steps + (changes ? 1 : 0))
            guard changes else { continue }
            #expect(session.history.current.name == "Selection Brush")
            session.undo()
            #expect(session.document.selection?.mask == base?.mask)
            session.redo()
            #expect(session.document.selection?.mask == expected)
        }
    }

    @Test func brushModifiersFollowTheOtherSelectionTools() throws {
        for (setting, strokes) in Self.strokeModes {
            for (held, mode) in zip(Self.keys, strokes) {
                let session = makeSession()
                let base = Self.softSelection(session.document.size)
                session.setSelection(base, name: "Initial Selection")
                let tool = try selectBrush(setting, diameter: 11, hardness: 0.5, in: session)
                // Keys that change after pointer-down don't change the stroke.
                let other: ToolModifiers = held.isEmpty ? [.option] : []
                let path = [CGPoint(x: 14.5, y: 14.5), CGPoint(x: 30.5, y: 20.5)]
                tool.mouseDown(event(path[0].x, path[0].y, held), session)
                tool.modifiersChanged(other, session)
                tool.mouseDragged(event(path[1].x, path[1].y, other), session)
                tool.mouseUp(event(path[1].x, path[1].y, other), session)
                let footprint = Self.footprint(path, diameter: 11, hardness: 0.5, size: session.document.size)
                let same = session.document.selection?.mask == Self.combine(footprint, with: base, mode: mode)
                #expect(same, "\(setting) with keys \(held.rawValue) should paint \(mode)")
                #expect(session.options.selection.selectionBrushMode.rawValue == setting.rawValue, "keys changed the setting")
            }
        }
    }

    /// The brush adds by default whatever the other tools are set to, and its own setting doesn't reach them.
    @Test func brushKeepsItsOwnModeAndDefault() throws {
        #expect(SelectionBrushMode.allCases.map(\.rawValue).sorted() == ["add", "intersect", "replace", "subtract"])
        #expect(SelectionOptions().selectionBrushMode.rawValue == "add")
        for mode in SelectionMode.allCases {
            let session = makeSession()
            session.options.selection.mode = mode
            let tool = select(.selectionBrush, in: session)
            for x in [10.5, 50.5] { paint([CGPoint(x: x, y: 20.5)], with: tool, in: session) }
            #expect(session.document.selection?.mask[10, 20] == 255, "two strokes with the other tools in \(mode)")
            #expect(session.document.selection?.mask[50, 20] == 255)
            _ = try selectBrush(.intersect, in: session)
            #expect(session.options.selection.mode == mode)
        }
    }

    /// Settings saved with the Add and Subtract values open, and every value saves under its name.
    @Test func brushModeKeepsItsPersistedValues() throws {
        let saved = String(decoding: try JSONEncoder().encode(SelectionOptions()), as: UTF8.self)
        try #require(saved.contains("\"selectionBrushMode\":\"add\""))
        for name in ["add", "subtract", "replace", "intersect"] {
            let text = saved.replacing("\"selectionBrushMode\":\"add\"", with: "\"selectionBrushMode\":\"\(name)\"")
            let options = try JSONDecoder().decode(SelectionOptions.self, from: Data(text.utf8))
            #expect(options.selectionBrushMode.rawValue == name)
            #expect(String(decoding: try JSONEncoder().encode(options), as: UTF8.self)
                .contains("\"selectionBrushMode\":\"\(name)\""))
        }
    }

    @Test func brushStrokesThatLeaveNothingDeselectInOneStep() throws {
        for (mode, x) in [(SelectionMode.replace, -40.0), (.intersect, 50.5), (.intersect, -40), (.subtract, 14.5)] {
            let session = makeSession()
            let tool = try selectBrush(mode, diameter: 24, in: session)
            let base = Selection(rect: IntRect(x: 12, y: 12, width: 6, height: 6), canvas: session.document.size)
            // Nothing selected and nothing to select: no step.
            if mode != .replace || x < 0 {
                paint([CGPoint(x: x, y: 14.5)], with: tool, in: session)
                #expect(session.document.selection == nil)
                #expect(session.history.entries.count == 1, "\(mode) at \(x)")
            }
            session.setSelection(base, name: "Initial Selection")
            paint([CGPoint(x: x, y: 14.5)], with: tool, in: session)
            #expect(session.document.selection == nil, "\(mode) at \(x)")
            #expect(session.history.entries.map(\.name).suffix(2) == ["Initial Selection", "Selection Brush"])
            session.undo()
            #expect(session.document.selection?.mask == base.mask)
        }
    }

    /// Strokes beside, above and below the canvas reach no pixel, so only New and Intersect change the selection.
    @Test(arguments: SelectionMode.allCases, [CGPoint(x: -40, y: 14.5), CGPoint(x: 104, y: 14.5),
                                              CGPoint(x: 14.5, y: -40), CGPoint(x: 14.5, y: 88)])
    func brushStrokesOffTheCanvas(_ mode: SelectionMode, _ point: CGPoint) throws {
        for base in [nil, Self.softSelection(IntSize(width: 64, height: 48))] {
            let session = makeSession()
            session.setSelection(base, name: "Initial Selection")
            let steps = session.history.entries.count
            let tool = try selectBrush(mode, diameter: 24, in: session)
            paint([point, CGPoint(x: point.x, y: point.y + 4)], with: tool, in: session)
            let deselects = base != nil && (mode == .replace || mode == .intersect)
            #expect(session.document.selection?.mask == (deselects ? nil : base?.mask))
            #expect(session.history.entries.count == steps + (deselects ? 1 : 0))
        }
    }

    /// A stroke that leaves the selection as it was records nothing.
    @Test func brushStrokesThatChangeNothingRecordNothing() throws {
        let session = makeSession()
        for mode in [SelectionMode.replace, .replace, .add, .intersect] {
            let tool = try selectBrush(mode, diameter: 12, in: session)
            // The intersecting stroke covers more than the selection at full strength.
            if mode == .intersect { session.options.selection.selectionBrushDiameter = 40 }
            paint([CGPoint(x: 24.5, y: 24.5)], with: tool, in: session)
            #expect(session.document.selection?.mask[24, 24] == 255)
            #expect(session.history.entries.count == 2, "\(mode)")
        }
        // A soft stroke over all of it keeps the bounds and lowers the coverage, which is a change.
        let before = try #require(session.document.selection)
        let soft = try selectBrush(.intersect, diameter: 40, hardness: 0, in: session)
        paint([CGPoint(x: 24.5, y: 24.5)], with: soft, in: session)
        #expect(session.document.selection?.bounds == before.bounds)
        #expect(session.document.selection?.mask != before.mask)
        #expect(session.history.entries.count == 3)
    }

    /// The tint says what happens to the pixels under the brush: only Subtract takes them out of the selection.
    @Test func brushTintShowsWhetherPaintedPixelsStaySelected() throws {
        for (setting, strokes) in Self.strokeModes {
            for (held, mode) in zip(Self.keys, strokes) {
                let session = makeSession()
                let tool = try selectBrush(setting, in: session)
                tool.mouseDown(event(20.5, 20.5, held), session)
                guard case .selectionStroke(_, _, let subtracting)? = tool.overlay(session).first else {
                    Issue.record("no stroke is drawn")
                    continue
                }
                #expect(subtracting == (mode == .subtract), "\(setting) with keys \(held.rawValue)")
                tool.cancelPending(session)
            }
        }
    }

    /// Strokes released before the first one is built each keep the mode they were released with, in order.
    @Test func brushStrokesReleasedBackToBackKeepTheirOwnModes() async throws {
        let size = IntSize(width: 650, height: 420)
        // Crossing strokes, so any other order or any shared mode gives another selection.
        let strokes: [(SelectionMode, ToolModifiers, SelectionMode, [CGPoint])] = [
            (.add, [], .add, [CGPoint(x: 80, y: 80), CGPoint(x: 500, y: 80)]),
            (.subtract, [], .subtract, [CGPoint(x: 200, y: 40), CGPoint(x: 200, y: 130)]),
            (.subtract, [.option], .add, [CGPoint(x: 200, y: 90), CGPoint(x: 420, y: 250)]),
            (.intersect, [], .intersect, [CGPoint(x: 180, y: 85), CGPoint(x: 400, y: 85)]),
            (.intersect, [.shift], .add, [CGPoint(x: 560, y: 300)]),
            (.replace, [], .replace, [CGPoint(x: 100, y: 200), CGPoint(x: 400, y: 200)]),
            (.replace, [.shift, .option], .intersect, [CGPoint(x: 250, y: 120), CGPoint(x: 250, y: 260)]),
            (.add, [.option], .subtract, [CGPoint(x: 250, y: 200)]),
        ]
        for commandFinishesThem in [false, true] {
            let session = EditorSession(document: Document(size: size, background: nil), name: "Modes", app: AppModel())
            var expected: [GrayBuffer?] = [nil]
            for (setting, held, mode, path) in strokes {
                let diameter = mode == .subtract ? 20.0 : 60
                let tool = try selectBrush(setting, diameter: diameter, hardness: 0.6, in: session)
                paint(path, held, with: tool, in: session)
                #expect(tool.hasPendingState, "a large stroke is built off the main actor")
                let footprint = Self.footprint(path, diameter: diameter, hardness: 0.6, size: size)
                expected.append(Self.combine(footprint, with: expected.last?.map { Selection(mask: $0) }, mode: mode))
            }
            #expect(session.history.entries.count == 1, "the strokes were still being built")
            if commandFinishesThem { session.endPendingToolEdits() } else { try await waitForSelectionTool(session.activeTool) }
            #expect(session.history.entries.map(\.name).suffix(strokes.count) == Array(repeating: "Selection Brush", count: strokes.count))
            #expect(session.history.entries.count == strokes.count + 1)
            for (step, mask) in expected.enumerated().reversed() {
                let same = session.document.selection?.mask == mask
                #expect(same, "after stroke \(step) of \(strokes.count)")
                if step > 0 { session.undo() }
            }
        }
    }

    /// Delete pressed right after a stroke clears what the stroke selected, even on the only layer.
    @Test(arguments: SelectionMode.allCases)
    func deleteRightAfterABrushStrokeClearsItsPixels(_ mode: SelectionMode) throws {
        let size = IntSize(width: 300, height: 300)
        let session = EditorSession(document: Document(size: size, background: .white), name: "Delete", app: AppModel())
        session.setSelection(Selection(rect: IntRect(x: 100, y: 100, width: 150, height: 100), canvas: size), name: "Initial Selection")
        let tool = try selectBrush(mode, diameter: 80, in: session)
        paint([CGPoint(x: 100, y: 150)], with: tool, in: session)
        try #require(tool.hasPendingState)
        #expect(session.deleteSelectedPixelsIfPossible())
        #expect(session.document.layers.count == 1)
        func alpha(_ x: Int) -> Float? { session.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: x, y: 150)).w }
        // Left of the old selection, inside both, and in the old selection beyond the stroke.
        let cleared = [alpha(80), alpha(120), alpha(200)].map { $0 == 0 }
        let expected: [Bool] = switch mode {
        case .replace: [true, true, false]
        case .add: [true, true, true]
        case .subtract: [false, false, true]
        case .intersect: [false, true, false]
        }
        #expect(cleared == expected)
    }

    @Test(arguments: SelectionMode.allCases)
    func escapeAndToolChangesAbandonOnlyTheStrokeUnderThePointer(_ mode: SelectionMode) throws {
        let size = IntSize(width: 300, height: 300)
        let base = Selection(rect: IntRect(x: 100, y: 100, width: 100, height: 100), canvas: size)
        let session = EditorSession(document: Document(size: size, background: .white), name: "Escape", app: AppModel())
        session.setSelection(base, name: "Initial Selection")
        let tool = try selectBrush(mode, diameter: 80, in: session)
        let path = [CGPoint(x: 90, y: 150), CGPoint(x: 120, y: 150)]
        for released in [false, true] {
            if released { paint(path, with: tool, in: session) } else { tool.mouseDown(event(90, 150), session) }
            #expect(tool.hasPendingState)
            #expect(tool.keyDown(.escape, modifiers: [], session))
            #expect(!tool.hasPendingState && tool.overlay(session).isEmpty)
            #expect(session.document.selection?.mask == base.mask)
            #expect(session.history.entries.count == 2)
        }
        #expect(!tool.keyDown(.escape, modifiers: [], session), "Escape has nothing left to cancel")

        paint(path, with: tool, in: session)
        tool.mouseDown(event(250, 250), session)
        session.setActiveTool(.lasso)
        #expect(!tool.hasPendingState)
        let footprint = Self.footprint(path, diameter: 80, hardness: 1, size: size)
        #expect(session.document.selection?.mask == Self.combine(footprint, with: base, mode: mode))
        #expect(session.history.entries.count == 3)
    }

    /// A native CMYK document keeps its own options, so the brush's mode there is set and read separately.
    @Test(arguments: CMYKFormat.allCases)
    func brushModesWorkInNativeInk(_ format: CMYKFormat) throws {
        let size = IntSize(width: 64, height: 48)
        for (setting, strokes) in Self.strokeModes {
            for (held, mode) in zip(Self.keys, strokes) {
                let session = EditorSession(document: Document(size: size, inkFormat: format, profile: try .generic()),
                                            name: "Ink modes", app: AppModel())
                let base = Self.softSelection(size)
                session.setSelection(base, name: "Initial Selection")
                let ink = session.document.activeLayer?.inkRaster?.revision
                let tool = try selectBrush(setting, diameter: 11, hardness: 0.5, in: session)
                var e = inkEvent(14.5, 14.5, tool: tool, format: format, in: session)
                e.modifiers = held
                tool.mouseDown(e, session)
                tool.mouseUp(e, session)
                let footprint = Self.footprint([e.location], diameter: 11, hardness: 0.5, size: size)
                let same = session.document.selection?.mask == Self.combine(footprint, with: base, mode: mode)
                #expect(same, "\(setting) with keys \(held.rawValue) should paint \(mode)")
                #expect(session.document.activeLayer?.inkRaster?.revision == ink)
                #expect(session.app.toolOptions.selection.selectionBrushMode.rawValue == "add")
            }
        }
    }

    // MARK: Selection Brush options bar

    /// The bar offers the other tools' four buttons for the brush's own setting, says what the keys do and ends with
    /// Select and Mask.
    @Test(arguments: [ColorMode.rgb, .cmyk])
    func brushBarOffersTheFourModesAndSelectAndMask(_ colorMode: ColorMode) throws {
        let session = makeSession(mode: colorMode)
        let brush = select(.selectionBrush, in: session)
        session.options.selection.mode = .intersect
        let modes: [(title: String, mode: SelectionMode)] = [
            ("New selection", .replace), ("Add to selection (hold ⇧, or ⌥ in Subtract)", .add),
            ("Subtract from selection (hold ⌥)", .subtract), ("Intersect with selection (hold ⇧⌥)", .intersect),
        ]
        let bar = Bar(session)
        defer { bar.close() }
        #expect(bar.labels.contains("Selection mode"), "\(bar.labels)")
        #expect(bar.selected(modes.map(\.title)) == [modes[1].title], "Add is the brush's default")
        for (title, mode) in modes {
            #expect(bar.press(title), "no “\(title)” in \(bar.labels)")
            #expect(session.options.selection.selectionBrushMode.rawValue == mode.rawValue)
            #expect(session.options.selection.mode == .intersect, "the other tools keep their mode")
            #expect(bar.selected(modes.map(\.title)) == [title])
            #expect(bar.help(title) == title)
        }
        #expect(!bar.labels.contains("Mode"), "the buttons replace the menu: \(bar.labels)")

        #expect(bar.isEnabled("Select and Mask…") == false, "there is no selection to refine: \(bar.labels)")
        _ = try selectBrush(.add, in: session)
        paint([CGPoint(x: 20.5, y: 20.5)], with: brush, in: session)
        #expect(bar.isEnabled("Select and Mask…", settlingOn: true) == true)
        #expect(bar.press("Select and Mask…"))
        let opened = if case .selectAndMask? = session.activeDialog { true } else { false }
        #expect(opened)
    }

    @Test(arguments: [ToolID.rectangularMarquee, .ellipticalMarquee, .singleRowMarquee, .singleColumnMarquee, .lasso, .polygonalLasso,
                      .magneticLasso, .objectSelection, .quickSelection, .magicWand, .selectionBrush])
    func everySelectionToolOffersSelectAndMask(_ tool: ToolID) {
        let session = makeSession()
        _ = select(tool, in: session)
        let bar = Bar(session)
        defer { bar.close() }
        #expect(bar.isEnabled("Select and Mask…") == false, "\(bar.labels)")
    }

    /// The other tools' buttons still drive the shared setting and name their own keys.
    @Test func otherBarsKeepTheSharedMode() {
        let session = makeSession()
        _ = select(.lasso, in: session)
        let bar = Bar(session)
        defer { bar.close() }
        #expect(bar.press("Add to selection (hold ⇧)"), "\(bar.labels)")
        #expect(session.options.selection.mode == .add)
        #expect(bar.press("Subtract from selection (hold ⌥)"))
        #expect(session.options.selection.mode == .subtract)
        #expect(session.options.selection.selectionBrushMode.rawValue == "add")
    }

    // MARK: Support

    /// Sets the brush's options and returns the active brush. The mode goes through its persisted value.
    private func selectBrush(_ mode: SelectionMode, diameter: Double = 12, hardness: Double = 1,
                             in session: EditorSession) throws -> any Tool {
        let tool = session.activeToolID == .selectionBrush ? session.activeTool : select(.selectionBrush, in: session)
        session.options.selection.selectionBrushMode = try #require(SelectionBrushMode(rawValue: mode.rawValue),
                                                                    "the brush has no \(mode) mode")
        session.options.selection.selectionBrushDiameter = diameter
        session.options.selection.selectionBrushHardness = hardness
        return tool
    }

    /// One released stroke.
    private func paint(_ path: [CGPoint], _ held: ToolModifiers = [], with tool: any Tool, in session: EditorSession) {
        tool.mouseDown(ToolEvent(location: path[0], modifiers: held), session)
        for point in path.dropFirst() { tool.mouseDragged(ToolEvent(location: point, modifiers: held), session) }
        tool.mouseUp(ToolEvent(location: path[path.count - 1], modifiers: held), session)
    }

    /// Partial coverage that varies by pixel, so scaling shows.
    private static func softSelection(_ size: IntSize) -> Selection {
        var mask = GrayBuffer(size: size)
        for y in 8..<28 { for x in 6..<34 { mask[x, y] = UInt8(255 - (x * 7 + y * 5) % 200) } }
        return Selection(mask: mask)
    }

    /// The brush's coverage by definition: each pixel takes the falloff at its distance to the nearest segment.
    private static func footprint(_ path: [CGPoint], diameter: Double, hardness: Double, size: IntSize) -> GrayBuffer {
        var mask = GrayBuffer(size: size)
        let outer = diameter / 2 + 0.5, inner = max(0, diameter / 2 * hardness - 0.5)
        let segments = path.count == 1 ? [(path[0], path[0])] : Array(zip(path, path.dropFirst()))
        for y in 0..<size.height {
            for x in 0..<size.width {
                let p = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                let distance = segments.map { a, b in
                    let d = CGPoint(x: b.x - a.x, y: b.y - a.y), length = d.x * d.x + d.y * d.y
                    let t = length > 0 ? min(1, max(0, ((p.x - a.x) * d.x + (p.y - a.y) * d.y) / length)) : 0
                    return hypot(p.x - a.x - t * d.x, p.y - a.y - t * d.y)
                }.min() ?? .infinity
                mask[x, y] = UInt8((255 * min(1, max(0, (outer - distance) / (outer - inner)))).rounded())
            }
        }
        return mask
    }

    /// What every selection tool does with new coverage. Nil when no pixel is left.
    private static func combine(_ coverage: GrayBuffer, with base: Selection?, mode: SelectionMode) -> GrayBuffer? {
        var result = base ?? Selection(size: coverage.size)
        result.combine(Selection(mask: coverage), mode: mode)
        return result.isEmpty ? nil : result.mask
    }

    private func selectFixedSizeMarquee(_ id: ToolID, in session: EditorSession) -> any Tool {
        let tool = select(id, in: session)
        session.options.selection.marqueeStyle = .fixedSize
        session.options.selection.fixedWidth = 16
        session.options.selection.fixedHeight = 12
        return tool
    }

    private func previewBounds(_ tool: any Tool, in session: EditorSession) -> CGRect? {
        switch tool.overlay(session).first {
        case .rect(let rect, _)?: rect
        case .path(let path, _)?: path.boundingBoxOfPath
        default: nil
        }
    }

    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight) -> EditorSession {
        let app = AppModel()
        return app.createDocument(NewDocumentSpec(size: IntSize(width: 64, height: 48), background: .transparent,
                                                  colorMode: mode, bitDepth: depth))
    }

    private func select(_ id: ToolID, in session: EditorSession) -> any Tool {
        session.setActiveTool(id)
        #expect(session.activeToolID == id)
        return session.activeTool
    }

    private func event(_ x: Double, _ y: Double, _ modifiers: ToolModifiers = []) -> ToolEvent {
        ToolEvent(location: CGPoint(x: x, y: y), modifiers: modifiers)
    }

    private func inkEvent(_ x: Double, _ y: Double, tool: any Tool, format: CMYKFormat,
                          in session: EditorSession) -> ToolEvent {
        var e = event(x, y)
        e.input = CanvasGestureInput(tool: tool.id, format: format, context: session)
        return e
    }
}

@MainActor
func waitForSelectionTool(_ tool: any Tool) async throws {
    let deadline = ContinuousClock.now + .seconds(90)
    while tool.hasPendingState, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!tool.hasPendingState, "Selection work did not complete")
}
