import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaRender
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import MetalKit
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import QuartzCore
import SwiftUI
import simd
import Testing

/// The live canvas keeps presenting through a resize: the renderer acquires drawables from the layer itself, so the
/// layer's drawable size has to follow the view's. Run on both backends (`CHROMA_METAL_BACKEND=legacy`).
@MainActor
@Suite(.serialized) struct CanvasPresentationTests {
    @Test func probeScrollUsesTheDisplayClock() throws {
        let before = CACurrentMediaTime()
        let event = try #require(ResponsivenessProbe.scrollEvent(6))
        #expect(event.timestamp >= before && event.timestamp <= CACurrentMediaTime())
    }

    @Test func probeCountsOnlyTheFirstDisplayOfEachInput() throws {
        let monitor = MainThreadMonitor.shared
        monitor.retain()
        defer { monitor.release() }
        monitor.startRecording()
        let press = CACurrentMediaTime(), drag = press + 0.020, up = press + 0.040
        monitor.notePresent(at: 0, input: press, viewportChangedAt: 0)
        monitor.notePresent(at: press + 0.016, input: press, viewportChangedAt: 0)
        // A duplicate or later draft of the same sample can arrive out of order.
        monitor.notePresent(at: press + 0.009, input: press, viewportChangedAt: 0)
        monitor.notePresent(at: drag + 0.012, input: drag, viewportChangedAt: 0)
        monitor.notePresent(at: 0, input: up, viewportChangedAt: 0)
        monitor.notePresent(at: up + 0.012, input: nil, viewportChangedAt: 0)
        let recording = monitor.stopRecording()
        let first = recording.latencies(to: drag)
        try #require(first.count == 1)
        #expect(abs(first[0] - 0.009) < 0.000001)
        #expect(recording.latencies(from: drag, to: up).count == 1)
        #expect(recording.latencies(from: up).isEmpty)
        #expect(recording.dropped == 2)
        let endpoints = recording.samples(for: [press, up, up + 0.030])
        #expect(endpoints.latencies == first)
        #expect(endpoints.dropped == 1)
        #expect(endpoints.missing == 1)
    }

    @Test func submissionDoesNotCountAsDisplay() {
        let canvas = CanvasNSView(session: EditorSession(document: Document(size: IntSize(width: 64, height: 64)),
                                                         name: "Timing", app: AppModel()))
        let monitor = MainThreadMonitor.shared
        monitor.retain()
        defer { monitor.release() }
        canvas.measuresPresentations = true
        defer { canvas.measuresPresentations = false }
        monitor.startRecording()
        canvas.renderer.onFrameRendered?()
        let samples = monitor.stopRecording()
        #expect(samples.frames.isEmpty)
        #expect(samples.latencies().isEmpty)
    }

    @Test func onlyDisplayedInputInTheRecordingCountsTowardLatency() throws {
        let canvas = CanvasNSView(session: EditorSession(document: Document(size: IntSize(width: 64, height: 64)),
                                                         name: "Timing", app: AppModel()))
        let monitor = MainThreadMonitor.shared
        monitor.retain()
        defer { monitor.release() }
        #expect(canvas.renderer.onPresentationResult == nil)
        canvas.measuresPresentations = true
        let display = try #require(canvas.renderer.onPresentationResult)
        monitor.startRecording()
        let t = CACurrentMediaTime()
        display(0, t, 0)                    // discarded
        display(t - 1, t - 2, 0)          // delayed callback from an earlier recording
        display(t + 0.030, nil, t)         // refinement
        display(t + 0.025, t + 0.005, t)
        display(t + 0.010, nil, t - 1)     // unrelated redraw, delivered out of order
        let samples = monitor.stopRecording()
        #expect(samples.dropped == 1)
        #expect(samples.frames.map(\.time) == [t + 0.010, t + 0.025, t + 0.030])
        let latencies = samples.latencies()
        try #require(latencies.count == 1)
        #expect(abs(latencies[0] - 0.020) < 0.000001)
        monitor.startRecording()
        display(t + 0.04, t - 1, t - 1)
        #expect(monitor.stopRecording().latencies().isEmpty)
        // A late callback from a canvas that no longer owns this tab cannot affect a new recording.
        let replacement = CanvasNSView(session: canvas.session)
        monitor.startRecording()
        let next = CACurrentMediaTime()
        display(next + 0.01, next, next)
        #expect(canvas.session.canvasHost === replacement)
        #expect(monitor.stopRecording().frames.isEmpty)
        canvas.measuresPresentations = false
        #expect(canvas.renderer.onPresentationResult == nil)
    }

