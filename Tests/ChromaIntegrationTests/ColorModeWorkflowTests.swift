import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
import PrismColorCatalog
@testable import ChromaUI
import Testing

@MainActor
@Suite(.serialized) struct ColorModeWorkflowTests {
    @Test(arguments: [ColorMode.grayscale, .bitmap])
    func brushFillAndPasteConstrainColor(_ mode: ColorMode) async throws {
        let app = AppModel()
        let size = IntSize(width: 21, height: 21)
        let session = app.createDocument(NewDocumentSpec(size: size, background: .transparent,
                                                         colorMode: mode, bitDepth: mode.defaultDepth))
        let red = RGBA(r: 1, g: 0, b: 0)
        let green = RGBA(r: 0, g: 1, b: 0)
        app.foregroundColor = red
        app.backgroundColor = green
        #expect(session.foregroundColor == session.document.constrainInterfaceColor(red))
        #expect(session.backgroundColor == session.document.constrainInterfaceColor(green))

        let point = IntPoint(x: 10, y: 10)
        app.toolOptions.paint.brush.diameter = 5
        app.toolOptions.paint.brush.hardness = 1
        let brush = session.tool(for: .brush)
        let event = ToolEvent(location: CGPoint(x: 10.5, y: 10.5))
        brush.mouseDown(event, session)
        brush.mouseUp(event, session)
        session.endPendingToolEdits()
        try assertPixel(session, at: point, matching: session.document.constrainInterfaceColor(red))

        session.fillSelection(with: session.document.grayCodeFromInterface(green))
        try assertPixel(session, at: point, matching: session.document.constrainInterfaceColor(green))

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let image = PixelBuffer(width: 1, height: 1, fill: red)
        let png = try #require(DocumentIO.encodePNG(image, colorProfile: .sRGB))
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        session.viewport.center = point.cgPoint
        await session.paste(from: pasteboard)?.value
        try assertPixel(session, at: point, matching: session.document.constrainInterfaceColor(red))
        #expect(session.history.current.name == "Paste")
    }

    @Test(arguments: [BitDepth.eight, .sixteen])
    func theSamePickerRedPaintsAndStoresTheSameGray(_ depth: BitDepth) throws {
        let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            Issue.record("Missing Dot Gain 20%")
            return
        }
        let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        let app = AppModel()
        let size = IntSize(width: 24, height: 24)
        let session = app.createDocument(NewDocumentSpec(name: "Dot Gain", size: size, resolution: 72,
                                                         workingProfile: profile, background: .transparent,
                                                         colorMode: .grayscale, bitDepth: depth, pixelAspectRatio: .square))
        let pixelLayer = try #require(session.document.activeLayerID)
        let picked = RGBA(r: 1, g: 0, b: 0)
        app.foregroundColor = picked
        app.backgroundColor = picked
        let expected = session.foregroundColor
        #expect((expected.r * 255).rounded() == 107)
        let point = IntPoint(x: 8, y: 8)
        let start = ToolEvent(location: CGPoint(x: 8.5, y: 8.5))
        let end = ToolEvent(location: CGPoint(x: 20.5, y: 20.5))

        app.toolOptions.paint.brush.diameter = 5
        app.toolOptions.paint.brush.hardness = 1
        let brush = session.tool(for: .brush)
        brush.mouseDown(start, session)
        brush.mouseUp(start, session)
        session.endPendingToolEdits()
        try assertPixel(session, at: point, matching: expected)

        app.toolOptions.paint.gradientPreset = .custom
        app.toolOptions.paint.customGradient = .twoColor(picked, picked)
        app.toolOptions.paint.gradientDither = false
        let gradient = session.tool(for: .gradient)
        gradient.mouseDown(start, session)
        gradient.mouseDragged(end, session)
        gradient.mouseUp(end, session)
        session.endPendingToolEdits()
        try assertPixel(session, at: point, matching: expected)

