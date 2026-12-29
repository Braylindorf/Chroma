import AppKit
import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import Dispatch
import Testing

/// Sample All Layers finishes after the Eyedropper's button is up. Whatever uses or changes the app's colors next has to
/// find the sampled one. These tests never give the main queue a turn in between, so the sample can't have arrived alone.
@MainActor @Suite(.serialized) struct EyedropperSwatchTests {
    private static let size = IntSize(width: 160, height: 120)
    private let sampled = IntPoint(x: 30, y: 20), painted = IntPoint(x: 110, y: 80)
    private let red = RGBA(r: 1, g: 0, b: 0), blue = RGBA(r: 0, g: 0, b: 1)

    /// Red on the left half under an empty layer, which is the active one.
    private func document(_ format: PixelFormat = .rgba8) -> ChromaCore.Document {
        var under = Layer.pixels("Red", format: format)
        under.withPixels { $0.surface.fill(premultiplied: red.premultiplied, in: IntRect(x: 0, y: 0, width: 80, height: 120)) }
        let over = Layer.pixels("Paint", format: format)
        var doc = ChromaCore.Document(size: Self.size, pixelFormat: format, layers: [under, over])
        doc.setActiveLayer(over.id)
        return doc
    }

    private func open(_ name: String, in app: AppModel) -> EditorSession {
        let session = app.adopt(document(), name: name)
        var tip = BrushSettings()
        tip.diameter = 20
        tip.hardness = 1
        session.options.paint.brush = tip
        session.options.paint.eyedropperSampleAllLayers = true
        session.options.paint.eyedropperSampleSize = 3
        return session
    }

