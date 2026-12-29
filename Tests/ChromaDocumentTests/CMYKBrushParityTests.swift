import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
import SwiftUI
import Testing
@testable import ChromaUI

@MainActor @Suite(.serialized) struct CMYKBrushParityTests {
    private static let size = IntSize(width: 120, height: 72)
    private nonisolated static let tools: [ToolID] = [.brush, .pencil, .eraser]

    private func session(_ format: CMYKFormat, native: Bool = true, mask: Bool = false,
                         maskFill: UInt8 = 160, plateFill: Bool = false, locks: LayerLocks = [], hidden: Bool = false,
                         size: IntSize? = nil) throws -> EditorSession {
        let size = size ?? Self.size
        var doc = native
            ? Document(size: size, inkFormat: format, profile: try .generic())
            : Document(size: size, pixelFormat: format == .cmyk16 ? .rgba16u : .rgba8)
        let id = try #require(doc.activeLayerID)
        let bounds = doc.bounds
        doc.updateLayer(id) { layer in
            if mask {
                var coverage = LayerMask(size: size, fill: maskFill)
                if format == .cmyk16 { coverage.promoteTo16Bit() }
                layer.mask = coverage
            }
            if plateFill { layer.withInks { $0.fill(bounds, with: .paper(format)) } }
            layer.locks = locks
            layer.isVisible = !hidden
        }
        let defaults = TestDefaults.make("cmyk-brush-parity")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        let editor = EditorSession(document: doc, name: "Brush parity", app: app, viewDefaults: defaults)
        editor.paintTarget = mask ? .mask : .pixels
        editor.foregroundColor = RGBA(r: 0.25, g: 0.25, b: 0.25)
        editor.backgroundColor = .black
        return editor
    }