        let entryCode = session.document.grayCodeFromInterface(picked)
        session.fillSelection(with: entryCode)
        try assertPixel(session, at: point, matching: expected)
        session.setSelection(Selection(rect: IntRect(x: 8, y: 8, width: 6, height: 6), canvas: size), name: "Select")
        session.clearSelectedPixels()
        session.strokeSelection(width: 2, color: entryCode, location: .inside)
        try assertPixel(session, at: point, matching: expected)
        session.setSelection(nil, name: "Deselect")

        session.runFilter(.clouds)
        try assertPixel(session, at: point, matching: expected)
        #expect(session.lastFilter == .clouds(foreground: expected, background: expected, seed: 1))

        session.resizeCanvas(to: IntSize(width: 26, height: 24), anchor: .topLeft, interfaceFill: picked)
        let extensionLayer = try #require(session.document.layers.first?.raster)
        #expect(abs(extensionLayer.pixel(atDocument: IntPoint(x: 25, y: 8)).x - expected.r) <= 1 / 255)

        let suite = "ChromaGrayColorTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let styleDefaults = LayerStyleDefaults(store: defaults)
        let styleEditor = LayerStyleEditor(session: session, layerID: pixelLayer, route: nil, defaults: styleDefaults)
        styleEditor.setEnabled(.colorOverlay, true)
        #expect(session.document.layer(pixelLayer)?.style?.colorOverlay?.color == expected)
        styleEditor.cancel()

        app.toolOptions.vector.fillEnabled = true
        app.toolOptions.vector.strokeEnabled = true
        app.toolOptions.vector.fillColor = picked
        app.toolOptions.vector.strokeColor = picked
        let shape = session.tool(for: .rectangle)
        shape.mouseDown(start, session)
        shape.mouseDragged(end, session)
        shape.mouseUp(end, session)
        session.endPendingToolEdits()
        guard case .shape(let content, _)? = session.document.activeLayer?.content else {
            Issue.record("The rectangle tool did not create a shape")
            return
        }
        #expect(content.fill == expected)
        #expect(content.stroke == expected)

        let type = session.tool(for: .text)
        type.mouseDown(start, session)
        type.mouseUp(start, session)
        guard case .text(let text, _)? = session.document.activeLayer?.content else {
            Issue.record("The type tool did not create a text layer")
            return
        }
        #expect(text.color == expected)
        type.cancelPending(session)
    }

    @Test func conversionUndoAndRedoPreserveAspectCorrection() throws {
        let app = AppModel()
        let size = IntSize(width: 19, height: 17)
        let green = RGBA(r: 0, g: 1, b: 0)
        let session = app.createDocument(NewDocumentSpec(size: size, background: .custom(green)))
        let ratio = PixelAspectRatio.presets[6]
        session.convertMode(to: .bitmap, depth: .sixteen)
        #expect(session.history.entries.count == 2)
        #expect(session.history.current.name == "Convert Mode")
        #expect(session.document.bitDepth == .one)
        try assertPixel(session, at: .zero, matching: .white)
        session.setPixelAspectRatio(ratio)
        #expect(session.history.entries.count == 2)
        #expect(session.viewport.pixelAspect == ratio.ratio)
        session.undo()
        #expect(session.document.colorMode == .rgb)
        #expect(session.document.pixelAspectRatio == ratio)
        try assertPixel(session, at: .zero, matching: green)
        session.redo()
        #expect(session.document.colorMode == .bitmap)
        #expect(session.document.pixelAspectRatio == ratio)
        try assertPixel(session, at: .zero, matching: .white)
    }

    private func assertPixel(_ session: EditorSession, at point: IntPoint, matching expected: RGBA) throws {
        let raster = try #require(session.document.activeLayer?.raster)
        let actual = raster.pixel(atDocument: point)
        #expect(actual.x == actual.y && actual.y == actual.z || session.document.colorMode == .rgb)
        for channel in 0..<4 { #expect(abs(actual[channel] - expected.premultiplied[channel]) <= 1 / 255) }
    }
}
