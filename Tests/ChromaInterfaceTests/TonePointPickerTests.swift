import AppKit
import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Auto, the black, gray and white point pickers, and Reset, in the Properties panel and the adjustment dialogs: real
/// clicks on a real canvas, read and pressed as an assistive app does.
/// The clicks go through the whole app and close any popover another suite has open, so each test runs in a process of
/// its own.
@Suite(.serialized) struct TonePointPickerTests {
    private static let layerCases: [(PickedDepth, ColorMode, AdjustmentKind)] =
        PickedDepth.allCases.flatMap { depth in [(depth, .rgb, .levels), (depth, .rgb, .curves)] }
        + [(.eight, .grayscale, .levels), (.sixteen, .grayscale, .curves), (.eight, .lab, .curves), (.sixteen, .lab, .levels)]

    @Test(arguments: layerCases)
    func aClickMakesTheColorBlackGrayOrWhite(_ depth: PickedDepth, _ mode: ColorMode, _ kind: AdjustmentKind) async {
        await #expect(processExitsWith: .success) { [depth = depth as PickedDepth, mode = mode as ColorMode, kind = kind as AdjustmentKind] in
            try await TonePointPickerChecks().aClickMakesTheColorBlackGrayOrWhite(depth, mode, kind)
        }
    }

    /// The color is read from below the adjustment, so a second pick of the same pixel has nothing to change, and one
    /// made after an undo starts from the undone settings.
    @Test func picksReadTheImageWithoutTheAdjustment() async {
        await #expect(processExitsWith: .success) {
            try await TonePointPickerChecks().picksReadTheImageWithoutTheAdjustment()
        }
    }

    /// However fast the clicks come, each is a step of its own.
    @Test func quickClicksAreAllApplied() async {
        await #expect(processExitsWith: .success) {
            try await TonePointPickerChecks().quickClicksAreAllApplied()
        }
    }

    @Test func picksAverageTheEyedroppersSampleSize() async {
        await #expect(processExitsWith: .success) {
            try await TonePointPickerChecks().picksAverageTheEyedroppersSampleSize()
        }
    }

    /// Picker controls use the unit range while an extended channel keeps its value in the composite.
    @Test(arguments: [AdjustmentKind.levels, .curves]) func whitePointPickerKeepsExtendedChannels(_ kind: AdjustmentKind) async {
        await #expect(processExitsWith: .success) { [kind = kind as AdjustmentKind] in
            try await TonePointPickerChecks().whitePointPickerKeepsExtendedChannels(kind)
        }
    }

    @Test func clicksWithNothingToPickSayWhy() async {
        await #expect(processExitsWith: .success) {
            try await TonePointPickerChecks().clicksWithNothingToPickSayWhy()
        }
    }

    /// Recording a change finishes whatever a tool holds, so a pick waits for the person to do that.
    @Test func anUnfinishedToolEditIsLeftAlone() async {
        await #expect(processExitsWith: .success) {
            try await TonePointPickerChecks().anUnfinishedToolEditIsLeftAlone()
        }
    }

    @Test func aPickerTurnsOffInEveryWayItShould() async {
        await #expect(processExitsWith: .success) {
            try await TonePointPickerChecks().aPickerTurnsOffInEveryWayItShould()
        }
    }

    @Test(arguments: [AdjustmentKind.levels, .curves], [PixelFormat.rgba8, .rgba16u])
    func autoStretchesTheImageBelowOnce(_ kind: AdjustmentKind, _ format: PixelFormat) async {
        await #expect(processExitsWith: .success) { [kind = kind as AdjustmentKind, format = format as PixelFormat] in
            try await TonePointPickerChecks().autoStretchesTheImageBelowOnce(kind, format)
        }
    }

    @Test func autoAndResetSayWhyTheyAreDisabled() async {
        await #expect(processExitsWith: .success) {
            try await TonePointPickerChecks().autoAndResetSayWhyTheyAreDisabled()
        }
    }

    @Test(arguments: [(PickedDepth.eight, AdjustmentKind.levels), (.sixteen, .curves), (.sixteen, .levels), (.thirtyTwo, .curves)])
    func dialogPicksReadTheLayersOwnPixels(_ depth: PickedDepth, _ kind: AdjustmentKind) async {
        await #expect(processExitsWith: .success) { [depth = depth as PickedDepth, kind = kind as AdjustmentKind] in
            try await TonePointPickerChecks().dialogPicksReadTheLayersOwnPixels(depth, kind)
        }
    }

    @Test(arguments: [false, true]) func dialogPicksAndAutoReadTheMask(word: Bool) async {
        await #expect(processExitsWith: .success) { [word = word as Bool] in
            try await TonePointPickerChecks().dialogPicksAndAutoReadTheMask(word: word)
        }
    }

    @Test(arguments: [AdjustmentKind.gradientMap, .posterize, .threshold])
    func resetRestoresTheDefaultsInOneStep(_ kind: AdjustmentKind) async {
        await #expect(processExitsWith: .success) { [kind = kind as AdjustmentKind] in
            try await TonePointPickerChecks().resetRestoresTheDefaultsInOneStep(kind)
        }
    }
}