    private func event(_ p: IntPoint, _ modifiers: ToolModifiers = []) -> ToolEvent {
        ToolEvent(location: CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5), modifiers: modifiers)
    }

    /// Releases the Eyedropper over the red half with its sample still on the way.
    private func sample(_ session: EditorSession, _ modifiers: ToolModifiers = []) throws {
        let tool = session.tool(for: .eyedropper)
        tool.mouseDown(event(sampled, modifiers), session)
        tool.mouseUp(event(sampled, modifiers), session)
        try #require(tool.hasPendingState, "the input thread waited for the sample")
    }

    @MainActor private final class Canvas {
        let view: CanvasNSView
        let window: NSWindow
        private let session: EditorSession

        init(_ session: EditorSession) {
            _ = NSApplication.shared
            self.session = session
            view = CanvasNSView(session: session)
            window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 400, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            session.setViewport(Viewport(zoom: 1, center: CGPoint(x: 80, y: 60)), animated: false)
        }

        func click(_ p: IntPoint, _ flags: NSEvent.ModifierFlags = []) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let place = session.viewport.documentToView(CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5),
                                                            viewSize: view.bounds.size)
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: view.convert(place, to: nil), modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
    }

    private func color(_ session: EditorSession, _ p: IntPoint) -> RGBA? {
        session.document.activeLayer?.raster.map { RGBA(premultiplied: $0.pixel(atDocument: p)) }
    }

    /// ⌥ turns the brush into the Eyedropper without changing tools, so nothing deactivates it before the next press.
    @Test(arguments: [ToolID.brush, .pencil, .paintBucket])
    func theNextPressPaintsTheColorSampledWithOption(_ id: ToolID) throws {
        let session = open("Option", in: AppModel())
        session.setActiveTool(id)
        session.foregroundColor = blue
        let canvas = Canvas(session)
        defer { canvas.window.close() }
        try canvas.click(sampled, .option)
        try #require(session.pendingTool(for: .eyedropper) != nil, "the input thread waited for the sample")
        #expect(session.foregroundColor == blue)
        try canvas.click(painted)
        session.endPendingToolEdits()
        #expect(color(session, painted) == red)
        #expect(session.foregroundColor == red)
    }

    @Test func aPressInAnotherDocumentPaintsTheSampledColor() throws {
        let app = AppModel()
        let first = open("First", in: app), second = open("Second", in: app)
        app.activeToolID = .brush
        app.foregroundColor = blue
        try sample(first)
        let canvas = Canvas(second)
        defer { canvas.window.close() }
        try canvas.click(painted)
        second.endPendingToolEdits()
        #expect(color(second, painted) == red)
    }

    /// The later sample stays, whichever document's sample is ready first.
    @Test func samplesFromTwoDocumentsKeepTheirOrder() throws {
        let app = AppModel()
        let first = open("First", in: app), second = open("Second", in: app)
        second.perform("Fill") { [blue] doc in
            for id in doc.layers.map(\.id) {
                doc.updateLayer(id) { $0.withPixels { $0.surface.fill(premultiplied: blue.premultiplied, in: IntRect(size: Self.size)) } }
            }
        }
        app.activeToolID = .eyedropper
        try sample(first)
        let canvas = Canvas(second)
        defer { canvas.window.close() }
        try canvas.click(sampled)
        second.endPendingToolEdits()
        first.endPendingToolEdits()
        #expect(app.foregroundColor == blue)
    }

    @Test func swappingAndDefaultsApplyAfterTheSample() throws {
        let app = AppModel()
        let session = open("Swap", in: app), other = open("Other", in: app)
        for used in [session, other] {
            app.foregroundColor = blue
            app.backgroundColor = .white
            try sample(session)
            used.swapPaintColors()
            #expect(app.foregroundColor == .white && app.backgroundColor == red)

            try sample(session, .option)
            used.resetPaintColors()
            #expect(app.foregroundColor == .black && app.backgroundColor == .white)
            #expect(session.pendingTool(for: .eyedropper) == nil)
        }
    }

    @Test(arguments: [false, true])
    func aColorChosenAfterwardsStays(sameAsBefore: Bool) async throws {
        let app = AppModel()
        let session = open("Choose", in: app)
        app.foregroundColor = sameAsBefore ? blue : .white
        try sample(session)
        session.setPaintSwatch(.color(blue), .foreground)
        #expect(await eventually { session.pendingTool(for: .eyedropper) == nil })
        #expect(app.foregroundColor == blue)
    }

    @Test func commandsUseTheSampledColor() throws {
        let app = AppModel()
        let session = open("Commands", in: app), other = open("Other", in: app)
        for used in [session, other] {
            app.foregroundColor = blue
            app.backgroundColor = .white
            try sample(session)
            used.resizeCanvas(to: IntSize(width: 160, height: 140), anchor: .top, swatch: .foreground)
            #expect(app.foregroundColor == red)
            let added = try #require(used.document.layers.first?.raster)
            for p in [IntPoint(x: 0, y: 120), IntPoint(x: 110, y: 130), IntPoint(x: 159, y: 139)] {
                #expect(RGBA(premultiplied: added.pixel(atDocument: p)) == red, "the added canvas at \(p)")
            }
        }
    }

    /// A dialog reads the colors as it opens and passes them to its command, so they have to be there by then.
    @Test(arguments: [DialogRequest.fill, .stroke, .colorRange, .path(.fill)])
    func dialogsOpenWithTheSampledColors(_ request: DialogRequest) throws {
        let app = AppModel()
        let session = open("Dialog", in: app), other = open("Other", in: app)
        for used in [session, other] {
            app.foregroundColor = blue
            app.backgroundColor = blue
            try sample(session)
            used.activeDialog = request
            #expect(used.activeDialog == request)
            #expect(app.foregroundColor == red)
            used.activeDialog = nil
            try sample(session, .option)
            used.activeDialog = request
            #expect(app.backgroundColor == red)
            used.activeDialog = nil
        }
    }

    /// Its OK writes the color it opened with when nothing was changed. The old one would also replace the sample.
    @Test(arguments: [ColorTarget.foreground, .background])
    func theColorPickerOpensWithTheSampledColor(_ target: ColorTarget) async throws {
        let app = AppModel()
        let session = open("Picker", in: app)
        func swatch() -> RGBA { target == .foreground ? app.foregroundColor : app.backgroundColor }
        app.foregroundColor = blue
        app.backgroundColor = blue
        try sample(session, target == .foreground ? [] : .option)
        session.activeDialog = .colorPicker(target)
        let opened = swatch()
        #expect(opened == red)
        if target == .foreground { app.foregroundColor = opened } else { app.backgroundColor = opened }
        session.activeDialog = nil
        #expect(await eventually { session.pendingTool(for: .eyedropper) == nil })
        #expect(swatch() == red)
    }

    @Test func closingOrRefusingADialogWaitsForNoSample() async throws {
        let app = AppModel()
        let session = open("Close", in: app)
        app.foregroundColor = blue
        session.activeDialog = .about
        try sample(session)
        session.activeDialog = nil
        #expect(session.activeDialog == nil && session.pendingTool(for: .eyedropper) != nil)
        session.guidesLocked = true
        session.activeDialog = .newGuide
        #expect(session.activeDialog == nil && session.pendingTool(for: .eyedropper) != nil)
        #expect(app.foregroundColor == blue)
        #expect(await eventually { session.pendingTool(for: .eyedropper) == nil })
        #expect(app.foregroundColor == red)
    }

    /// The Swatches panel stores the foreground color, and the Gradients panel a gradient made from both colors.
    @Test func panelsStoreTheSampledColor() throws {
        let app = AppModel()
        let session = open("Panels", in: app)
        app.openWindow = nil
        func press(_ label: String, in panel: HostedPanel) throws {
            try #require(panel.wait { panel.button(label) != nil })
            let button = try #require(panel.button(label)?.node)
            app.foregroundColor = blue
            // Nothing gives the main queue a turn between the sample and the press.
            try sample(session)
            try #require(button.value(forKey: "accessibilityPerformPress") as? Bool == true)
        }
        let swatches = HostedPanel(SwatchesPanel().environment(session).environment(app), size: CGSize(width: 300, height: 400))
        defer { swatches.close() }
        try press("New Swatch", in: swatches)
        #expect(app.swatches.last == red)

        app.toolOptions.paint.gradientPreset = .foregroundToBackground
        let gradients = HostedPanel(GradientsPanel().environment(session).environment(app), size: CGSize(width: 320, height: 340))
        defer { gradients.close() }
        try press("Save current gradient", in: gradients)
        #expect(app.foregroundColor == red)
        #expect(GradientPresetStore.currentToolGradient(for: app).stops.first?.color == red)
    }

    /// A sample is no edit: Undo keeps the color and still takes back the step before it.
    @Test func undoAfterASampleTakesBackTheLastStep() throws {
        let session = open("Undo", in: AppModel())
        let steps = session.history.entries.count
        session.newLayer()
        try #require(session.history.entries.count == steps + 1)
        try sample(session)
        session.undo()
        #expect(session.document.layers.count == 2)
        #expect(session.foregroundColor == red)
        #expect(session.history.entries.count == steps + 1)
    }

    @Test func switchingToolsKeepsTheSample() throws {
        let session = open("Switch", in: AppModel())
        session.setActiveTool(.eyedropper)
        try sample(session)
        session.setActiveTool(.brush)
        #expect(session.foregroundColor == red)
        #expect(session.pendingTool(for: .eyedropper) == nil)
    }

    /// Corners, edges and the inside, in each storage, against the whole composite. Colors vary by pixel.
    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba16u, .rgba32f], [1, 3, 101])
    func samplesMatchTheComposite(_ format: PixelFormat, size: Int) async throws {
        var layers: [Layer] = []
        for n in 0..<3 {
            var image = PixelBuffer(width: Self.size.width, height: Self.size.height)
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let alpha: Float = n == 0 ? 1 : Float((x * 3 + y * n) % 5) / 8
                    image.setPixel(x, y, RGBA(r: Float((x * 7 + n * 31) % 101) / 100, g: Float((y * 5 + n * 17) % 97) / 96,
                                              b: Float((x + y) % 61) / 60, a: alpha).premultiplied)
                }
            }
            layers.append(.pixels("Layer \(n)", buffer: image, format: format))
        }
        var doc = ChromaCore.Document(size: Self.size, pixelFormat: format, layers: layers)
        doc.bitDepth = format == .rgba8 ? .eight : format == .rgba32f ? .thirtyTwo : .sixteen
        let session = EditorSession(document: doc, name: "Exact", app: AppModel())
        session.options.paint.eyedropperSampleAllLayers = true
        session.options.paint.eyedropperSampleSize = size
        let (_, whole) = try Compositor().samplePrecise(session.document, in: session.document.bounds)
        let tool = session.tool(for: .eyedropper)
        let points = [IntPoint(x: 0, y: 0), IntPoint(x: 159, y: 119), IntPoint(x: 0, y: 70), IntPoint(x: 80, y: 60)]
        for (n, p) in points.enumerated() {
            let modifiers: ToolModifiers = n.isMultiple(of: 2) ? [] : .option
            tool.mouseDown(event(points[(n + 1) % points.count], modifiers), session)
            tool.mouseDragged(event(points[(n + 2) % points.count], modifiers), session)
            tool.mouseUp(event(p, modifiers), session)
            #expect(await eventually { !tool.hasPendingState })
            let square = IntRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size).intersection(session.document.bounds)
            var sum = SIMD4<Double>.zero
            for y in square.minY..<square.maxY {
                for x in square.minX..<square.maxX { sum += SIMD4<Double>(whole[y * Self.size.width + x]) }
            }
            let expected = SIMD4(sum.x / sum.w, sum.y / sum.w, sum.z / sum.w, sum.w / Double(square.area))
            let actual = (modifiers.isEmpty ? session.foregroundColor : session.backgroundColor).simd
            for channel in 0..<4 {
                #expect(abs(Double(actual[channel]) - expected[channel]) < 1e-6, "channel \(channel) at \(p)")
            }
        }
    }

    // MARK: CMYK

    /// A sheet of `paper` with red ink on its left half.
    private func inkSession(_ red: CMYKSample) throws -> EditorSession {
        var document = ChromaCore.Document(size: Self.size, inkFormat: .cmyk8, profile: try .generic())
        document.updateLayer(try #require(document.activeLayerID)) {
            $0.withInks {
                $0.fill(IntRect(size: Self.size), with: .paper(.cmyk8))
                $0.fill(IntRect(x: 0, y: 0, width: 80, height: 120), with: red)
            }
        }
        let app = AppModel()
        app.openWindow = nil
        let session = app.adopt(document, name: "Inks")
        session.options.paint.eyedropperSampleSize = 3
        session.options.paint.brush.diameter = 20
        session.options.paint.brush.hardness = 1
        return session
    }

    /// Keeps the Eyedropper's worker busy until `gate` opens, so the samples asked for next wait behind it.
    private func holdInkSamples(_ session: EditorSession, until gate: DispatchSemaphore) {
        let paper = CMYKSample.paper(.cmyk8)
        session.replacePaintInk(PaintInk(stored: paper, pending: CMYKSampleJob { gate.wait(); return paper }), background: true)
    }

    /// The button waits for the sample, so another thread has to let the worker go on.
    @Test func theSwatchesPanelStoresTheInkBeingSampled() throws {
        let red = CMYKSample(ink: SIMD4(1, 200, 180, 0), alpha: 255)
        let session = try inkSession(red), app = session.app
        let panel = HostedPanel(SwatchesPanel().environment(session).environment(app), size: CGSize(width: 300, height: 400))
        defer { panel.close() }
        try #require(panel.wait { panel.button("New Swatch") != nil })
        let button = try #require(panel.button("New Swatch")?.node), count = app.swatches.count
        let gate = DispatchSemaphore(value: 0)
        holdInkSamples(session, until: gate)
        try sample(session)
        #expect(session.document.foregroundInk != red)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) { gate.signal() }
        try #require(button.value(forKey: "accessibilityPerformPress") as? Bool == true)
        let profile = try #require(session.document.cmykProfile)
        let expected = try #require(try InkPreviewTransforms.for(profile).preview([red], format: .cmyk8).first)
        #expect(app.swatches.count == count + 1 && app.swatches.last == expected)
        #expect(session.document.foregroundInk == red)
    }

    /// Strokes keep the ink they were pressed with, and a sample being dragged goes on.
    @Test func storingASampledInkLeavesQueuedPaintAndTheDragAlone() throws {
        let red = CMYKSample(ink: SIMD4(1, 200, 180, 0), alpha: 255), black = CMYKSample.black(.cmyk8)
        let session = try inkSession(red)
        session.setActiveTool(.brush)
        func dab(_ p: IntPoint) {
            session.activeTool.mouseDown(event(p), session)
            session.activeTool.mouseUp(event(p), session)
        }
        session.replacePaintInk(black, background: false)
        let gate = DispatchSemaphore(value: 0)
        dab(IntPoint(x: 100, y: 30))
        holdInkSamples(session, until: gate)
        try sample(session)
        dab(IntPoint(x: 140, y: 30))
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { gate.signal() }
        session.finishForegroundInkSample()
        #expect(session.document.foregroundInk == red)
        session.endPendingToolEdits()
        let raster = try #require(session.document.activeLayer?.inkRaster)
        #expect(raster.sample(at: IntPoint(x: 100, y: 30)) == black && raster.sample(at: IntPoint(x: 140, y: 30)) == red)

        let picker = session.tool(for: .eyedropper)
        picker.mouseDown(event(sampled), session)
        session.finishForegroundInkSample()
        #expect(session.document.foregroundInk == red && picker.hasPendingState)
        picker.mouseDragged(event(IntPoint(x: 120, y: 90)), session)
        picker.mouseUp(event(IntPoint(x: 120, y: 90)), session)
        session.endPendingToolEdits()
        #expect(session.document.foregroundInk == .paper(.cmyk8))
    }

    /// The button stores the foreground. A background sample asked for later has nothing to do with it.
    @Test func storingAnInkDoesNotWaitForALaterBackgroundSample() throws {
        let red = CMYKSample(ink: SIMD4(1, 200, 180, 0), alpha: 255), blue = CMYKSample(ink: SIMD4(200, 120, 0, 0), alpha: 255)
        let session = try inkSession(red), background = session.document.backgroundInk
        let gate = DispatchSemaphore(value: 0)
        try sample(session)
        session.replacePaintInk(PaintInk(stored: blue, pending: CMYKSampleJob { gate.wait(); return blue }), background: true)
        // Waiting for the background would let this pass before the gate opens.
        let opened = DispatchTime.now() + .seconds(5)
        DispatchQueue.global().asyncAfter(deadline: opened) { gate.signal() }
        session.finishForegroundInkSample()
        #expect(DispatchTime.now() < opened, "waited for the background's sample")
        #expect(session.document.foregroundInk == red && session.document.backgroundInk == background)
        gate.signal()
        session.endPendingToolEdits()
        #expect(session.document.foregroundInk == red && session.document.backgroundInk == blue)
    }

    /// A press on the canvas paints with the sample on the brush's worker. It must not wait for it.
    @Test func aPressOnTheCanvasDoesNotWaitForAnInkSample() throws {
        let red = CMYKSample(ink: SIMD4(1, 200, 180, 0), alpha: 255)
        let session = try inkSession(red)
        session.setActiveTool(.brush)
        let canvas = Canvas(session)
        defer { canvas.window.close() }
        let gate = DispatchSemaphore(value: 0)
        holdInkSamples(session, until: gate)
        try sample(session)
        // A press that waited would let this pass before the gate opens.
        let opened = DispatchTime.now() + .seconds(20)
        DispatchQueue.global().asyncAfter(deadline: opened) { gate.signal() }
        try canvas.click(painted)
        #expect(DispatchTime.now() < opened, "the press waited for the sample")
        #expect(session.document.foregroundInk != red)
        gate.signal()
        session.endPendingToolEdits()
        #expect(session.document.activeLayer?.inkRaster?.sample(at: painted) == red)
    }

    // MARK: Escape

    enum Sampled: CaseIterable { case layer, allLayers, mask }

    /// The swatches belong to every open document. A document that shows them in its own mode, as gray or in a mask, puts
    /// the colors themselves back.
    @Test(arguments: [ColorMode.rgb, .grayscale, .lab, .cmyk], Sampled.allCases)
    func escapeKeepsTheColorsOfTheApp(_ mode: ColorMode, _ sampled: Sampled) async throws {
        var doc = mode == .cmyk ? ChromaCore.Document(size: Self.size, inkFormat: .cmyk8, profile: try .generic()) : document()
        if mode != .cmyk { doc.colorMode = mode }
        let id = try #require(mode == .cmyk ? doc.activeLayerID : doc.layers.first?.id)
        doc.setActiveLayer(id)
        doc.updateLayer(id) { $0.mask = LayerMask(size: Self.size, fill: 90) }
        let app = AppModel()
        let session = app.adopt(doc, name: "Escape")
        session.paintTarget = sampled == .mask ? .mask : .pixels
        session.options.paint.eyedropperSampleAllLayers = sampled == .allLayers
        session.options.paint.eyedropperSampleSize = 3
        let front = RGBA(r: 0.9, g: 0.2, b: 0.1), back = RGBA(r: 0.1, g: 0.3, b: 0.8)
        for modifiers: ToolModifiers in [[], .option] {
            app.foregroundColor = front
            app.backgroundColor = back
            let picker = session.tool(for: .eyedropper)
            picker.mouseDown(event(self.sampled, modifiers), session)
            picker.mouseDragged(event(painted, modifiers), session)
            session.finishColorSamples()
            if mode != .cmyk || sampled == .mask {
                #expect((modifiers.isEmpty ? app.foregroundColor != front : app.backgroundColor != back), "the press sampled a color")
            }
            #expect(picker.keyDown(.escape, modifiers: [], session))
            #expect(app.foregroundColor == front && app.backgroundColor == back, "\(modifiers)")
            #expect(!picker.hasPendingState)
        }
    }

    /// Each swatch has its own latest sample in a press, whichever way ⌥ changes and whatever is still on its way.
    @Test(arguments: [false, true], [false, true])
    func optionDuringAnInkSampleKeepsBothSamples(startsWithOption: Bool, returns: Bool) throws {
        let red = CMYKSample(ink: SIMD4(1, 200, 180, 0), alpha: 255), paper = CMYKSample.paper(.cmyk8)
        let blue = CMYKSample(ink: SIMD4(200, 120, 0, 0), alpha: 255)
        for ending in ["release", "Escape", "Escape after they arrive"] {
            let session = try inkSession(red)
            session.replacePaintInk(blue, background: false)
            session.replacePaintInk(blue, background: true)
            let gate = DispatchSemaphore(value: 0)
            if ending != "Escape after they arrive" {
                session.replacePaintInk(PaintInk(stored: blue, pending: CMYKSampleJob { gate.wait(); return blue }), background: true)
            }
            let first: ToolModifiers = startsWithOption ? .option : [], second: ToolModifiers = startsWithOption ? [] : .option
            let picker = session.tool(for: .eyedropper)
            picker.mouseDown(event(sampled, first), session)
            picker.mouseDragged(event(painted, second), session)
            if returns { picker.mouseDragged(event(IntPoint(x: 100, y: 20), first), session) }
            #expect(session.document.foregroundInk == blue && session.document.backgroundInk == blue)
            // Paint pressed now takes the latest sample of either swatch along.
            let expected = (first: returns ? paper : red, second: paper)
            if ending != "Escape after they arrive" {
                gate.signal()
                for (background, ink) in [(startsWithOption, expected.first), (!startsWithOption, expected.second)] {
                    #expect(session.paintInk(format: .cmyk8, background: background).resolved() == ink, "\(ending)")
                }
            }
            if ending == "release" {
                picker.mouseUp(event(returns ? IntPoint(x: 100, y: 20) : painted, returns ? first : second), session)
            } else {
                if ending == "Escape after they arrive" {
                    try #require(picker as? CMYKEyedropper).finishSamples(session)
                    #expect((startsWithOption ? session.document.backgroundInk : session.document.foregroundInk) == expected.first)
                }
                #expect(picker.keyDown(.escape, modifiers: [], session))
            }
            session.endPendingToolEdits()
            let inks = ending == "release" ? expected : (first: blue, second: blue)
            #expect((startsWithOption ? session.document.backgroundInk : session.document.foregroundInk) == inks.first, "\(ending)")
            #expect((startsWithOption ? session.document.foregroundInk : session.document.backgroundInk) == inks.second, "\(ending)")
            #expect(!picker.hasPendingState)
        }
    }

    #if DEBUG
    enum Held: CaseIterable { case activeLayer, allLayers, allLayersArrived }
    nonisolated static let drags: [(tool: ToolID, held: Held)] = [ToolID.brush, .eyedropper].flatMap { tool in Held.allCases.map { (tool, $0) } }

    /// A press samples through the Eyedropper that ⌥ puts in place of the brush, or through the Eyedropper itself, where
    /// ⌥ samples the background. Escape goes to whichever tool was pressed.
    @Test(arguments: [ColorMode.rgb, .grayscale, .cmyk], drags)
    func escapeTakesBackASampleBeingDragged(_ mode: ColorMode, drag: (tool: ToolID, held: Held)) async throws {
        let (tool, held) = drag
        let size = IntSize(width: 60, height: 40), left = IntRect(x: 0, y: 0, width: 30, height: 40)
        let ink = CMYKSample(ink: SIMD4(1, 111, 90, 0), alpha: 255), other = CMYKSample(ink: SIMD4(80, 3, 0, 20), alpha: 255)
        var doc: ChromaCore.Document
        if mode == .cmyk {
            doc = ChromaCore.Document(size: size, inkFormat: .cmyk8, profile: try .generic())
            doc.updateLayer(try #require(doc.activeLayerID)) { $0.withInks { $0.fill(IntRect(size: size), with: other); $0.fill(left, with: ink) } }
        } else {
            let gray = RGBA(r: 0.4, g: 0.4, b: 0.4)
            var layer = Layer.pixels("Paint", format: .rgba8)
            layer.withPixels {
                $0.surface.fill(premultiplied: gray.premultiplied, in: IntRect(size: size))
                $0.surface.fill(premultiplied: RGBA(r: 0.8, g: 0.8, b: 0.8).premultiplied, in: left)
            }
            doc = ChromaCore.Document(size: size, pixelFormat: .rgba8, layers: [layer])
            doc.colorMode = mode
            doc.setActiveLayer(layer.id)
        }
        let view = try CanvasBesidePanel(doc)
        defer { view.close() }
        let s = view.session
        s.app.foregroundColor = .black
        s.app.backgroundColor = .white
        s.options.paint.eyedropperSampleAllLayers = held != .activeLayer
        s.options.paint.eyedropperSampleSize = 3
        s.setActiveTool(tool)
        func swatches() -> [String] {
            ["\(s.app.foregroundColor)", "\(s.app.backgroundColor)", "\(String(describing: s.document.foregroundInk))",
             "\(String(describing: s.document.backgroundInk))"]
        }
        let before = swatches(), pixels = s.history.entries.count
        view.send(.leftMouseDown, at: CGPoint(x: 10.5, y: 10.5), .option)
        view.send(.leftMouseDragged, at: CGPoint(x: 45.5, y: 10.5), .option)
        let picker = s.tool(for: .eyedropper)
        try #require(picker.hasPendingState && s.activeToolID == tool)
        if held == .allLayersArrived { #expect(await view.wait { swatches() != before }) }
        if held == .activeLayer, mode != .cmyk { #expect(swatches() != before) }
        // An offscreen window is never key.
        let ignored = CanvasNSView.selfTestIgnoresKeyWindow
        CanvasNSView.selfTestIgnoresKeyWindow = true
        view.pressEscape()
        CanvasNSView.selfTestIgnoresKeyWindow = ignored
        #expect(swatches() == before, "Escape restores both swatches")
        await view.pause()
        #expect(swatches() == before, "no sample arrives late")
        view.send(.leftMouseDragged, at: CGPoint(x: 20.5, y: 10.5), .option)
        view.send(.leftMouseUp, at: CGPoint(x: 12.5, y: 10.5), .option)
        await view.pause()
        s.endPendingToolEdits()
        #expect(swatches() == before, "the rest of the drag samples nothing")
        #expect(!picker.hasPendingState && s.activeToolID == tool && s.history.entries.count == pixels)
    }

    /// With no sample being dragged, Escape is the paint tool's.
    @Test func escapeStillCancelsAStrokeAfterASample() throws {
        let view = try CanvasBesidePanel(document())
        defer { view.close() }
        let s = view.session
        s.setActiveTool(.brush)
        view.send(.leftMouseDown, at: CGPoint(x: 10.5, y: 10.5), .option)
        view.send(.leftMouseUp, at: CGPoint(x: 10.5, y: 10.5), .option)
        view.send(.leftMouseDown, at: CGPoint(x: 100.5, y: 60.5))
        view.send(.leftMouseDragged, at: CGPoint(x: 120.5, y: 60.5))
        try #require(s.activeTool.hasPendingState)
        let sampled = s.foregroundColor
        let ignored = CanvasNSView.selfTestIgnoresKeyWindow
        CanvasNSView.selfTestIgnoresKeyWindow = true
        view.pressEscape()
        CanvasNSView.selfTestIgnoresKeyWindow = ignored
        #expect(!s.activeTool.hasPendingState)
        view.send(.leftMouseUp, at: CGPoint(x: 120.5, y: 60.5))
        s.endPendingToolEdits()
        #expect(s.foregroundColor == sampled && s.history.entries.count == 1)
    }
    #endif
}
