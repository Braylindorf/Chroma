import AppKit
import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// Select ▸ Color Range as a sheet over a real canvas: its eyedroppers get real clicks and drags.
/// The clicks go through the whole app and close any popover another suite has open, so each test runs in a process of
/// its own.
@Suite(.serialized) struct ColorRangeDialogTests {
    static let modes: [(PickedDepth, ColorMode)] = [(.eight, .rgb), (.sixteen, .rgb), (.thirtyTwo, .rgb),
                                                    (.eight, .grayscale), (.sixteen, .grayscale), (.eight, .lab), (.sixteen, .lab)]

    /// Click, plus, minus, Shift, Option and Invert, each one step that undoes and redoes.
    @Test(arguments: modes) func sampledColorsMakeTheSelection(_ depth: PickedDepth, _ mode: ColorMode) async {
        await #expect(processExitsWith: .success) { [depth = depth as PickedDepth, mode = mode as ColorMode] in
            try await ColorRangeDialogChecks().sampledColorsMakeTheSelection(depth, mode)
        }
    }

    @Test func aBitmapImageCanBeSampled() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().aBitmapImageCanBeSampled() }
    }

    @Test func addingStartsFromTheColorInUse() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().addingStartsFromTheColorInUse() }
    }

    @Test func aDragSamplesAlongTheWay() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().aDragSamplesAlongTheWay() }
    }

    @Test func picksAverageTheEyedroppersSampleSize() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().picksAverageTheEyedroppersSampleSize() }
    }

    @Test func clicksWithNothingToPickSayWhy() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().clicksWithNothingToPickSayWhy() }
    }

    /// The picture in the dialog shows the whole image, so a press there means the same place as on the canvas.
    @Test func thePictureInTheDialogCanBeClicked() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().thePictureInTheDialogCanBeClicked() }
    }

    @Test func theToolAndItsUnfinishedEditAreLeftAlone() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().theToolAndItsUnfinishedEditAreLeftAlone() }
    }

    @Test func aPickerTurnsOffInEveryWayItShould() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().aPickerTurnsOffInEveryWayItShould() }
    }

    @Test func everyControlHasANameAndHelp() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().everyControlHasANameAndHelp() }
    }
}

/// The dialog over a canvas of three colored blocks, shared with `ColorRangePreviewTests`.
@MainActor struct ColorRangeDialogChecks {
    static let size = IntSize(width: 12, height: 8)
    static let canvas = IntRect(size: size)
    static let red = IntRect(x: 1, y: 1, width: 2, height: 3), green = IntRect(x: 5, y: 1, width: 2, height: 3)
    static let blue = IntRect(x: 8, y: 4, width: 3, height: 2)
    static let clear = IntPoint(x: 11, y: 0)
    static let eyedroppers = ["Sample color", "Add color", "Remove color"]

    /// Three blocks of color on an even ground, with one transparent pixel. Grayscale uses each color's red. The codes
    /// have no exact byte, and the ground is nothing like the blocks.
    static func document(_ depth: PickedDepth = .eight, _ mode: ColorMode = .rgb) -> ChromaCore.Document {
        func words(_ p: IntPoint) -> SIMD4<UInt16> {
            if p == clear { return .zero }
            var c: SIMD3<UInt16> = red.contains(p) ? SIMD3(58_003, 12_007, 9001)
                : green.contains(p) ? SIMD3(20_011, 49_999, 15_013) : blue.contains(p) ? SIMD3(9001, 15_013, 60_013)
                : SIMD3(33_211, 33_391, 33_533)
            if mode == .grayscale { c = SIMD3(repeating: c.x) }
            return SIMD4(c.x, c.y, c.z, .max)
        }
        var raster = RasterContent(format: depth.format)
        if depth == .sixteen {
            raster.editExact16(in: canvas) { p, _ in words(p) }
        } else {
            let values = (0..<canvas.area).map { SIMD4<Float>(words(IntPoint(x: $0 % size.width, y: $0 / size.width))) / 65_535 }
            if depth == .thirtyTwo {
                raster.writeFloatPixels(values, in: canvas, selection: nil)
            } else {
                var buffer = PixelBuffer(size: size)
                for (i, value) in values.enumerated() { buffer.setPixel(i % size.width, i / size.width, value) }
                raster = RasterContent(buffer: buffer, format: .rgba8)
            }
        }
        let layer = Layer(name: "Image", content: .pixels(raster))
        var document = Document(size: size, pixelFormat: depth.format, layers: [layer])
        document.colorMode = mode
        document.setActiveLayer(layer.id)
        return document
    }