enum PickedDepth: String, CaseIterable, Codable, Sendable {
    case eight, sixteen, thirtyTwo
    var format: PixelFormat { switch self { case .eight: .rgba8; case .sixteen: .rgba16u; case .thirtyTwo: .rgba32f } }
    /// One code of the depth. The 8-bit composite passes through half floats.
    var code: Float { switch self { case .eight: 1 / 255; case .sixteen: 1 / 65535; case .thirtyTwo: 1 / 65535 } }
}

@MainActor private struct TonePointPickerChecks {
    private static let size = IntSize(width: 12, height: 8)
    private static let black = IntPoint(x: 1, y: 1), gray = IntPoint(x: 5, y: 3), white = IntPoint(x: 9, y: 6)
    private static let clear = IntPoint(x: 11, y: 0)
    private static let words: [IntPoint: SIMD3<UInt16>] = [
        black: SIMD3(9001, 7333, 12007), gray: SIMD3(33211, 28123, 25007), white: SIMD3(58003, 60013, 52009),
    ]

    /// Three colors to pick on a mid-tone ground, with one transparent pixel. Grayscale uses each color's red.
    private static func raster(_ depth: PickedDepth, _ mode: ColorMode = .rgb) -> RasterContent {
        var raster = RasterContent(format: depth.format)
        func color(_ p: IntPoint) -> SIMD4<UInt16> {
            if p == clear { return .zero }
            var c = words[p] ?? SIMD3(30000, 30100, 30200)
            if mode == .grayscale { c = SIMD3(repeating: c.x) }
            return SIMD4(c.x, c.y, c.z, .max)
        }
        let area = IntRect(size: size)
        if depth == .sixteen {
            raster.editExact16(in: area) { p, _ in color(p) }
        } else {
            let values = (0..<area.area).map { SIMD4<Float>(color(IntPoint(x: $0 % size.width, y: $0 / size.width))) / 65535 }
            if depth == .thirtyTwo {
                raster.writeFloatPixels(values, in: area, selection: nil)
            } else {
                var buffer = PixelBuffer(size: size)
                for (index, value) in values.enumerated() { buffer.setPixel(index % size.width, index / size.width, value) }
                raster = RasterContent(buffer: buffer, format: .rgba8)
            }
        }
        return raster
    }

    private static func document(_ depth: PickedDepth = .eight, _ mode: ColorMode = .rgb, adjustment: Adjustment?) -> ChromaCore.Document {
        var layers = [Layer(name: "Image", content: .pixels(raster(depth, mode)))]
        if let adjustment { layers.append(Layer(name: "Adjustment", content: .adjustment(adjustment))) }
        var document = Document(size: size, pixelFormat: depth.format, layers: layers)
        document.colorMode = mode
        document.setActiveLayer(layers[layers.count - 1].id)
        return document
    }

    private func color(_ document: ChromaCore.Document, _ p: IntPoint) throws -> SIMD3<Float> {
        let c = try #require(try Compositor().meanCompositeColor(document, in: IntRect(origin: p, size: IntSize(width: 1, height: 1))))
        return SIMD3(c.r, c.g, c.b)
    }

