import AppKit
import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import SwiftUI
import Testing

/// The Refine Edge brush in Select and Mask, painted with real mouse events, and its strokes through every output.
@MainActor
@Suite(.serialized) struct SelectAndMaskBrushTests {
    private let size = IntSize(width: 160, height: 120)
    /// Below this the subject's edge is hard and two pixels past the selection.
    private let hardEdge = IntRect(x: 0, y: 64, width: 160, height: 56)

    /// A bright subject left of x = 60 with fine bright lines running out of it above y = 56.
    private func coverage(_ x: Int, _ y: Int) -> Float {
        x < 60 ? 1 : (y < 56 && x < 130 ? max(0, 1 - abs(Float(y % 9) - 4) / 2) : 0)
    }

    /// The subject and the background mix as light does, encoded for an sRGB-like curve.
    private func tone(_ coverage: Float) -> Float { 1.055 * pow(0.06 + 0.74 * coverage, 1 / 2.4) - 0.055 }

    private func document(_ mode: ColorMode, _ format: PixelFormat) -> ChromaCore.Document {
        var raster = RasterContent(format: format)
        let values = (0..<size.area).map { i -> SIMD4<Float> in
            let value = tone(coverage(i % size.width, i / size.width))
            return SIMD4(value, value, value, 1)
        }
        if format == .rgba16u {
            raster.editExact16(in: IntRect(size: size)) { p, _ in Exact16.encodeAssociated(values[p.y * size.width + p.x]) }
        } else if format == .rgba32f {
            values.withUnsafeBufferPointer { raster.writeFloatPixels($0, stride: size.width, in: IntRect(size: size)) }
        } else {
            var buffer = PixelBuffer(size: size)
            for (i, value) in values.enumerated() { buffer.setPixel(i % size.width, i / size.width, value) }
            raster.write(buffer, atDocument: .zero)
        }
        let layer = Layer(name: "Photo", content: .pixels(raster))
        var document = ChromaCore.Document(size: size, workingProfile: mode == .grayscale ? .genericGray() : .sRGB,
                                           pixelFormat: format, layers: [layer])
        document.colorMode = mode
        document.setActiveLayer(layer.id)
        document.selection = Selection(rect: IntRect(x: 0, y: 0, width: 58, height: size.height), canvas: size)
        return document
    }

    private func inkDocument(_ format: CMYKFormat) throws -> ChromaCore.Document {
        let top = format == .cmyk8 ? UInt16(255) : UInt16.max
        var raster = CMYKRaster(format: format)
        raster.edit(IntRect(size: size)) { p, _ in
            CMYKSample(ink: SIMD4(0, 0, 0, UInt16((Float(top) * (0.05 + 0.9 * (1 - coverage(p.x, p.y)))).rounded())), alpha: top)
        }
        var document = try ChromaCore.Document(size: size, inkFormat: format, profile: CMYKProfile.generic())
        let layer = Layer(name: "Ink", content: .inks(raster))
        document.layers = [layer]
        document.setActiveLayer(layer.id)
        document.selection = Selection(rect: IntRect(x: 0, y: 0, width: 58, height: size.height), canvas: size)
        return document
    }