    private func event(_ x: Int, _ y: Int, _ modifiers: ToolModifiers = [], tablet: Bool = false) -> ToolEvent {
        ToolEvent(location: CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5), pressure: 0.8,
                  tilt: tablet ? CGPoint(x: 0.5, y: -0.4) : .zero, modifiers: modifiers, isTablet: tablet)
    }

    private func stroke(_ editor: EditorSession, from first: ToolEvent, through drags: [ToolEvent] = [],
                        to end: ToolEvent? = nil) {
        let tool = editor.activeTool
        let input = editor.document.inkFormat.map { CanvasGestureInput(tool: tool.id, format: $0, context: editor) }
        func captured(_ event: ToolEvent) -> ToolEvent {
            var event = event
            event.input = input
            return event
        }
        tool.mouseDown(captured(first), editor)
        for drag in drags { tool.mouseDragged(captured(drag), editor) }
        tool.mouseUp(captured(end ?? first), editor)
    }

    private func maskCodes(_ editor: EditorSession) throws -> [UInt16] {
        let mask = try #require(editor.document.activeLayer?.mask)
        return (0..<Self.size.height).flatMap { y in
            (0..<Self.size.width).map { mask.code(atDocument: .init(x: $0, y: y)) }
        }
    }

    private func codes(_ editor: EditorSession, mask: Bool) throws -> [UInt16] {
        if mask { return try maskCodes(editor) }
        let inks = try #require(editor.document.activeLayer?.inkRaster)
        return (0..<Self.size.height).flatMap { y in
            (0..<Self.size.width).map { inks.sample(at: .init(x: $0, y: y)).alpha }
        }
    }

    private func configure(_ editor: EditorSession, _ tool: ToolID, _ settings: BrushSettings) {
        editor.setActiveTool(tool)
        switch tool {
        case .brush: editor.options.paint.brush = settings
        case .pencil: editor.options.paint.pencil = settings
        default: editor.options.paint.eraser = settings
        }
    }

    @Test(arguments: CMYKFormat.allCases, tools)
    func maskStrokeMatchesRGB(format: CMYKFormat, tool: ToolID) throws {
        let ink = try session(format, mask: true, locks: .transparency)
        let rgb = try session(format, native: false, mask: true, locks: .transparency)
        let original = try maskCodes(ink)
        var settings = BrushSettings(diameter: 14, hardness: 0.7)
        settings.blendMode = .multiply
        settings.flow = 0.36
        settings.opacity = 0.82
        settings.smoothing = 0.7
        settings.tiltControlsAngle = true
        settings.tiltControlsRoundness = true
        settings.pressureControlsOpacity = true
        for editor in [ink, rgb] {
            configure(editor, tool, settings)
            stroke(editor, from: event(15, 20, tablet: true), through: [event(44, 36, tablet: true), event(75, 22, tablet: true)],
                   to: event(105, 42, tablet: true))
            editor.endPendingToolEdits()
        }
        let actual = try maskCodes(ink), expected = try maskCodes(rgb)
        #expect(expected != original)
        let matchesRGB = actual == expected
        #expect(matchesRGB)
        #expect(ink.history.entries.count == 2)
        let platesUntouched = ink.document.activeLayer?.inkRaster?.revision == ink.history.entries.first?.document.activeLayer?.inkRaster?.revision
        #expect(platesUntouched)
        ink.undo()
        #expect(try maskCodes(ink) == original)
        ink.redo()
        #expect(try maskCodes(ink) == expected)
    }

    @Test(arguments: CMYKFormat.allCases)
    func stationaryAirbrushBuildsUpOnMask(format: CMYKFormat) async throws {
        for native in [true, false] {
            let editor = try session(format, native: native, mask: true, maskFill: 0)
            var settings = BrushSettings(diameter: 11, hardness: 1)
            settings.airbrush = true
            settings.flow = 0.25
            editor.foregroundColor = .white
            configure(editor, .brush, settings)
            let dab = event(20, 20)
            editor.activeTool.mouseDown(dab, editor)
            defer { editor.activeTool.cancelPending(editor) }
            #expect(await eventually {
                (editor.document.activeLayer?.mask?.code(atDocument: dab.pixel) ?? 0) > 32768
            })
            editor.activeTool.mouseUp(dab, editor)
            editor.endPendingToolEdits()
            #expect(editor.history.entries.count == 2)
        }
    }

    @Test(arguments: CMYKFormat.allCases, tools)
    func shiftClickUsesReleasedEndpoint(format: CMYKFormat, tool: ToolID) throws {
        for mask in [false, true] {
            let linked = try session(format, mask: mask, plateFill: tool == .eraser)
            let direct = try session(format, mask: mask, plateFill: tool == .eraser)
            let settings = BrushSettings(diameter: 9, hardness: 1, spacing: 0.12)
            for editor in [linked, direct] { configure(editor, tool, settings) }
            let start = event(12, 18), joint = event(26, 34)
            for editor in [linked, direct] {
                stroke(editor, from: start, to: joint)
            }
            stroke(linked, from: event(105, 34, .shift))
            stroke(direct, from: joint, to: event(105, 34, .shift))
            linked.endPendingToolEdits()
            direct.endPendingToolEdits()
            let actual = try codes(linked, mask: mask), reference = try codes(direct, mask: mask)
            // Compare across the second segment, where neither stroke overlaps the first.
            for y in 28..<41 {
                let span = (y * Self.size.width + 37)..<(y * Self.size.width + 114)
                #expect(actual[span] == reference[span])
            }
            let finalHistory = linked.history.current.id
            linked.undo()
            let undone = try codes(linked, mask: mask)
            #expect(undone[34 * Self.size.width + 70] != actual[34 * Self.size.width + 70])
            linked.redo()
            #expect(linked.history.current.id == finalHistory)
            #expect(try codes(linked, mask: mask) == actual)
        }
    }

    @Test(arguments: CMYKFormat.allCases, tools)
    func shiftDuringDragIgnoresOffAxisMotion(format: CMYKFormat, tool: ToolID) throws {
        for mask in [false, true] {
            let constrained = try session(format, mask: mask, plateFill: tool == .eraser)
            let reference = try session(format, mask: mask, plateFill: tool == .eraser)
            let settings = BrushSettings(diameter: 9, hardness: 1)
            for editor in [constrained, reference] { configure(editor, tool, settings) }
            let first = event(15, 25)
            stroke(constrained, from: first, through: [event(35, 25, .shift), event(64, 45, .shift)], to: event(105, 48, .shift))
            stroke(reference, from: first, through: [event(35, 25, .shift), event(64, 25, .shift)], to: event(105, 25, .shift))
            constrained.endPendingToolEdits()
            reference.endPendingToolEdits()
            let matchesDirectLine = try codes(constrained, mask: mask) == codes(reference, mask: mask)
            #expect(matchesDirectLine)
        }
    }

    /// The first movement picks the axis. Letting go of Shift hands the stroke back to the pointer,
    /// and pressing it again picks a new axis from there.
    @Test(arguments: [(true, false), (true, true), (false, true)], tools)
    func shiftLocksTheAxisOfTheFirstMovement(target: (native: Bool, mask: Bool), tool: ToolID) throws {
        let format = CMYKFormat.cmyk8
        func alphas(_ drags: [ToolEvent], to end: ToolEvent) throws -> [UInt16] {
            let editor = try session(format, native: target.native, mask: target.mask, plateFill: tool == .eraser && target.native)
            configure(editor, tool, BrushSettings(diameter: 9, hardness: 1))
            stroke(editor, from: event(60, 10), through: drags, to: end)
            editor.endPendingToolEdits()
            return try codes(editor, mask: target.mask)
        }
        let down = try alphas([event(62, 24, .shift), event(80, 40, .shift)], to: event(95, 60, .shift))
        let line = try alphas([event(60, 24, .shift), event(60, 40, .shift)], to: event(60, 60, .shift))
        let follows = down == line
        #expect(follows, "a mostly vertical movement keeps the column")

        let turned = try alphas([event(60, 24, .shift), event(60, 40), event(90, 42, .shift)], to: event(110, 60, .shift))
        let at = { (x: Int, y: Int) in turned[y * Self.size.width + x] }
        let untouched = at(2, 2)
        #expect(at(108, 40) != untouched, "the second axis is horizontal and runs from where Shift was released")
        #expect(at(110, 60) == untouched)
        #expect(at(60, 60) == untouched)

        let joined = try alphas([event(40, 20), event(20, 30), event(20, 50, .shift)], to: event(20, 60, .shift))
        #expect(joined[25 * Self.size.width + 30] != joined[2 * Self.size.width + 2], "the freehand part reaches the straight one")
    }

    /// Holding the pen still and pressing harder for a moment widens a straight stroke there.
    @Test func aStillPenPressedHarderWidensAStraightStroke() throws {
        let editor = try session(.cmyk8)
        var settings = BrushSettings(diameter: 30, hardness: 1)
        settings.pressureControlsSize = true
        configure(editor, .brush, settings)
        func pen(_ x: Int, _ pressure: Float) -> ToolEvent {
            ToolEvent(location: CGPoint(x: Double(x) + 0.5, y: 36.5), pressure: pressure, modifiers: .shift, isTablet: true)
        }
        stroke(editor, from: pen(40, 0.1), through: [pen(41, 0.1), pen(41, 1), pen(41, 0.1), pen(90, 0.1)], to: pen(91, 0.1))
        editor.endPendingToolEdits()
        let inks = try #require(editor.document.activeLayer?.inkRaster)
        #expect(inks.sample(at: IntPoint(x: 29, y: 36)).alpha > 0)
        #expect(inks.sample(at: IntPoint(x: 105, y: 36)).alpha == 0)
    }

    @Test func strokesOnTheMaskAndTheInksKeepTheirOrder() throws {
        let editor = try session(.cmyk8, mask: true)
        configure(editor, .brush, BrushSettings(diameter: 64, hardness: 1))
        for target in [PaintTarget.pixels, .mask, .pixels] {
            editor.paintTarget = target
            stroke(editor, from: event(20, 30))
        }
        editor.endPendingToolEdits()
        let steps = editor.history.entries.map(\.document.activeLayer)
        try #require(steps.count == 4)
        let inks = steps.map { $0?.inkRaster?.revision }, masks = steps.map { $0?.mask?.revision }
        #expect(inks[0] != inks[1] && masks[0] == masks[1])
        #expect(inks[1] == inks[2] && masks[1] != masks[2])
        #expect(inks[2] != inks[3] && masks[2] == masks[3])
    }

    /// Feather and density change how the mask covers, not what a stroke writes into it.
    @Test(arguments: CMYKFormat.allCases, [5.0, 250])
    func strokesOnAFeatheredMaskWriteTheSameSamples(format: CMYKFormat, feather: Double) throws {
        func painted(_ settings: MaskAdjustments) throws -> [UInt16] {
            let editor = try session(format, mask: true)
            let id = try #require(editor.document.activeLayerID)
            editor.perform("Mask settings") { $0.updateLayer(id) { $0.mask?.adjustments = settings } }
            configure(editor, .brush, BrushSettings(diameter: 24, hardness: 0.5))
            stroke(editor, from: event(10, 20), through: [event(50, 40)], to: event(70, 20))
            stroke(editor, from: event(110, 20, .shift))
            editor.endPendingToolEdits()
            #expect(editor.history.entries.count == 4)
            return try maskCodes(editor)
        }
        let same = try painted(MaskAdjustments(density: 0.6, feather: feather)) == painted(MaskAdjustments())
        #expect(same)
    }

    /// Escape gives up the stroke the pointer is drawing. One that was already let go stays.
    @Test func escapeKeepsTheReleasedMaskStroke() throws {
        let editor = try session(.cmyk8, mask: true)
        configure(editor, .brush, BrushSettings(diameter: 20, hardness: 1))
        let original = try maskCodes(editor)
        stroke(editor, from: event(20, 30))
        editor.activeTool.mouseDown(event(80, 30), editor)
        editor.activeTool.mouseDragged(event(95, 30), editor)
        #expect(editor.activeTool.keyDown(.escape, modifiers: [], editor))
        #expect(!editor.activeTool.hasPendingState)
        let codes = try maskCodes(editor), row = 30 * Self.size.width
        #expect(codes[row + 20] != original[row + 20])
        #expect(codes[row + 85] == original[row + 85])
        #expect(editor.history.entries.count == 2)
    }

    @Test func aStrokeOnAnotherLayerStartsFromThatLayersInks() throws {
        let editor = try session(.cmyk8)
        let first = try #require(editor.document.activeLayerID)
        editor.newLayer()
        let second = try #require(editor.document.activeLayerID)
        editor.selectLayer(first)
        configure(editor, .brush, BrushSettings(diameter: 64, hardness: 1))
        stroke(editor, from: event(20, 30))
        editor.selectLayer(second)
        stroke(editor, from: event(95, 30))
        editor.endPendingToolEdits()
        func alpha(_ id: LayerID, _ x: Int) -> UInt16? { editor.document.layer(id)?.inkRaster?.sample(at: IntPoint(x: x, y: 30)).alpha }
        #expect(alpha(first, 20) != 0)
        #expect(alpha(first, 95) == 0)
        #expect(alpha(second, 20) == 0)
        #expect(alpha(second, 95) != 0)
    }

    @Test(arguments: CMYKFormat.allCases)
    func lockedEraserUsesCapturedBackgroundWithoutChangingCoverage(format: CMYKFormat) throws {
        let editor = try session(format, locks: .transparency)
        let id = try #require(editor.document.activeLayerID)
        let p = event(16, 16), clear = event(17, 16)
        let foreground = CMYKSample(ink: [11, 42, 3, 25], alpha: format.maximum / 2)
        let hidden = CMYKSample(ink: [1, 9, 4, 99], alpha: 0)
        let background = CMYKSample(ink: [110, 60, 40, 10], alpha: format.maximum)
        editor.perform("Prepare locked inks") { doc in
            doc.updateLayer(id) { $0.withInks { raster in
                raster.edit(.init(x: 16, y: 16, width: 2, height: 1)) { point, _ in point == p.pixel ? foreground : hidden }
            } }
        }
        editor.setInk(background, target: .background)
        editor.setActiveTool(.eraser)
        editor.options.paint.eraserMode = .pencil
        editor.options.paint.eraser.diameter = 1
        let tool = editor.activeTool
        var down = p
        down.input = CanvasGestureInput(tool: tool.id, format: format, context: editor)
        editor.setInk(.black(format), target: .background)
        tool.mouseDown(down, editor)
        tool.mouseDragged(clear, editor)
        tool.mouseUp(clear, editor)
        editor.endPendingToolEdits()
        func sample(_ e: ToolEvent) -> CMYKSample? { editor.document.activeLayer?.inkRaster?.sample(at: e.pixel) }
        #expect(sample(p) == CMYKSample(ink: background.ink, alpha: foreground.alpha))
        #expect(sample(clear) == hidden)
        #expect(editor.app.colorPanel.recents.isEmpty, "erasing doesn't use a color")
        editor.undo()
        #expect(sample(p) == foreground)
        editor.redo()
        #expect(sample(p)?.ink == background.ink)
    }

    @Test(arguments: CMYKFormat.allCases)
    func maskOnlyOptionsDoNotBlockNormalPlatePaint(format: CMYKFormat) throws {
        let editor = try session(format, mask: true)
        var settings = BrushSettings(diameter: 7, hardness: 1)
        settings.blendMode = .screen
        settings.airbrush = true
        configure(editor, .brush, settings)
        editor.paintTarget = .pixels
        let point = event(35, 25)
        stroke(editor, from: point)
        editor.endPendingToolEdits()
        #expect(editor.document.activeLayer?.inkRaster?.sample(at: point.pixel) == .black(format))
        #expect(editor.options.paint.brush.blendMode == .screen)
        #expect(editor.options.paint.brush.airbrush)
    }

    @Test(arguments: CMYKFormat.allCases)
    func refusedMasksAndZeroFlowDoNotCreateHistory(format: CMYKFormat) throws {
        for (locks, hidden, flow): (LayerLocks, Bool, Double) in [(.pixels, false, 1), ([], true, 1), ([], false, 0)] {
            let editor = try session(format, mask: true, locks: locks, hidden: hidden)
            let baseline = try maskCodes(editor)
            let history = editor.history.current.id
            editor.options.paint.brush.flow = flow
            stroke(editor, from: event(18, 18), to: event(43, 31))
            editor.endPendingToolEdits()
            #expect(try maskCodes(editor) == baseline)
            #expect(editor.history.current.id == history)
        }
    }

    @Test(arguments: CMYKFormat.allCases)
    func maskBucketBlendsLikeRGB(format: CMYKFormat) throws {
        let native = try session(format, mask: true)
        let rgb = try session(format, native: false, mask: true)
        for editor in [native, rgb] {
            editor.setActiveTool(.paintBucket)
            editor.options.paint.fillBlendMode = .multiply
            editor.options.paint.fillOpacity = 0.65
            editor.options.paint.fillTolerance = 0
            editor.options.paint.fillSampleAllLayers = false
            stroke(editor, from: event(12, 20))
            editor.endPendingToolEdits()
        }
        let matchesRGB = try maskCodes(native) == maskCodes(rgb)
        #expect(matchesRGB)
    }

    @Test(arguments: [false, true])
    func queuedShiftStrokeLandsBeforeLayerCommand(mask: Bool) throws {
        let editor = try session(.cmyk16, mask: mask)
        let id = try #require(editor.document.activeLayerID)
        var settings = BrushSettings(diameter: 64, hardness: 1)
        configure(editor, .brush, settings)
        let initialHistory = editor.history.current.id
        stroke(editor, from: event(6, 18))
        settings.flow = 0
        configure(editor, .brush, settings)
        stroke(editor, from: event(6, 68))
        settings.flow = 1
        configure(editor, .brush, settings)
        stroke(editor, from: event(113, 18, .shift))
        #expect(editor.history.current.id == initialHistory, "enqueueing a stroke does not drain earlier work")
        editor.newLayer()
        try #require(editor.document.activeLayerID != id)
        // On the line from the first dot, and out of reach of a line from the stroke without flow.
        let point = IntPoint(x: 45, y: 2)
        let changed = editor.document.layer(id)
        if mask {
            #expect((changed?.mask?.code(atDocument: point) ?? 65535) < 160 * 257)
        } else {
            #expect(changed?.inkRaster?.sample(at: point) == .black(.cmyk16))
        }
        editor.undo()
        #expect(editor.document.activeLayerID == id)
        editor.undo()
        if mask {
            let restored = try #require(editor.document.activeLayer?.mask?.code(atDocument: point))
            #expect(restored == UInt16(160 * 257))
        } else {
            #expect(editor.document.activeLayer?.inkRaster?.sample(at: point) == .clear)
        }
        editor.redo()
        #expect(editor.history.current.name == "Brush Tool")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"), arguments: [false, true])
    func pointerDispatchCostAcrossCanvasSizes(mask: Bool) throws {
        let sizes = [IntSize(width: 1200, height: 900), IntSize(width: 6000, height: 4000)]
        let editors = try sizes.map { try session(.cmyk16, mask: mask, size: $0) }
        for editor in editors { configure(editor, .brush, BrushSettings(diameter: 96, hardness: 1)) }
        func measure(_ action: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            action()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        var times: [[Double]] = [[], []]
        for pair in 0..<12 {
            for index in pair.isMultiple(of: 2) ? [0, 1] : [1, 0] {
                let editor = editors[index]
                let start = event(160, 160), drag = event(220, 175, .shift), next = event(320, 160, .shift)
                let tool = editor.activeTool
                tool.mouseDown(start, editor)
                let dragging = measure { tool.mouseDragged(drag, editor) }
                tool.mouseUp(drag, editor)
                let nextDown = measure { tool.mouseDown(next, editor) }
                tool.mouseUp(next, editor)
                times[index].append(max(dragging, nextDown))
                editor.endPendingToolEdits()
                editor.undo()
                editor.undo()
            }
        }
        let medians = times.map { ($0.sorted()[5] + $0.sorted()[6]) / 2 }
        let target = mask ? "mask" : "plates"
        print("CMYK16 \(target) median slower event (Shift-drag or queued Shift-down) at \(sizes): \(medians) ms")
        #expect(medians.allSatisfy { $0 <= 1 })
        #expect(medians[1] - medians[0] < 0.15)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func optionsReflectThePaintTarget(scheme: ColorScheme) async throws {
        let editor = try session(.cmyk16, mask: true)
        editor.options.paint.brush.blendMode = .multiply
        editor.options.paint.brush.airbrush = true
        let panel = HostedPanel(OptionsBar().environment(editor).environment(editor.app).environment(\.colorScheme, scheme),
                                size: CGSize(width: 1400, height: 40))
        defer { panel.close() }
        func control(_ label: String) -> HostedPanel.Element? {
            panel.elements.first { $0.label == label && !$0.help.isEmpty }
        }
        #expect(control("Mode")?.isEnabled == true)
        try #require(control("Airbrush")?.isEnabled == true)
        editor.paintTarget = .pixels
        try #require(await eventually(step: panel.settle) { control("Airbrush")?.isEnabled == false })
        #expect(control("Mode")?.isEnabled == false)
        #expect(control("Mode")?.value == "Normal")
        #expect(control("Mode")?.help.contains("plates") == true)
        #expect(control("Airbrush")?.help.contains("plates") == true)
        #expect(control("Airbrush")?.value == "Off")
        editor.paintTarget = .mask
        try #require(await eventually(step: panel.settle) { control("Airbrush")?.isEnabled == true })
        #expect(control("Mode")?.value == "Multiply")
        editor.setActiveTool(.paintBucket)
        try #require(await eventually(step: panel.settle) { control("All Layers")?.isEnabled == false })
        #expect(control("Mode")?.isEnabled == true)
        #expect(control("All Layers")?.help.contains("layer mask") == true)
        editor.setActiveTool(.eyedropper)
        try #require(await eventually(step: panel.settle) { control("Sample All Layers")?.isEnabled == false })
        #expect(control("Sample Size")?.isEnabled == true)
        #expect(control("Sample All Layers")?.help.contains("layer mask") == true)
    }
}