    private func adjustment(_ session: EditorSession) throws -> Adjustment {
        guard case .adjustment(let adjustment)? = session.document.activeLayer?.content else {
            Issue.record("No adjustment layer"); throw CancellationError()
        }
        return adjustment
    }

    private static let pickers = ["Black point picker", "Gray point picker", "White point picker"]

    // MARK: Adjustment layers

    func aClickMakesTheColorBlackGrayOrWhite(_ depth: PickedDepth, _ mode: ColorMode, _ kind: AdjustmentKind) async throws {
        let view = try CanvasBesidePanel(Self.document(depth, mode, adjustment: kind.defaultValue))
        defer { view.close() }
        let session = view.session, panel = view.panel
        session.selectTool(.polygonalLasso)
        let colors = (session.foregroundColor, session.backgroundColor)
        let gray = mode != .grayscale
        #expect((panel.button("Gray point picker") != nil) == gray, "a grayscale image has nothing to balance")

        var states = [try adjustment(session)]
        let picks = [("Black point picker", Self.black, Float(0)), ("White point picker", Self.white, 1)]
            + (gray ? [("Gray point picker", Self.gray, .nan)] : [])
        for (label, point, target) in picks {
            let steps = session.history.entries.count
            try #require(panel.press(label), "\(label)")
            #expect(panel.button(label)?.value == "On")
            view.click(point.x, point.y)
            #expect(await view.wait { session.history.entries.count > steps }, "\(label)")
            await view.pause()
            #expect(session.history.entries.count == steps + 1, "one click, one step")
            let result = try color(session.document, point)
            if target.isNaN {
                #expect(result.max() - result.min() <= depth.code, "\(label): \(result)")
                #expect(result.max() > 0.2 && result.min() < 0.8)
            } else {
                #expect(abs(result.max() - target) <= depth.code && abs(result.min() - target) <= depth.code, "\(label): \(result)")
            }
            #expect(panel.button(label)?.value == "On", "the picker stays on")
            states.append(try adjustment(session))
        }
        // Gray left the end points alone.
        #expect(try color(session.document, Self.black).max() <= depth.code)
        #expect(try color(session.document, Self.white).min() >= 1 - depth.code)

        for state in states.dropLast().reversed() {
            session.undo()
            #expect(try adjustment(session) == state)
        }
        for state in states.dropFirst() {
            session.redo()
            #expect(try adjustment(session) == state)
        }
        #expect(session.activeToolID == .polygonalLasso && session.pendingTool(for: .polygonalLasso) == nil)
        #expect(session.document.selection == nil)
        #expect(session.foregroundColor == colors.0 && session.backgroundColor == colors.1)
    }

    func picksReadTheImageWithoutTheAdjustment() async throws {
        let view = try CanvasBesidePanel(Self.document(adjustment: .levels(LevelsParams())))
        defer { view.close() }
        let session = view.session
        try #require(view.panel.press("Black point picker"))
        view.click(Self.black.x, Self.black.y)
        #expect(await view.wait { session.history.entries.count == 2 })
        let first = try adjustment(session)
        view.click(Self.black.x, Self.black.y)
        await view.pause()
        #expect(session.history.entries.count == 2, "the same color again is no change")

        session.undo()
        try #require(view.panel.press("White point picker"))
        view.click(Self.white.x, Self.white.y)
        #expect(await view.wait { (try? adjustment(session)) != .levels(LevelsParams()) })
        guard case .levels(let levels) = try adjustment(session), case .levels(let blackLevels) = first else { return }
        #expect(levels.red.inputBlack == 0 && blackLevels.red.inputBlack > 0)
    }