    func mask(_ rects: IntRect..., inverted: Bool = false) -> [UInt8] {
        (0..<Self.canvas.area).map { i in
            let p = IntPoint(x: i % Self.size.width, y: i / Self.size.width)
            return rects.contains { $0.contains(p) } != inverted ? 255 : 0
        }
    }

    func open(_ view: CanvasBesidePanel, fuzziness: String? = "0") async throws -> HostedPanel {
        let dialog = try await view.openDialog(.colorRange)
        #expect(await view.wait { dialog.button("OK")?.isEnabled == true && dialog.elements.contains { $0.label.hasPrefix("Selection preview") } })
        if let fuzziness { try #require(dialog.type(fuzziness, into: "Fuzziness")) }
        return dialog
    }

    func turnOn(_ label: String, _ dialog: HostedPanel) throws {
        if dialog.button(label)?.value != "On" { try #require(dialog.press(label), "\(label)") }
        #expect(dialog.button(label)?.value == "On", "\(label)")
    }

    func toggle(_ label: String, _ dialog: HostedPanel) {
        _ = (dialog.elements.first { $0.label == label && $0.role == .checkBox }?.node as AnyObject?)?.accessibilityPerformPress?()
        dialog.settle()
    }

    func press(_ label: String, _ dialog: HostedPanel, _ view: CanvasBesidePanel) async throws {
        try #require(dialog.press(label))
        #expect(await view.wait { view.session.activeDialog == nil && view.panel.window.attachedSheet == nil })
    }

    // MARK: Picking

    func sampledColorsMakeTheSelection(_ depth: PickedDepth, _ mode: ColorMode) async throws {
        let view = try CanvasBesidePanel(Self.document(depth, mode))
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        let colors = (session.foregroundColor, session.backgroundColor)
        let red = Self.red.origin, green = Self.green.origin, blue = Self.blue.origin
        let recipes: [(String, [UInt8], (HostedPanel) async throws -> Void)] = [
            ("a click replaces", mask(Self.green), { dialog in
                try turnOn("Sample color", dialog)
                view.click(red.x, red.y)
                view.click(green.x, green.y)
                #expect(await view.wait { dialog.shows("1 color") })
            }),
            ("plus and minus", mask(Self.red, Self.blue), { dialog in
                try turnOn("Sample color", dialog)
                view.click(red.x, red.y)
                try turnOn("Add color", dialog)
                view.click(green.x, green.y)
                view.click(blue.x, blue.y)
                try turnOn("Remove color", dialog)
                view.click(green.x, green.y)
                #expect(await view.wait { dialog.shows("2 colors, 1 removed") })
            }),
            ("Shift and Option", mask(Self.red, Self.blue), { dialog in
                try turnOn("Sample color", dialog)
                view.click(red.x, red.y)
                view.click(green.x, green.y, .shift)
                view.click(blue.x, blue.y, .shift)
                view.click(green.x, green.y, .option)
                #expect(await view.wait { dialog.shows("2 colors, 1 removed") })
            }),
            ("inverted", mask(Self.red, inverted: true), { dialog in
                try turnOn("Sample color", dialog)
                view.click(red.x, red.y)
                #expect(await view.wait { dialog.shows("1 color") })
                toggle("Invert", dialog)
                #expect(dialog.wait { dialog.elements.first { $0.label == "Invert" }?.isChecked == true })
            }),
        ]
        for (name, expected, recipe) in recipes {
            let steps = session.history.entries.count, before = session.document.selection
            let dialog = try await open(view)
            try await recipe(dialog)
            #expect(session.history.entries.count == steps && session.document.selection == before, "\(name): nothing until OK")
            try await press("OK", dialog, view)
            #expect(session.document.selection?.mask.data == expected, "\(name)")
            #expect(session.history.entries.count == steps + 1 && session.history.current.name == "Color Range", "\(name): one step")
            session.undo()
            #expect(session.document.selection == before, "\(name)")
            session.redo()
            #expect(session.document.selection?.mask.data == expected, "\(name)")
        }
        #expect(session.activeToolID == .polygonalLasso && session.pendingTool(for: .polygonalLasso) == nil)
        #expect(session.foregroundColor == colors.0 && session.backgroundColor == colors.1)
        #expect(view.toolTakesClick(3, 3), "the tool has the canvas back")
    }

    func aBitmapImageCanBeSampled() async throws {
        var buffer = PixelBuffer(size: Self.size)
        buffer.fill(.white)
        for y in Self.red.minY..<Self.red.maxY { for x in Self.red.minX..<Self.red.maxX { buffer.setPixel(x, y, SIMD4(0, 0, 0, 1)) } }
        var document = Document(size: Self.size, layers: [Layer.pixels("Image", buffer: buffer)])
        document.setActiveLayer(document.layers[0].id)
        document.convertColorMode(to: .bitmap, depth: .one)
        let view = try CanvasBesidePanel(document)
        defer { view.close() }
        let dialog = try await open(view)
        try turnOn("Sample color", dialog)
        view.click(Self.red.x, Self.red.y)
        #expect(await view.wait { dialog.shows("1 color") })
        try await press("OK", dialog, view)
        #expect(view.session.document.selection?.mask.data == mask(Self.red))
    }

    func addingStartsFromTheColorInUse() async throws {
        let view = try CanvasBesidePanel(Self.document(.sixteen))
        defer { view.close() }
        view.session.app.foregroundColor = RGBA(SIMD4<Float>(SIMD4(58_003, 12_007, 9001, 65_535)) / 65_535)
        let dialog = try await open(view)
        try turnOn("Add color", dialog)
        view.click(Self.blue.x, Self.blue.y)
        #expect(await view.wait { dialog.shows("2 colors") })
        try await press("OK", dialog, view)
        #expect(view.session.document.selection?.mask.data == mask(Self.red, Self.blue))
    }

    func aDragSamplesAlongTheWay() async throws {
        let view = try CanvasBesidePanel(Self.document())
        defer { view.close() }
        let session = view.session
        let dialog = try await open(view)
        func drag(_ points: [CGPoint], _ modifiers: NSEvent.ModifierFlags = []) {
            view.send(.leftMouseDown, at: points[0], modifiers)
            // Modifiers let go during the drag don't change what it does.
            for point in points.dropFirst() { view.send(.leftMouseDragged, at: point) }
            view.send(.leftMouseUp, at: points[points.count - 1])
        }
        try turnOn("Sample color", dialog)
        view.click(Self.blue.x, Self.blue.y)
        #expect(await view.wait { dialog.shows("1 color") })
        // From red, off the canvas and over the clear pixel, to green.
        let messages = session.statusMessageRevision
        drag([CGPoint(x: 1.5, y: 1.5), CGPoint(x: 1.5, y: -3), CGPoint(x: 11.5, y: 0.5), CGPoint(x: 5.5, y: 1.5)])
        #expect(await view.wait { dialog.shows("2 colors") }, "the blue one was replaced")
        #expect(session.statusMessageRevision == messages, "only a press says why it found nothing")
        drag([CGPoint(x: 5.5, y: 2.5), CGPoint(x: 8.5, y: 4.5)], .option)
        #expect(await view.wait { dialog.shows("1 color, 2 removed") })
        try await press("OK", dialog, view)
        #expect(session.document.selection?.mask.data == mask(Self.red))
    }

    func picksAverageTheEyedroppersSampleSize() async throws {
        var buffer = PixelBuffer(size: Self.size)
        buffer.fill(RGBA(white: 0.2))
        // Red is 0.2 in eight pixels and 1 in the middle one, which averages to 74 of 255.
        buffer.setPixel(5, 3, SIMD4(1, 0.2, 0.2, 1))
        buffer.setPixel(9, 6, SIMD4(74.0 / 255, 0.2, 0.2, 1))
        var document = Document(size: Self.size, pixelFormat: .rgba8, layers: [Layer.pixels("Image", buffer: buffer, format: .rgba8)])
        document.setActiveLayer(document.layers[0].id)
        let view = try CanvasBesidePanel(document)
        defer { view.close() }
        view.session.options.paint.eyedropperSampleSize = 3
        let dialog = try await open(view)
        try turnOn("Sample color", dialog)
        view.click(5, 3)
        #expect(await view.wait { dialog.shows("1 color") })
        try await press("OK", dialog, view)
        #expect(view.session.document.selection?.mask.data == mask(IntRect(x: 9, y: 6, width: 1, height: 1)))
    }

    func clicksWithNothingToPickSayWhy() async throws {
        let view = try CanvasBesidePanel(Self.document())
        defer { view.close() }
        let session = view.session
        let dialog = try await open(view)
        for label in Self.eyedroppers {
            try turnOn(label, dialog)
            for (point, reason) in [(CGPoint(x: -0.5, y: 4), "inside the image"), (CGPoint(x: Double(Self.clear.x) + 0.5, y: 0.5), "transparent")] {
                let messages = session.statusMessageRevision
                view.send(.leftMouseDown, at: point)
                view.send(.leftMouseUp, at: point)
                #expect(await view.wait { session.statusMessageRevision > messages }, "\(label)")
                #expect(session.statusMessage?.contains(reason) == true, "\(session.statusMessage ?? "")")
            }
            #expect(dialog.button(label)?.value == "On")
        }
        #expect(dialog.elements.contains { $0.label == "Foreground color" }, "the color in use hasn't changed")
        // With nothing to select there is nothing to confirm.
        let sampled = try #require(dialog.button("Sampled"))
        _ = (sampled.node as AnyObject).accessibilityPerformPress?()
        #expect(await view.wait { dialog.button("OK")?.isEnabled == false })
        #expect(dialog.button("OK")?.help == "Add a color with an eyedropper first.")
        try await press("Cancel", dialog, view)
        #expect(session.history.entries.count == 1 && session.document.selection == nil)
    }

    func thePictureInTheDialogCanBeClicked() async throws {
        // Clicks reach a control only in a window that acts as the one in front, which the sheet of a test can't be.
        let session = EditorSession(document: Self.document(), name: "Picture", app: AppModel())
        let dialog = HostedPanel(ColorRangeDialog().environment(session).environment(session.app), size: CGSize(width: 380, height: 460), hasKeyboard: true)
        defer { dialog.close() }
        func wait(_ done: () -> Bool) async -> Bool { await eventually(step: dialog.settle, done) }
        func picture() -> HostedPanel.Element? { dialog.elements.first { $0.label.hasPrefix("Selection preview") && $0.role == .image } }
        #expect(await wait { picture() != nil })
        try #require(dialog.type("0", into: "Fuzziness"))
        let frame = try #require(picture()?.frame)
        let scale = frame.width / 12
        #expect(abs(frame.height / 8 - scale) < 0.5, "the whole image, in proportion")
        func send(_ type: NSEvent.EventType, _ p: IntPoint, _ modifiers: NSEvent.ModifierFlags = []) {
            let screen = NSPoint(x: frame.midX + (Double(p.x) + 0.5 - 6) * scale, y: frame.midY - (Double(p.y) + 0.5 - 4) * scale)
            let event = NSEvent.mouseEvent(with: type, location: dialog.window.convertPoint(fromScreen: screen), modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: dialog.window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            // Through the queue, which makes it the app's current event. A gesture has its modifier keys only from there.
            NSApp.postEvent(event, atStart: false)
            while let next = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(next) }
            dialog.settle()
        }
        func click(_ p: IntPoint, _ modifiers: NSEvent.ModifierFlags = []) {
            send(.leftMouseDown, p, modifiers)
            send(.leftMouseUp, p, modifiers)
        }
        click(Self.red.origin)
        #expect(await wait { dialog.shows("1 color") }, "no eyedropper has to be on")
        send(.leftMouseDown, Self.green.origin, .shift)
        send(.leftMouseDragged, Self.blue.origin, .shift)
        send(.leftMouseUp, Self.blue.origin, .shift)
        #expect(await wait { dialog.shows("3 colors") })
        click(Self.green.origin, .option)
        #expect(await wait { dialog.shows("2 colors, 1 removed") })
        try turnOn("Remove color", dialog)
        click(Self.blue.origin)
        #expect(await wait { dialog.shows("1 color, 2 removed") }, "the eyedropper that is on decides")
        try #require(dialog.press("OK"))
        #expect(await wait { session.document.selection?.mask.data == mask(Self.red) })
        #expect(session.history.entries.count == 2)
    }

    func theToolAndItsUnfinishedEditAreLeftAlone() async throws {
        let view = try CanvasBesidePanel(Self.document())
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        view.click(2, 2)
        view.click(8, 2)
        try #require(session.pendingTool(for: .polygonalLasso) != nil)
        let outline = session.activeTool.overlay(session).count
        let dialog = try await open(view, fuzziness: nil)
        try turnOn("Sample color", dialog)
        view.click(Self.red.x, Self.red.y)
        view.click(Self.blue.x, Self.blue.y, .shift)
        #expect(await view.wait { dialog.shows("2 colors") })
        await view.pause()
        #expect(session.pendingTool(for: .polygonalLasso) != nil && session.activeTool.overlay(session).count == outline)
        try await press("Cancel", dialog, view)
        #expect(session.pendingTool(for: .polygonalLasso) != nil && session.activeTool.overlay(session).count == outline)
        #expect(session.history.entries.count == 1 && session.document.selection == nil)
    }

    func aPickerTurnsOffInEveryWayItShould() async throws {
        let view = try CanvasBesidePanel(Self.document())
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        let dialog = try await open(view)
        func on() -> [String] { Self.eyedroppers.filter { dialog.button($0)?.value == "On" } }
        #expect(on().isEmpty, "the canvas is the person's until they ask")
        for label in Self.eyedroppers {
            try turnOn(label, dialog)
            #expect(on() == [label])
        }
        try #require(dialog.press("Remove color"))
        #expect(on().isEmpty && session.canvasPicker == nil)
        try turnOn("Sample color", dialog)
        view.pressEscape(in: dialog.window)
        #expect(await view.wait { on().isEmpty })
        #expect(session.activeDialog != nil, "the first Escape is the eyedropper's")
        try turnOn("Add color", dialog)
        try await press("Cancel", dialog, view)
        #expect(session.canvasPicker == nil && view.toolTakesClick(3, 3))
    }

    func everyControlHasANameAndHelp() async throws {
        let view = try CanvasBesidePanel(Self.document())
        defer { view.close() }
        let dialog = try await open(view)
        for label in Self.eyedroppers {
            let button = try #require(dialog.button(label))
            #expect(button.isEnabled && button.value == "Off" && button.help.hasPrefix("Click or drag on the image"), "\(label)")
        }
        let invert = try #require(dialog.elements.first { $0.label == "Invert" })
        #expect(invert.role == .checkBox && !invert.help.isEmpty)
        let menu = try #require(dialog.elements.first { $0.label == "Canvas preview" && [.popUpButton, .menuButton].contains($0.role) })
        #expect(menu.isEnabled && !menu.help.isEmpty)
    }
}