    /// Runs the main run loop (display link) and lets main-actor tasks (preparation, completions) in between.
    private func pump(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            spin()
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    private func spin() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }

    /// Pumps until `done` holds or `timeout` passes. The full suite's main-actor sweeps (the tool harnesses run
    /// for over a minute) and other builds can delay frames; the wait ends as soon as `done` holds.
    private func pump(until done: () -> Bool, timeout: Double) async {
        _ = await eventually(within: timeout, step: spin, done)
    }

    @Test func canvasSwitchesBetweenTaggedAndEnginePresentation() throws {
        _ = NSApplication.shared
        let entry = try #require(ProfileCatalog.entry(id: "rgb.prophoto"))
        guard case .available(let profile, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected catalog RGB profile")
        }
        let working = try WorkingColorProfile(bytes: profile.bytes, origin: .assigned)
        let view = MTKView()
        let renderer = CanvasRenderer(view: view)
        let defaultDocument = Document(size: IntSize(width: 32, height: 32))
        renderer.document = defaultDocument
        let layer = try #require(view.layer as? CAMetalLayer)
        #expect(layer.colorspace == defaultDocument.colorSpace)
        renderer.document = try defaultDocument.assigningRGBProfile(working)
        #expect(layer.colorspace?.name == CGColorSpace.extendedLinearDisplayP3)
        renderer.document = defaultDocument
        #expect(layer.colorspace == defaultDocument.colorSpace)
    }

    /// A frame already prepared for the old press profile isn't shown after another one is assigned.
    @Test func assigningAPressProfileReplacesTheFrame() throws {
        let size = IntSize(width: 8, height: 8)
        let document = Document(size: size, inkFormat: .cmyk8, profile: try .generic(), background: .paper(.cmyk8))
        var assigned = document
        assigned.cmykProfile = try CMYKProfile(bytes: ProfileFixtures.cmyk(description: "Another press"), origin: .assigned)
        #expect(CanvasRenderer.changesDisplayEncoding(from: document, to: assigned))
        var painted = document
        painted.layers.append(Layer(name: "Ink", content: .inks(CMYKRaster(format: .cmyk8))))
        #expect(!CanvasRenderer.changesDisplayEncoding(from: document, to: painted))
        #expect(CanvasRenderer.changesDisplayEncoding(from: document, to: Document(size: size)))
        #expect(CanvasRenderer.changesDisplayEncoding(from: nil, to: document))
    }

    @Test func extendedRangeFollowsDocumentDepthAndVisibility() throws {
        _ = NSApplication.shared
        let view = MTKView()
        let renderer = CanvasRenderer(view: view)
        let layer = try #require(view.layer as? CAMetalLayer)
        let size = IntSize(width: 32, height: 32)
        let sdr = Document(size: size)
        let hdr = Document(size: size, pixelFormat: .rgba32f)
        renderer.setWindowVisible(true)
        renderer.document = sdr
        #expect(!layer.wantsExtendedDynamicRangeContent)
        renderer.document = hdr
        #expect(layer.wantsExtendedDynamicRangeContent)
        #expect(layer.colorspace.map(CGColorSpaceUsesExtendedRange) == true)
        #expect((renderer.antsLayer as? CAMetalLayer)?.wantsExtendedDynamicRangeContent == false)
        renderer.setWindowVisible(false)
        #expect(!layer.wantsExtendedDynamicRangeContent)
        renderer.setWindowVisible(true)
        #expect(layer.wantsExtendedDynamicRangeContent)
        renderer.updateDocument(sdr, dirty: nil)
        #expect(!layer.wantsExtendedDynamicRangeContent)
        #expect(layer.colorspace == sdr.colorSpace)
        renderer.document = Document(size: size, pixelFormat: .rgba16u)
        #expect(!layer.wantsExtendedDynamicRangeContent)
    }