    func quickClicksAreAllApplied() async throws {
        let view = try CanvasBesidePanel(Self.document(adjustment: .levels(LevelsParams())))
        defer { view.close() }
        let session = view.session
        try #require(view.panel.press("Black point picker"))
        // Each click is on another color than the one before it, so each changes the settings.
        let clicks = 30
        for click in 0..<clicks {
            let point = click.isMultiple(of: 2) ? Self.black : Self.gray
            view.click(point.x, point.y)
            try await Task.sleep(for: .milliseconds(click % 6))
        }
        #expect(await view.wait { session.history.entries.count == clicks + 1 }, "\(session.history.entries.count - 1) of \(clicks)")
        #expect(try color(session.document, Self.gray).max() <= 1 / 255)
    }

    func picksAverageTheEyedroppersSampleSize() async throws {
        var buffer = PixelBuffer(size: Self.size)
        buffer.fill(RGBA(white: 0.2))
        buffer.setPixel(5, 3, SIMD4(0.65, 0.65, 0.65, 1))
        buffer.setPixel(6, 3, .zero)
        var document = Self.document(adjustment: .levels(LevelsParams()))
        document.layers[0].content = .pixels(RasterContent(buffer: buffer, format: .rgba16f))
        let view = try CanvasBesidePanel(document)
        defer { view.close() }
        view.session.options.paint.eyedropperSampleSize = 3
        try #require(view.panel.press("Black point picker"))
        view.click(5, 3)
        #expect(await view.wait { view.session.history.entries.count == 2 })
        guard case .levels(let levels) = try adjustment(view.session) else { return }
        // Seven pixels of 0.2 and the one that was clicked. The transparent one has no color to add.
        #expect(abs(levels.red.inputBlack - (7 * 0.2 + 0.65) / 8) < 0.001)
    }

    func whitePointPickerKeepsExtendedChannels(_ kind: AdjustmentKind) async throws {
        var document = Self.document(.thirtyTwo, adjustment: kind.defaultValue)
        var raster = Self.raster(.thirtyTwo)
        raster.writeFloatPixels([SIMD4(4, 0.7, 0.6, 1)], in: IntRect(origin: Self.white, size: IntSize(width: 1, height: 1)), selection: nil)
        document.layers[0].content = .pixels(raster)
        document.layers[1].isVisible = false
        let view = try CanvasBesidePanel(document)
        defer { view.close() }
        let session = view.session
        try #require(view.panel.press("Black point picker"))
        let messages = session.statusMessageRevision
        view.click(Self.white.x, Self.white.y)
        #expect(await view.wait { session.statusMessageRevision > messages })
        #expect(session.statusMessage?.contains("too light") == true && session.history.entries.count == 1)
        // A hidden adjustment still has an image below it to read.
        try #require(view.panel.press("White point picker"))
        view.click(Self.white.x, Self.white.y)
        #expect(await view.wait { session.history.entries.count == 2 })
        session.document.updateLayer(session.document.layers[1].id) { $0.isVisible = true }
        let result = try color(session.document, Self.white)
        #expect(result.x == 4)
        #expect(abs(result.y - 1) <= 1 / 65535 && abs(result.z - 1) <= 1 / 65535, "\(result)")
    }

    func clicksWithNothingToPickSayWhy() async throws {
        let view = try CanvasBesidePanel(Self.document(adjustment: .levels(LevelsParams())))
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        try #require(view.panel.press("Black point picker"))
        for (point, reason) in [(CGPoint(x: -0.5, y: 4), "inside the image"), (CGPoint(x: Double(Self.clear.x) + 0.5, y: 0.5), "transparent")] {
            let messages = session.statusMessageRevision
            view.send(.leftMouseDown, at: point)
            view.send(.leftMouseUp, at: point)
            #expect(await view.wait { session.statusMessageRevision > messages })
            #expect(session.statusMessage?.contains(reason) == true, "\(session.statusMessage ?? "")")
        }
        #expect(session.history.entries.count == 1 && session.pendingTool(for: .polygonalLasso) == nil)
        #expect(view.panel.button("Black point picker")?.value == "On")
    }

    func anUnfinishedToolEditIsLeftAlone() async throws {
        let view = try CanvasBesidePanel(Self.document(adjustment: .levels(LevelsParams())))
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        view.click(2, 2)
        view.click(8, 2)
        try #require(session.pendingTool(for: .polygonalLasso) != nil)
        try #require(view.panel.press("Black point picker"))
        view.click(Self.black.x, Self.black.y)
        await view.pause()
        #expect(session.pendingTool(for: .polygonalLasso) != nil && session.history.entries.count == 1)
        #expect(session.statusMessage?.contains("Polygonal Lasso") == true)
    }