    private func makeSession(_ document: ChromaCore.Document) -> EditorSession {
        _ = NSApplication.shared
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("select-and-mask-brush")), files: [])
        return EditorSession(document: document, name: "Brush", app: app)
    }

    private let overTheLines = SelectionEdgeStroke(points: [CGPoint(x: 60, y: 14), CGPoint(x: 130, y: 14), CGPoint(x: 130, y: 42),
                                                            CGPoint(x: 60, y: 42)], diameter: 34)

    /// A mask's coverage, whichever depth holds it.
    private func bytes(_ mask: LayerMask) -> GrayBuffer {
        var result = GrayBuffer(size: size)
        for y in 0..<size.height { for x in 0..<size.width { result[x, y] = mask.value(atDocument: IntPoint(x: x, y: y)) } }
        return result
    }

    /// The mean difference from the subject over the lines.
    private func error(_ mask: GrayBuffer) -> Float {
        var sum: Float = 0
        for y in 0..<54 { for x in 62..<128 { sum += abs(mask.value(x, y) - coverage(x, y)) } }
        return sum / Float(54 * 66)
    }

    private func check(_ mask: GrayBuffer, against start: Selection) {
        #expect(error(start.mask) > 0.2)
        #expect(error(mask) < 0.04, "off by \(error(mask))")
        expectHardEdge(mask, of: start)
    }
    private func expectHardEdge(_ mask: GrayBuffer, of start: Selection) {
        let kept = mask.cropped(to: hardEdge) == start.mask.cropped(to: hardEdge)
        #expect(kept, "the hard edge keeps its bytes")
    }

    // MARK: Outputs

    @Test(arguments: [(ColorMode.rgb, PixelFormat.rgba8), (.rgb, .rgba16u), (.rgb, .rgba32f), (.grayscale, .rgba8), (.grayscale, .rgba16u),
                      (.grayscale, .rgba32f), (.lab, .rgba8), (.lab, .rgba16u)])
    func strokesReachEveryOutput(mode: ColorMode, format: PixelFormat) async throws {
        for output in SelectAndMaskOutput.allCases {
            let s = makeSession(document(mode, format))
            let start = try #require(s.document.selection), source = try #require(s.document.activeLayer)
            let applied = await s.applySelectAndMaskInBackground(SelectionRefinement(), strokes: SelectionEdgeStrokes([overTheLines]),
                                                                 output: output, amount: output.copiesLayer ? 1 : 0)
            try #require(applied, "\(s.statusMessage ?? "")")
            #expect(s.history.currentIndex == 1)
            switch output {
            case .selection: check(try #require(s.document.selection).mask, against: start)
            case .layerMask, .newLayerWithMask: check(bytes(try #require(s.document.activeLayer?.mask)), against: start)
            case .newLayer:
                let raster = try #require(s.document.activeLayer?.raster)
                #expect(raster.surface.format == format)
                #expect(raster.pixel(atDocument: IntPoint(x: 100, y: 4)).w == 1 && raster.pixel(atDocument: IntPoint(x: 100, y: 9)).w < 0.05)
                #expect(raster.pixel(atDocument: IntPoint(x: 58, y: 90)).w == 0)
            }
            s.undo()
            #expect(s.document.selection == start && s.document.activeLayerID == source.id)
            s.redo()
            #expect(s.history.currentIndex == 1)
        }
    }

    @Test(arguments: [CMYKFormat.cmyk8, .cmyk16])
    func strokesRefineNativeInks(format: CMYKFormat) async throws {
        for output in [SelectAndMaskOutput.selection, .layerMask, .newLayerWithMask] {
            let s = makeSession(try inkDocument(format))
            let start = try #require(s.document.selection)
            let applied = await s.applySelectAndMaskInBackground(SelectionRefinement(), strokes: SelectionEdgeStrokes([overTheLines]),
                                                                 output: output, amount: output.copiesLayer ? 1 : 0)
            try #require(applied, "\(s.statusMessage ?? "")")
            let mask = try #require(output == .selection ? s.document.selection?.mask : s.document.activeLayer?.mask.map(bytes))
            #expect(error(mask) < 0.12, "off by \(error(mask))")
            expectHardEdge(mask, of: start)
            if output == .newLayerWithMask { #expect(s.document.activeLayer?.inkRaster?.format == format) }
        }
    }

    @Test func lockedHiddenAndAdjustmentLayersKeepTheirRules() async throws {
        var document = document(.rgb, .rgba8)
        let id = try #require(document.activeLayerID)
        document.updateLayer(id) { $0.isVisible = false; $0.locks = .all }
        let s = makeSession(document)
        let strokes = SelectionEdgeStrokes([overTheLines])
        let locked = await s.applySelectAndMaskInBackground(SelectionRefinement(), strokes: strokes, output: .layerMask)
        #expect(!locked && s.statusMessage == "“Photo” is locked." && !s.history.canUndo)
        // A layer output reads its own layer, shown or not.
        let copied = await s.applySelectAndMaskInBackground(SelectionRefinement(), strokes: strokes, output: .newLayerWithMask)
        #expect(copied)
        check(bytes(try #require(s.document.activeLayer?.mask)), against: try #require(document.selection))

        let t = makeSession(document)
        t.modifyWithoutHistory { d in
            let adjustment = Layer(name: "Invert", content: .adjustment(.invert))
            d.insert(adjustment, above: id)
            d.setActiveLayer(adjustment.id)
        }
        let refused = await t.applySelectAndMaskInBackground(SelectionRefinement(), strokes: strokes, output: .layerMask)
        #expect(!refused && t.statusMessage == "Edge detection needs a layer with an image." && !t.history.canUndo)
    }

    @Test func aRunningOutputCanBeCancelled() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        let work = try #require(s.startSelectAndMask(SelectionRefinement(), strokes: SelectionEdgeStrokes([overTheLines]), output: .layerMask))
        work.cancel()
        let applied = await work.value
        #expect(!applied && !s.history.canUndo)
    }

    // MARK: Preview pictures

    /// The overview shown first is the refinement of the reduced mask, and the sharper picture at full size is the output.
    @Test(arguments: [false, true])
    func previewAndOutputAgree(painted: Bool) async throws {
        let big = IntSize(width: 1200, height: 900)
        var document = ChromaCore.Document(size: big, pixelFormat: .rgba8, layers: [])
        var buffer = PixelBuffer(size: big)
        for y in 0..<big.height {
            for x in 0..<big.width {
                let value = tone(coverage(x - 500, y % 120))
                buffer.setPixel(x, y, SIMD4(value, value, value, 1))
            }
        }
        let layer = Layer.pixels("Photo", buffer: buffer, at: .zero, format: .rgba8)
        document.layers = [layer]
        document.setActiveLayer(layer.id)
        let selection = Selection(rect: IntRect(x: 0, y: 0, width: 558, height: big.height), canvas: big)
        document.selection = selection
        let source = try SelectAndMaskSource(document, selection: selection, output: .selection)
        let strokes = painted ? SelectionEdgeStrokes([SelectionEdgeStroke(points: [CGPoint(x: 570, y: 20), CGPoint(x: 620, y: 400)], diameter: 90)])
            : SelectionEdgeStrokes()
        let settings = SelectAndMaskSettings(refinement: SelectionRefinement(feather: 2, radius: painted ? 0 : 12), strokes: strokes,
                                             colorAmount: 0, showsBand: true)
        let full = try SelectAndMaskWork.prepare(document, refinement: settings.refinement, strokes: strokes, output: .selection, amount: 0)
        let request = SelectAndMaskDetailRequest(visible: CGRect(x: 520, y: 100, width: 300, height: 260), scale: 1, document: big)
        #expect(request.factor == 1)
        let detail = try await SelectAndMaskDetail(source).picture(request, settings)
        let expected = try #require(full.selection).mask.cropped(to: request.area)
        #expect(try #require(detail.mask?.dataProvider?.data) as Data == Data(expected.data))

        if !painted {
            // The formula the preview had before it could be painted on.
            let small = SelectionOps.downsampledMask(selection, maxSide: CompositeSampler.previewSide)
            let canvas = small.mask.bounds
            let image = try Compositor().foregroundAnalysisImage(document, in: document.bounds, maxDimension: CompositeSampler.previewSide).image
            let result = try SelectionOps.refine(Selection(mask: small.mask), settings.refinement.scaled(by: small.scale), guide: { _ in (image, canvas) })
            let overview = try source.overviewPicture(settings)
            #expect(try #require(overview.mask?.dataProvider?.data) as Data == Data(result.selection.mask.data))
            #expect(try #require(overview.image.dataProvider?.data) as Data == (try #require(image.dataProvider?.data) as Data))
        }
    }

    // MARK: The dialog

    private func open(_ s: EditorSession, closed: @escaping () -> Void = {}) async throws -> HostedPanel {
        let panel = HostedPanel(SelectAndMaskDialog().environment(s).environment(\.closeDialog, CloseDialogAction { closed() }),
                                size: CGSize(width: 1012, height: 780), hasKeyboard: true)
        try #require(await eventually(step: panel.settle) { picture(panel) != nil && !panel.elements.contains { $0.label == "Preparing preview" } })
        return panel
    }

    private func picture(_ panel: HostedPanel) -> HostedPanel.Element? {
        panel.elements.first { $0.label.hasPrefix("Refined selection preview") || $0.label == "Edge detection band" }
    }
    private func strokeCount(_ panel: HostedPanel) -> String { picture(panel)?.value ?? "" }

    /// Drags through document points. The whole 4:3 document is fitted and centered in the picture.
    /// `beforeRelease` runs with the button still down, and `afterRelease` before the window updates.
    private func drag(_ points: [CGPoint], in panel: HostedPanel, option: Bool = false, beforeRelease: () throws -> Void = {},
                      afterRelease: () -> Void = {}) throws {
        let frame = try #require(picture(panel)).frame
        let scale = min(frame.width / CGFloat(size.width), frame.height / CGFloat(size.height))
        let places = points.map { p in
            panel.window.convertPoint(fromScreen: NSPoint(x: frame.midX + (p.x - CGFloat(size.width) / 2) * scale,
                                                          y: frame.midY - (p.y - CGFloat(size.height) / 2) * scale))
        }
        func event(_ type: NSEvent.EventType, _ place: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: place, modifierFlags: option ? .option : [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        // The window of a process that is never active may swallow the press while other test windows are open, so
        // the view under the pointer gets it directly.
        let view = try #require(panel.window.contentView?.superview?.hitTest(places[0]))
        view.mouseDown(with: try event(.leftMouseDown, places[0]))
        for place in places.dropFirst() { view.mouseDragged(with: try event(.leftMouseDragged, place)) }
        try beforeRelease()
        view.mouseUp(with: try event(.leftMouseUp, places[places.count - 1]))
        afterRelease()
        panel.settle()
    }

    private func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in panel: HostedPanel) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: panel.window.windowNumber, context: nil, characters: characters,
                                                  charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        if !flags.contains(.command) || !panel.window.performKeyEquivalent(with: event) { panel.window.sendEvent(event) }
        panel.settle()
    }

    private func setBrush(_ diameter: String, in panel: HostedPanel) throws { try #require(panel.type(diameter, into: "Brush Size")) }

    private let path = [CGPoint(x: 64, y: 14), CGPoint(x: 100, y: 14), CGPoint(x: 130, y: 14), CGPoint(x: 130, y: 42), CGPoint(x: 64, y: 42)]

    @Test func paintingInTheDialogRefinesInOneStep() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        let start = try #require(s.document.selection)
        var closed = 0
        let panel = try await open(s) { closed += 1 }
        defer { panel.close() }
        #expect(panel.button("Clear Brush Strokes")?.isEnabled == false)
        try setBrush("34", in: panel)
        try drag(path, in: panel)
        #expect(strokeCount(panel) == "1 brush stroke")
        #expect(panel.button("Clear Brush Strokes")?.isEnabled == true)
        #expect(!s.history.canUndo && s.document.selection == start)
        #expect(panel.elements.first { $0.label == "Show Edge" && !$0.help.isEmpty }?.isEnabled == true)

        // The picture has the keyboard after a stroke. Return still means OK.
        panel.key(.return)
        #expect(await eventually(step: panel.settle) { closed == 1 })
        #expect(s.history.currentIndex == 1)
        check(try #require(s.document.selection).mask, against: start)
        s.undo()
        #expect(s.document.selection == start && !s.history.canUndo)
    }

    @Test func undoRedoClearAndResetChangeTheStrokesOnly() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        let panel = try await open(s)
        defer { panel.close() }
        try setBrush("20", in: panel)
        try drag(path, in: panel)
        try drag([CGPoint(x: 100, y: 10), CGPoint(x: 100, y: 50)], in: panel, option: true)
        #expect(strokeCount(panel) == "2 brush strokes")
        try key("z", 6, .command, in: panel)
        #expect(strokeCount(panel) == "1 brush stroke")
        try key("z", 6, [.command, .shift], in: panel)
        #expect(strokeCount(panel) == "2 brush strokes")
        #expect(panel.press("Clear Brush Strokes"))
        #expect(strokeCount(panel) == "No brush strokes")
        try key("z", 6, .command, in: panel)
        #expect(strokeCount(panel) == "2 brush strokes")
        // A new stroke after Undo leaves nothing to redo.
        try key("z", 6, .command, in: panel)
        try drag([CGPoint(x: 80, y: 20)], in: panel)
        try drag([CGPoint(x: 90, y: 20)], in: panel)
        try key("z", 6, [.command, .shift], in: panel)
        #expect(strokeCount(panel) == "3 brush strokes")
        #expect(panel.press("Reset"))
        #expect(strokeCount(panel) == "No brush strokes")
        #expect(!s.history.canUndo)
    }

    @Test func optionErasesTheStrokeFromTheResult() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        let start = try #require(s.document.selection)
        var closed = false
        let panel = try await open(s) { closed = true }
        defer { panel.close() }
        try setBrush("34", in: panel)
        try drag(path, in: panel)
        try drag([CGPoint(x: 110, y: 0), CGPoint(x: 110, y: 56)], in: panel, option: true)
        #expect(panel.press("OK"))
        #expect(await eventually(step: panel.settle) { closed })
        let mask = try #require(s.document.selection).mask
        #expect(mask[80, 4] == 255 && mask[110, 4] == 0)
        expectHardEdge(mask, of: start)
    }

    @Test func escapeDropsTheStrokeBeingPaintedAndKeepsTheDialog() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        var closed = false
        let panel = try await open(s) { closed = true }
        defer { panel.close() }
        try drag(path, in: panel) { try key("\u{1b}", 53, in: panel) }
        #expect(strokeCount(panel) == "No brush strokes" && !closed)
    }

    @Test func theTintStaysUntilThePictureShowsTheStroke() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        let panel = try await open(s)
        defer { panel.close() }
        func canvas(in view: NSView?) -> SelectAndMaskCanvas? {
            (view as? SelectAndMaskCanvas) ?? view?.subviews.lazy.compactMap { canvas(in: $0) }.first
        }
        let view = try #require(canvas(in: panel.window.contentView))
        func tints(_ layer: CALayer?) -> Int {
            ((layer as? CAShapeLayer)?.lineWidth == 34 ? 1 : 0) + (layer?.sublayers ?? []).reduce(0) { $0 + tints($1) }
        }
        try setBrush("34", in: panel)
        var painted = 0, released = 0
        try drag(path, in: panel, beforeRelease: { painted = tints(view.layer) }, afterRelease: { released = tints(view.layer) })
        #expect(painted == 1 && released == 1)
        #expect(await eventually(step: panel.settle) { tints(view.layer) == 0 })
        #expect(strokeCount(panel) == "1 brush stroke")
    }

    @Test func cancelAndReopeningForgetTheStrokes() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        let start = s.document, revision = s.documentRevision
        var closed = false
        let panel = try await open(s) { closed = true }
        try drag(path, in: panel)
        #expect(strokeCount(panel) == "1 brush stroke")
        try key("\u{1b}", 53, in: panel)
        #expect(closed && !s.history.canUndo && s.documentRevision == revision && s.document.selection == start.selection)
        panel.close()
        let again = try await open(s)
        defer { again.close() }
        #expect(strokeCount(again) == "No brush strokes")
    }

    @Test func bracketsSizeTheBrushAndFieldsKeepTheirKeys() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        let panel = try await open(s)
        defer { panel.close() }
        try setBrush("50", in: panel)
        try drag(path, in: panel)
        func brush() -> String { panel.field("Brush Size").map { panel.value(of: $0) } ?? "" }
        try key("]", 30, in: panel)
        #expect(brush().hasPrefix("60"))
        try key("[", 33, in: panel)
        try key("[", 33, in: panel)
        #expect(brush().hasPrefix("40"))

        // Typing in a number field goes to the field, and so does its Undo.
        let field = try #require((panel.field("Feather")?.node as? NSCell)?.controlView as? NSTextField)
        try #require(panel.window.makeFirstResponder(field))
        panel.settle()
        try key("]", 30, in: panel)
        try key("z", 6, .command, in: panel)
        #expect(brush().hasPrefix("40"))
        #expect(strokeCount(panel) == "1 brush stroke")
    }

    @Test func zoomReadsTheVisiblePartAndSpacePans() async throws {
        let s = makeSession(document(.rgb, .rgba8))
        let panel = try await open(s)
        defer { panel.close() }
        #expect(panel.button("Zoom out")?.isEnabled == false)
        func zoom() -> Double { Double((panel.field("Zoom").map { panel.value(of: $0) } ?? "").split(separator: " ").first ?? "") ?? 0 }
        let fitted = zoom()
        #expect(panel.press("Zoom in") && panel.press("Zoom in"))
        #expect(await eventually(step: panel.settle) { zoom() > fitted })
        #expect(panel.button("Zoom out")?.isEnabled == true)
        // With Space held the drag moves the picture. Without it, the same drag paints.
        try key(" ", 49, in: panel)
        try drag([CGPoint(x: 80, y: 60), CGPoint(x: 60, y: 40)], in: panel)
        #expect(strokeCount(panel) == "No brush strokes")
        let up = try #require(NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: panel.window.windowNumber, context: nil, characters: " ",
                                               charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        panel.window.sendEvent(up)
        try drag([CGPoint(x: 80, y: 60), CGPoint(x: 60, y: 40)], in: panel)
        #expect(strokeCount(panel) == "1 brush stroke")
    }

    @Test func aBrushThatCannotWorkSaysWhyAndDoesNotPaint() throws {
        let model = SelectAndMaskPreviewModel(), reason = "Edge detection needs a layer with an image."
        let panel = HostedPanel(VStack {
            SelectAndMaskCanvasView(model: model, documentSize: size, label: "Refined selection preview", brushReason: reason)
            SelectAndMaskBrushControls(model: model, reason: reason)
        }, size: CGSize(width: 640, height: 480), hasKeyboard: true)
        defer { panel.close() }
        try drag(path, in: panel)
        #expect(strokeCount(panel) == "No brush strokes" && model.strokes.isEmpty)
        #expect(picture(panel)?.help == reason)
        #expect(panel.field("Brush Size")?.isEnabled == false && panel.button("Clear Brush Strokes")?.isEnabled == false)
    }

    /// Overlay tints what isn't selected, and the backdrops replace it.
    @Test func everyViewModeShowsTheSelectedHalf() throws {
        func image(_ bytes: [UInt8]) throws -> CGImage { try #require(ImageSampling.grayImage(GrayBuffer(width: 2, height: 1, data: bytes))) }
        let picture = SelectAndMaskPicture(area: CGRect(x: 0, y: 0, width: 2, height: 1), image: try image([128, 128]),
                                           mask: try image([255, 0]), band: try image([0, 255]))
        func pixels(_ mode: SelectAndMaskStyle.Mode, opacity: Double = 1, band: Bool = false) throws -> [[Int]] {
            let drawn = try #require(SelectAndMaskStyle(mode: mode, opacity: opacity, showsBand: band)
                .draw(picture, overlay: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)))
            let data = try #require(drawn.dataProvider?.data) as Data
            return [0, 4].map { start in (0..<3).map { Int(data[data.startIndex + start + $0]) } }
        }
        let photo = try pixels(.overlay)[0]
        #expect(photo[0] == photo[1] && (100...156).contains(photo[0]))
        #expect(try pixels(.overlay)[1] == [255, 0, 0])
        #expect(try pixels(.overlay, opacity: 0)[1] == photo)
        #expect(try pixels(.onBlack) == [photo, [0, 0, 0]])
        #expect(try pixels(.onWhite) == [photo, [255, 255, 255]])
        #expect(try pixels(.blackAndWhite) == [[255, 255, 255], [0, 0, 0]])
        #expect(try pixels(.onBlack, band: true) == [[0, 0, 0], [255, 255, 255]])
    }
}