    @Test func checkerFollowsDocumentOriginAndAxesAtEightPoints() throws {
        _ = NSApplication.shared
        let size = IntSize(width: 64, height: 64)
        let document = Document(size: size, background: nil)
        let view = MTKView(frame: CGRect(origin: .zero, size: size.cgSize), device: MetalContext.shared.device)
        let renderer = CanvasRenderer(view: view)
        renderer.document = document
        var viewport = Viewport(center: CGPoint(x: 32, y: 32))
        let original = try drawablePixels(document, renderer: renderer, viewport: viewport, size: size)
        let light = original.pixel(1, 1), dark = original.pixel(9, 1)
        try #require(light != dark)

        viewport.center.x -= 3
        let panned = try drawablePixels(document, renderer: renderer, viewport: viewport, size: size)
        #expect(panned.pixel(10, 1) == light && panned.pixel(11, 1) == dark)
        viewport.center.x += 3
        viewport.rotation = .pi / 2
        let rotated = try drawablePixels(document, renderer: renderer, viewport: viewport, size: size)
        #expect(rotated.pixel(62, 7) == light && rotated.pixel(62, 8) == dark)
        viewport.rotation = 0
        viewport.zoom = 2
        viewport.pixelAspect = 1.5
        viewport.center = CGPoint(x: 10, y: 16)
        let zoomed = try drawablePixels(document, renderer: renderer, viewport: viewport, size: size)
        #expect(zoomed.pixel(9, 7) == light && zoomed.pixel(10, 7) == dark)
        #expect(zoomed.pixel(9, 8) == dark && zoomed.pixel(10, 8) == light)
    }