    func aPickerTurnsOffInEveryWayItShould() async throws {
        let view = try CanvasBesidePanel(Self.document(adjustment: .levels(LevelsParams())))
        defer { view.close() }
        let session = view.session, panel = view.panel
        session.app.activeSession = session
        session.selectTool(.polygonalLasso)
        func on() -> [String] { Self.pickers.filter { panel.button($0)?.value == "On" } }
        #expect(on().isEmpty)
        try #require(panel.press("Black point picker"))
        #expect(on() == ["Black point picker"])
        try #require(panel.press("Black point picker"))
        #expect(on().isEmpty && view.toolTakesClick(3, 3), "clicked again")
        try #require(panel.press("Black point picker"))
        try #require(panel.press("White point picker"))
        #expect(on() == ["White point picker"], "another one chosen")
        view.pressEscape()
        #expect(await view.wait { on().isEmpty } && view.toolTakesClick(3, 3), "Escape")
        try #require(panel.press("Gray point picker"))
        session.selectTool(.brush)
        #expect(await view.wait { on().isEmpty }, "the tool changed")
        session.selectTool(.polygonalLasso)
        #expect(view.toolTakesClick(3, 3))
        try #require(panel.press("Gray point picker"))
        session.app.activeSession = EditorSession(document: Document(size: Self.size), name: "Other", app: session.app)
        #expect(await view.wait { on().isEmpty }, "the document changed")
        session.app.activeSession = session
        #expect(view.toolTakesClick(3, 3))
        try #require(panel.press("Gray point picker"))
        view.editor.isShown = false
        #expect(await view.wait { panel.button("Gray point picker") == nil })
        await view.pause()
        #expect(view.toolTakesClick(3, 3), "the panel closed")
        view.editor.isShown = true
        #expect(await view.wait { panel.button("Gray point picker")?.value == "Off" })
        try #require(panel.press("Gray point picker"))
        session.selectLayer(session.document.layers[0].id)
        #expect(await view.wait { panel.button("Gray point picker") == nil })
        #expect(view.toolTakesClick(3, 3), "the layer changed")
        #expect(session.history.entries.count == 1)
    }

    // MARK: Auto

    func autoStretchesTheImageBelowOnce(_ kind: AdjustmentKind, _ format: PixelFormat) async throws {
        let size = IntSize(width: 64, height: 32)
        var buffer = PixelBuffer(size: size)
        for y in 0..<size.height { for x in 0..<size.width {
            let v = Float(51 + x * 2) / 255
            buffer.setPixel(x, y, SIMD4(v, v, v, 1))
        } }
        // A stray pixel at each end: less than 0.1% of 2048.
        buffer.setPixel(0, 0, SIMD4(0, 0, 0, 1))
        buffer.setPixel(1, 0, SIMD4(1, 1, 1, 1))
        let layers = [Layer.pixels("Ramp", buffer: buffer, format: format), Layer(name: "Adjustment", content: .adjustment(kind.defaultValue))]
        var document = Document(size: size, pixelFormat: format, layers: layers)
        document.setActiveLayer(layers[1].id)
        let view = try CanvasBesidePanel(document)
        defer { view.close() }
        let session = view.session, panel = view.panel
        #expect(await view.wait { panel.button("Auto")?.isEnabled == true })
        try #require(panel.press("Auto"))
        #expect(session.history.entries.count == 2)
        let result = try adjustment(session)
        let points: (Float, Float)
        switch result {
        case .levels(let p): points = (p.rgb.inputBlack, p.rgb.inputWhite)
        case .curves(let p):
            #expect(p.rgb.count == 2 && p.rgb[0].y == 0 && p.rgb[1].y == 1)
            points = (p.rgb[0].x, p.rgb[p.rgb.count - 1].x)
        default: Issue.record("\(result)"); return
        }
        #expect(abs(points.0 - 51 / 255) <= 1.01 / 255 && abs(points.1 - 177 / 255) <= 1.01 / 255, "\(points)")
        // The histogram is of the image going in, so pressing it again finds the same points.
        await view.pause()
        try? await Task.sleep(for: .milliseconds(300))
        await view.pause()
        _ = panel.press("Auto")
        #expect(try adjustment(session) == result && session.history.entries.count == 2)
        session.undo()
        #expect(try adjustment(session) == kind.defaultValue)
        session.redo()
        #expect(try adjustment(session) == result)
        try #require(panel.press("Reset"))
        #expect(try adjustment(session) == kind.defaultValue && session.history.entries.count == 3)
    }

    func autoAndResetSayWhyTheyAreDisabled() async throws {
        var buffer = PixelBuffer(size: Self.size)
        buffer.fill(RGBA(r: 0.2, g: 0.4, b: 0.6))
        for (name, pixels, reason) in [("flat", buffer, "same tone"), ("empty", PixelBuffer(size: Self.size), "no pixels")] {
            for kind in [AdjustmentKind.levels, .curves] {
                var document = Self.document(adjustment: kind.defaultValue)
                document.layers[0].content = .pixels(RasterContent(buffer: pixels, format: .rgba8))
                let view = try CanvasBesidePanel(document)
                defer { view.close() }
                #expect(await view.wait { view.panel.button("Auto")?.help.contains(reason) == true }, "\(name): \(view.panel.button("Auto")?.help ?? "")")
                #expect(view.panel.button("Auto")?.isEnabled == false)
                let reset = try #require(view.panel.button("Reset"))
                #expect(!reset.isEnabled && !reset.help.isEmpty)
                for label in Self.pickers {
                    let picker = try #require(view.panel.button(label))
                    #expect(picker.isEnabled && picker.value == "Off" && picker.help.hasPrefix("Click the image"), "\(label)")
                }
            }
        }
    }

    // MARK: Dialogs

    func dialogPicksReadTheLayersOwnPixels(_ depth: PickedDepth, _ kind: AdjustmentKind) async throws {
        var document = Self.document(depth, adjustment: nil)
        // What covers the layer isn't what the dialog changes.
        var cover = PixelBuffer(size: Self.size)
        cover.fill(RGBA(r: 0.9, g: 0.1, b: 0.1))
        document.layers.append(Layer.pixels("Cover", buffer: cover, format: depth.format))
        let view = try CanvasBesidePanel(document)
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        let original = try #require(session.document.activeLayer?.raster)
        let dialog = try await view.openDialog(.adjustment(kind))
        for (label, point) in [("Black point picker", Self.black), ("White point picker", Self.white), ("Gray point picker", Self.gray)] {
            #expect(dialog.wait { dialog.button(label) != nil })
            try #require(dialog.press(label))
            let before = session.document.activeLayer?.raster?.pixel(atDocument: point)
            view.click(point.x, point.y)
            #expect(await view.wait { session.document.activeLayer?.raster?.pixel(atDocument: point) != before }, "\(label) previews")
            #expect(session.history.entries.count == 1, "the dialog holds its changes until OK")
            #expect(dialog.button(label)?.value == "On")
        }
        // Escape turns the picker off. The dialog stays.
        view.pressEscape(in: dialog.window)
        await view.pause()
        #expect(session.activeDialog != nil)
        #expect(dialog.button("Gray point picker")?.value == "Off")
        try #require(dialog.press("OK"))
        #expect(await view.wait { session.activeDialog == nil && view.panel.window.attachedSheet == nil })
        #expect(session.history.entries.count == 2 && session.history.current.name == kind.displayName)
        let raster = try #require(session.document.activeLayer?.raster)
        func straight(_ p: IntPoint) -> SIMD4<Float> {
            raster.meanExact16Pixel(in: IntRect(origin: p, size: IntSize(width: 1, height: 1))).map { SIMD4<Float>($0 / 65535) } ?? raster.pixel(atDocument: p)
        }
        let black = straight(Self.black), white = straight(Self.white), gray = straight(Self.gray)
        let code = depth.code
        #expect(max(black.x, black.y, black.z) <= code && min(white.x, white.y, white.z) >= 1 - code)
        #expect(max(gray.x, gray.y, gray.z) - min(gray.x, gray.y, gray.z) <= code, "\(gray)")
        #expect(session.pendingTool(for: .polygonalLasso) == nil && session.document.selection == nil)
        session.undo()
        let restored = try #require(session.document.activeLayer?.raster)
        #expect([Self.black, Self.gray, Self.white].allSatisfy { restored.pixel(atDocument: $0) == original.pixel(atDocument: $0) })
        session.redo()
        #expect(session.document.activeLayer?.raster?.pixel(atDocument: Self.gray) == raster.pixel(atDocument: Self.gray))
    }