    @Test func float32SRGBDrawablePreservesExtendedColor() throws {
        _ = NSApplication.shared
        let size = IntSize(width: 16, height: 16)
        let color = RGBA(r: 1.5, g: -0.2, b: 0.5)
        let document = Document(size: size, pixelFormat: .rgba32f, background: color)
        let view = MTKView(frame: CGRect(origin: .zero, size: size.cgSize), device: MetalContext.shared.device)
        let renderer = CanvasRenderer(view: view)
        renderer.document = document
        let layer = try #require(view.layer as? CAMetalLayer)
        let viewport = Viewport(zoom: 1, center: CGPoint(x: 8, y: 8))
        let pixels = try drawablePixels(document, renderer: renderer, viewport: viewport, size: size)
        let pixel = pixels.pixel(8, 8)
        #expect(pixel == SIMD4(1.5, Float(Float16(-0.2)), 0.5, 1))
        let space = try #require(layer.colorspace)
        #expect(space.name == CGColorSpace.extendedSRGB)
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        func displayLight(_ sample: SIMD4<Float>) throws -> [CGFloat] {
            let tagged = try #require(CGColor(colorSpace: space,
                components: [CGFloat(sample.x), CGFloat(sample.y), CGFloat(sample.z), 1]))
            return try #require(tagged.converted(to: linear, intent: .relativeColorimetric, options: nil)?.components)
        }
        let displayed = try displayLight(pixel)
        for c in 0..<3 {
            #expect(abs(displayed[c] - TransferFunction.sRGB.decode(Double(pixel[c]))) < 0.003)
        }

        renderer.setExposure(1)
        let gained = try drawablePixels(document, renderer: renderer, viewport: viewport, size: size).pixel(8, 8)
        let gainedLight = try displayLight(gained)
        for c in 0..<3 { #expect(abs(gainedLight[c] - 2 * displayed[c]) < 0.01) }
    }

    @Test func legacyManagedProfileKeepsHighlightsBeyondItsCurveDomain() throws {
        _ = NSApplication.shared
        let size = IntSize(width: 16, height: 16)
        let entry = try #require(ProfileCatalog.entry(id: "rgb.prophoto"))
        guard case .available(let profile, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected catalog RGB profile")
        }
        let working = try WorkingColorProfile(bytes: profile.bytes, origin: .assigned)
        let document = Document(size: size, workingProfile: working, pixelFormat: .rgba32f, background: RGBA(white: 4))
        let view = MTKView(frame: CGRect(origin: .zero, size: size.cgSize), device: MetalContext.shared.device)
        let renderer = CanvasRenderer(view: view)
        renderer.document = document
        let layer = try #require(view.layer as? CAMetalLayer)
        #expect(layer.colorspace?.name == CGColorSpace.extendedLinearDisplayP3)
        let viewport = Viewport(zoom: 1, center: CGPoint(x: 8, y: 8))
        let zero = try drawablePixels(document, renderer: renderer, viewport: viewport, size: size).pixel(8, 8)
        #expect(zero.x > 3.99)
        renderer.setExposure(1)
        let gained = try drawablePixels(document, renderer: renderer, viewport: viewport, size: size).pixel(8, 8)
        #expect(gained == SIMD4(zero.x * 2, zero.y * 2, zero.z * 2, 1))
    }

    @Test(arguments: [ColorMode.rgb, .grayscale])
    func float32ViewExposureReachesDrawableButNotFile(mode: ColorMode) async throws {
        _ = NSApplication.shared
        let size = IntSize(width: 32, height: 32)
        let entry = try #require(ProfileCatalog.entry(id: "rgb.srgb.linear"))
        guard case .available(let profile, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected linear RGB")
        }
        let working = try WorkingColorProfile(bytes: profile.bytes, origin: .assigned)
        var document = Document(size: size, workingProfile: working, pixelFormat: .rgba32f, background: nil)
        let active = try #require(document.activeLayerID)
        let patch = IntRect(x: 4, y: 4, width: 16, height: 16)
        document.updateLayer(active) { layer in
            layer.withPixels { $0.surface.fill(premultiplied: SIMD4(4, 4, 4, 1), in: patch) }
            layer.mask = LayerMask(size: size, fill: 255)
            layer.locks = [.position, .pixels]
        }
        document.layers.append(Layer.pixels("Hidden", format: .rgba32f))
        document.layers[document.layers.count - 1].isVisible = false
        document.colorMode = mode
        let app = exposureApp()
        let session = EditorSession(document: document, name: "Exposure", app: app)
        let other = EditorSession(document: document, name: "Other", app: app)
        let container = CanvasContainerView(session: session)
        let renderer = try #require(container.canvas.renderer)
        let drawableSize = IntSize(width: 64, height: 64)
        let viewport = Viewport(zoom: 1, center: CGPoint(x: 16, y: 16))
        let history = session.history.current.id
        let revision = session.documentRevision
        #expect(session.resetExposureReason != nil)
        let original = try drawablePixels(document, renderer: renderer, viewport: viewport, size: drawableSize)
        #expect(original.pixel(26, 26).x == 4)

        session.setViewExposure(1)
        try #require(await eventually { renderer.exposureGain == 2 })
        let gained = try drawablePixels(document, renderer: renderer, viewport: viewport, size: drawableSize)
        #expect(gained.pixel(26, 26).x == 8)
        #expect(gained.pixel(4, 4) == original.pixel(4, 4)) // pasteboard
        #expect(gained.pixel(40, 40) == original.pixel(40, 40)) // checkerboard
        #expect(session.resetExposureReason == nil)
        session.setViewExposure(1)
        app.activeSession = session
        app.activeSession = other
        #expect(other.viewExposure == 0)
        app.activeSession = session
        #expect(session.viewExposure == 1)
        #expect(session.history.current.id == history)
        #expect(session.documentRevision == revision)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Exposure-\(UUID()).chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(session.document, to: url)
        let reopened = try DocumentIO.read(from: url)
        let location = IntPoint(x: 10, y: 10)
        #expect(reopened.layer(active)?.raster?.pixel(atDocument: location) == SIMD4(4, 4, 4, 1))

        let zoomedOut = Viewport(zoom: 0.25, center: CGPoint(x: 16, y: 16))
        let small = IntSize(width: 8, height: 8)
        let coarse = CanvasTarget(rect: document.bounds, grid: DisplayGrid(factor: 4))
        let reduced = try drawablePixels(document, renderer: renderer, viewport: zoomedOut, size: small, target: coarse)
        #expect(reduced.pixel(2, 2).x == 8)

        // Seed the shared overview through normal rendering, then sample a pixel outside the viewport texture.
        try Compositor().renderViewportFrame(document, viewport: viewport, viewSize: drawableSize.cgSize,
                                             backingScale: 1, dirty: nil)
        let clipped = CanvasTarget(rect: IntRect(x: 0, y: 0, width: 8, height: 32), grid: .full)
        let overview = try drawablePixels(document, renderer: renderer, viewport: viewport,
                                          size: drawableSize, target: clipped)
        #expect(overview.pixel(26, 26).x == 8)

        let raster = try #require(document.layer(active)?.raster)
        let source = TransformPreview.Source(layerID: active, raster: raster, bounds: patch, remainder: nil, selection: nil)
        let bounds = IntRect(x: 8, y: 4, width: 16, height: 16)
        let quad = [CGPoint(x: 8, y: 4), CGPoint(x: 24, y: 4), CGPoint(x: 24, y: 20), CGPoint(x: 8, y: 20)]
        var inverse = matrix_identity_double3x3
        inverse.columns.2.x = -4
        let preview = TransformPreview(source: source, quad: quad, inverse: inverse, bounds: bounds,
                                       linkedMaskBounds: nil, nearest: true, isIdentity: false)
        let transformed = try drawablePixels(document, renderer: renderer, viewport: viewport,
                                             size: drawableSize, transform: preview)
        #expect(transformed.pixel(32, 27).x == 8)
        #expect(transformed.pixel(24, 20) == SIMD4(1, 1, 1, 1)) // handle
    }

    private func exposureApp() -> AppModel {
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("CanvasExposure")), files: [])
        return app
    }

    @Test func exposureFollowsDepthConversionUndoAndRedo() async throws {
        _ = NSApplication.shared
        let document = Document(size: IntSize(width: 32, height: 32))
        let session = EditorSession(document: document, name: "Depth change", app: exposureApp())
        let container = CanvasContainerView(session: session)
        let renderer = try #require(container.canvas.renderer)
        let layer = try #require(container.canvas.layer as? CAMetalLayer)
        renderer.setWindowVisible(true)
        #expect(!layer.wantsExtendedDynamicRangeContent)
        session.setViewExposure(1)
        #expect(session.statusMessage?.contains("32-bit") == true)
        #expect(session.viewExposure == 0)

        session.convertMode(to: .rgb, depth: .thirtyTwo)
        try #require(await eventually { layer.wantsExtendedDynamicRangeContent })
        session.setViewExposure(30)
        #expect(session.viewExposure == 10)
        session.setViewExposure(-30)
        #expect(session.viewExposure == -10)
        session.setViewExposure(.infinity)
        #expect(session.viewExposure == -10)
        session.setViewExposure(1)
        try #require(await eventually { renderer.exposureGain == 2 })
        session.undo()
        #expect(!layer.wantsExtendedDynamicRangeContent)
        #expect(session.exposureUnavailableReason != nil)
        session.redo()
        #expect(layer.wantsExtendedDynamicRangeContent)
        #expect(session.viewExposure == 1)
        session.setViewExposure(0)
        try #require(await eventually { renderer.exposureGain == 1 })
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func exposureFieldFollowsStatusBarDepth(colorScheme: ColorScheme) async throws {
        let session = EditorSession(document: Document(size: IntSize(width: 8, height: 8)),
                                    name: "Exposure field", app: exposureApp())
        let panel = HostedPanel(StatusBar().environment(session).environment(\.colorScheme, colorScheme),
                                size: CGSize(width: 700, height: 32), hasKeyboard: true)
        defer { panel.close() }
        #expect(panel.field("Exposure") == nil)
        session.convertMode(to: .rgb, depth: .thirtyTwo)
        try #require(await eventually(step: panel.settle) { panel.field("Exposure")?.isEnabled == true })
        #expect(panel.field("Exposure")?.help.contains("stops") == true)
        #expect(panel.type("1.5", into: "Exposure"))
        #expect(session.viewExposure == 1.5)
        session.undo()
        #expect(await eventually(step: panel.settle) { panel.field("Exposure") == nil })
    }

    private func drawablePixels(_ document: ChromaCore.Document, renderer: CanvasRenderer, viewport: Viewport,
                                size: IntSize, target: CanvasTarget? = nil,
                                transform: TransformPreview? = nil) throws -> PixelBuffer {
        let context = renderer.compositor.context
        let layer = try #require(renderer.view?.layer as? CAMetalLayer)
        layer.drawableSize = size.cgSize
        layer.framebufferOnly = false
        let drawable = try #require(layer.nextDrawable())
        let worker = CanvasPreparation(compositor: Compositor())
        let frame = try #require(try worker.prepare(document, dirty: nil, selection: nil,
            pixelFormat: drawable.texture.pixelFormat, target: target, transform: transform))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let command = try context.makeFrameCommand(label: "Float32 drawable test")
        try #require(encodeCanvasFrame(frame, into: pass, command: command, viewport: viewport, viewSize: size.cgSize,
            drawableSize: size, pasteboard: RGBA(white: 0.16).premultiplied, displaysGrid: false,
            transformStyle: .benchmark, exposureGain: renderer.exposureGain))
        try command.complete()
        return context.readback(drawable.texture)
    }

    @Test func grayscaleCanvasUsesLinearP3AcrossProfileAssignment() throws {
        _ = NSApplication.shared
        let entry = try #require(ProfileCatalog.entry(id: "gray.gain-20"))
        guard case .available(let profile, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Expected catalog grayscale profile")
        }
        let dotGain = try WorkingColorProfile(bytes: profile.bytes, origin: .assigned)
        let view = MTKView()
        let renderer = CanvasRenderer(view: view)
        var gray = Document(size: IntSize(width: 32, height: 32), workingProfile: .genericGray())
        gray.colorMode = .grayscale
        renderer.document = gray
        let layer = try #require(view.layer as? CAMetalLayer)
        #expect(layer.colorspace?.name == CGColorSpace.extendedLinearDisplayP3)
        renderer.document = try gray.assigningGrayProfile(dotGain)
        #expect(layer.colorspace?.name == CGColorSpace.extendedLinearDisplayP3)
        #expect(layer.colorspace?.model == .rgb)
    }

    @Test func idlePaintReachesTheWorkerBeforeTheInputHandlerReturns() async throws {
        _ = NSApplication.shared
        let view = MTKView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 128, height: 128),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let renderer = CanvasRenderer(view: view)
        let doc = Document(size: IntSize(width: 128, height: 128), background: .white)
        renderer.viewport = .fit(doc.size, in: view.bounds.size)
        renderer.document = doc
        var frames = 0
        renderer.onFrameRendered = { frames += 1 }
        renderer.setWindowVisible(true)
        defer { renderer.setWindowVisible(false) }
        await pump(until: { frames > 0 }, timeout: 30)
        try #require(frames > 0)
        let before = frames
        let dab = IntRect(x: 10, y: 10, width: 16, height: 16)
        let down = CACurrentMediaTime()
        renderer.updateDocument(doc, dirty: dab, paintTimestamp: down)
        #expect(renderer.preparing)
        // A burst while preparation is running still shares one follow-up frame.
        renderer.updateDocument(doc, dirty: dab, paintTimestamp: down + 0.004)
        renderer.updateDocument(doc, dirty: dab, paintTimestamp: down + 0.008)
        await pump(until: { frames >= before + 2 }, timeout: 3)
        await pump(0.05)
        #expect(frames == before + 2)
        // Even a free worker keeps the usual event coalescing during a stroke.
        renderer.updateDocument(doc, dirty: dab, paintTimestamp: down + 0.016)
        #expect(!renderer.preparing)
        await pump(until: { frames > before + 2 }, timeout: 3)
        #expect(frames == before + 3)
    }

    @Test func canvasPresentsAfterDrawableResizeAndPan() async throws {
        _ = NSApplication.shared
        let session = EditorSession(document: Document(size: IntSize(width: 1920, height: 1080), background: .white),
                                    name: "Resize", app: AppModel())
        let container = CanvasContainerView(session: session)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 1100, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        container.layoutSubtreeIfNeeded()
        let canvas = container.canvas
        // A test process has no on-screen windows; occlusion never reports visible.
        canvas.renderer.setWindowVisible(true)
        var frames = 0
        let previous = canvas.renderer.onFrameRendered
        canvas.renderer.onFrameRendered = { previous?(); frames += 1 }
        session.placeImage(PixelBuffer(width: 900, height: 1000, fill: RGBA(r: 0.2, g: 0.3, b: 0.8)),
                           named: "Layer 1", centeredAt: CGPoint(x: 600, y: 600))
        await pump(until: { frames > 0 }, timeout: 90)
        try #require(frames > 0, "no initial frame")

        // Narrow the canvas, as when a panel opens beside it.
        window.setContentSize(NSSize(width: 820, height: 650))
        container.layoutSubtreeIfNeeded()
        await pump(0.5)
        let layer = try #require(canvas.layer as? CAMetalLayer)
        #expect(layer.drawableSize == canvas.drawableSize)
        let backingSize = canvas.convertToBacking(canvas.bounds).size
        #expect(abs(layer.drawableSize.width - backingSize.width) <= 1)
        #expect(abs(layer.drawableSize.height - backingSize.height) <= 1)
        #expect(session.canvasBackingScale == Double(window.backingScaleFactor))

        let beforePan = frames
        var v = session.viewport
        v.pan(by: CGPoint(x: 96, y: -30))
        canvas.setViewport(v, animated: false)
        await pump(until: { frames > beforePan }, timeout: 90)
        #expect(frames > beforePan, "the pan after a resize presented no frame")
    }

    @Test func displayZoomUsesDevicePixelsForReadoutAndCommands() {
        let session = EditorSession(document: Document(size: IntSize(width: 1500, height: 500)),
                                    name: "Zoom", app: AppModel())
        session.canvasBackingScale = 2
        session.viewport.zoom = 0.72
        #expect(StatusBarFormat.zoom(session.viewSummary.zoom) == "144%")
        session.actualPixels()
        #expect(session.viewport.zoom == 0.5)
        #expect(session.viewSummary.zoom == 1)
        session.zoomIn()
        #expect(session.viewport.zoom == 1)
        #expect(session.viewSummary.zoom == 2)
        session.setDisplayZoom(1.44)
        #expect(session.viewport.zoom == 0.72)
        session.canvasBackingScale = 1
        #expect(session.viewSummary.zoom == 0.72)
    }

    @Test func selectionAntsAlignInHostedFlippedCanvasAndUnflippedMTKView() async throws {
        _ = NSApplication.shared
        let size = IntSize(width: 1000, height: 800)
        // Top-left selection so any vertical flip puts the ants near the bottom of the canvas.
        let selectionRect = IntRect(x: 100, y: 40, width: 200, height: 100)
        let selection = Selection(rect: selectionRect, canvas: size)

        // 1. Real app hierarchy: SwiftUI CanvasView → flipped CanvasContainerView → flipped CanvasNSView.
        // AppKit leaves CanvasNSView's backing CAMetalLayer with isGeometryFlipped == false because its
        // superlayer is already flipped, while contentsAreFlipped() is true.
        let session = EditorSession(document: Document(size: size, background: .white),
                                    name: "Ants", app: AppModel())
        let hosting = NSHostingView(rootView: CanvasView(session: session).frame(width: 1000, height: 800))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 1000, height: 800),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        hosting.layoutSubtreeIfNeeded()
        await pump(until: { session.canvasHost is CanvasNSView }, timeout: 10)
        await pump(0.1)
        let canvas = try #require(session.canvasHost as? CanvasNSView)
        canvas.renderer.setWindowVisible(true)
        var frames = 0
        let previous = canvas.renderer.onFrameRendered
        canvas.renderer.onFrameRendered = { previous?(); frames += 1 }

        session.setSelection(selection, name: "Rectangular Marquee")
        await pump(until: { frames > 0 && canvas.renderer.antsLayer?.isHidden == false }, timeout: 30)

        let antsLayer = try #require(canvas.renderer.antsLayer)
        let superlayer = try #require(antsLayer.superlayer)
        #expect(!antsLayer.isHidden)
        #expect(!superlayer.isGeometryFlipped)
        #expect(superlayer.contentsAreFlipped())

        let expectedViewRect = selectionRect.insetBy(dx: -1, dy: -1).cgRect
            .applying(session.viewport.transform(viewSize: canvas.bounds.size))
        let expectedInWindow = canvas.convert(expectedViewRect, to: nil)
        var root: CALayer = antsLayer
        while let parent = root.superlayer { root = parent }
        let actualInRoot = antsLayer.convert(antsLayer.bounds, to: root)
        #expect(abs(actualInRoot.minX - expectedInWindow.minX) <= 2)
        #expect(abs(actualInRoot.minY - expectedInWindow.minY) <= 2)
        #expect(abs(actualInRoot.width - expectedInWindow.width) <= 2)
        #expect(abs(actualInRoot.height - expectedInWindow.height) <= 2)

        // 2. Standalone unflipped MTKView (y-up backing layer: contentsAreFlipped() == false).
        let unflipped = MTKView(frame: .zero, device: MetalContext.shared.device)
        let renderer = CanvasRenderer(view: unflipped)
        let unflippedWindow = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 1000, height: 800),
                                       styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        unflippedWindow.isReleasedWhenClosed = false
        unflippedWindow.contentView = unflipped
        unflippedWindow.orderFrontRegardless()
        defer { unflippedWindow.orderOut(nil) }
        unflipped.layoutSubtreeIfNeeded()
        renderer.document = Document(size: size, background: .white)
        renderer.viewport = .fit(size, in: unflipped.bounds.size)
        renderer.selection = selection
        renderer.setWindowVisible(true)
        var unflippedFrames = 0
        renderer.onFrameRendered = { unflippedFrames += 1 }
        await pump(until: { unflippedFrames > 0 && renderer.antsLayer?.isHidden == false }, timeout: 30)

        let unflippedAnts = try #require(renderer.antsLayer)
        let unflippedSuper = try #require(unflippedAnts.superlayer)
        #expect(!unflippedAnts.isHidden)
        #expect(!unflippedSuper.contentsAreFlipped())
        let expectedUnflipped = selectionRect.insetBy(dx: -1, dy: -1).cgRect
            .applying(renderer.viewport.transform(viewSize: unflipped.bounds.size))
        let expectedUnflippedYUp = CGRect(x: expectedUnflipped.minX,
                                          y: unflipped.bounds.height - expectedUnflipped.maxY,
                                          width: expectedUnflipped.width, height: expectedUnflipped.height)
        let expectedUnflippedInWindow = unflipped.convert(expectedUnflippedYUp, to: nil)
        var unflippedRoot: CALayer = unflippedAnts
        while let parent = unflippedRoot.superlayer { unflippedRoot = parent }
        let actualUnflipped = unflippedAnts.convert(unflippedAnts.bounds, to: unflippedRoot)
        #expect(abs(actualUnflipped.minX - expectedUnflippedInWindow.minX) <= 2)
        #expect(abs(actualUnflipped.minY - expectedUnflippedInWindow.minY) <= 2)
        #expect(abs(actualUnflipped.width - expectedUnflippedInWindow.width) <= 2)
        #expect(abs(actualUnflipped.height - expectedUnflippedInWindow.height) <= 2)
    }
}