    func dialogPicksAndAutoReadTheMask(word: Bool) async throws {
        var document = Self.document(word ? .sixteen : .eight, adjustment: nil)
        var mask = LayerMask(size: Self.size, fill: 120)
        mask.buffer[Self.black.x, Self.black.y] = 31
        mask.buffer[Self.white.x, Self.white.y] = 211
        if word {
            mask.promoteTo16Bit()
            mask.wordBuffer?.data[Self.black.y * Self.size.width + Self.black.x] = 8111
        }
        document.layers[0].mask = mask
        let view = try CanvasBesidePanel(document)
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        session.paintTarget = .mask
        let dialog = try await view.openDialog(.adjustment(.levels))
        #expect(dialog.wait { dialog.button("Black point picker") != nil })
        #expect(dialog.button("Gray point picker") == nil, "a mask has one channel")
        #expect(await view.wait { dialog.button("Auto")?.isEnabled == true })
        func code(_ p: IntPoint) -> UInt16? { session.document.activeLayer?.mask?.code(atDocument: p) }

        try #require(dialog.press("Black point picker"))
        view.click(Self.black.x, Self.black.y)
        #expect(await view.wait { code(Self.black) == 0 })
        try #require(dialog.press("White point picker"))
        view.click(Self.white.x, Self.white.y)
        #expect(await view.wait { code(Self.white) == .max })
        let picked = code(Self.gray)
        // The mask's two extremes are over 0.1% of it, so Auto finds the same points.
        try #require(dialog.press("Reset"))
        #expect(await view.wait { code(Self.black) == mask.code(atDocument: Self.black) })
        try #require(dialog.press("Auto"))
        #expect(await view.wait { code(Self.black) ?? .max <= 257 && code(Self.white) == .max })
        #expect(abs(Int(code(Self.gray) ?? 0) - Int(picked ?? 0)) <= 2 * 257)
        try #require(dialog.press("Cancel"))
        #expect(await view.wait { session.activeDialog == nil && view.panel.window.attachedSheet == nil })
        #expect(code(Self.black) == mask.code(atDocument: Self.black) && session.history.entries.count == 1)
        #expect(view.toolTakesClick(3, 3), "the picker went with its dialog")
    }

    // MARK: Reset

    func resetRestoresTheDefaultsInOneStep(_ kind: AdjustmentKind) throws {
        var map = GradientMapParams()
        map.reverse = true
        let changed: Adjustment = switch kind {
        case .gradientMap: .gradientMap(map)
        case .posterize: .posterize(levels: 9)
        default: .threshold(level: 0.25)
        }
        let view = try CanvasBesidePanel(Self.document(adjustment: changed))
        defer { view.close() }
        let session = view.session, panel = view.panel
        #expect(panel.button("Reset")?.isEnabled == true && panel.button("Reset")?.help.isEmpty == false)
        try #require(panel.press("Reset"))
        #expect(try adjustment(session) == kind.defaultValue && session.history.entries.count == 2)
        #expect(panel.wait { panel.button("Reset")?.isEnabled == false })
        #expect(panel.button("Reset")?.help.isEmpty == false)
        session.undo()
        #expect(try adjustment(session) == changed)
        #expect(panel.wait { panel.button("Reset")?.isEnabled == true })
    }
}
