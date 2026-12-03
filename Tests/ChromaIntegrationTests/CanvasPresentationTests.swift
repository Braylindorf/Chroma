import AppKit
import ChromaCore
@testable import ChromaRender
@testable import ChromaUI
import Foundation
import MetalKit
import PrismColorApple
import PrismColorCatalog
import PrismColorCore
import QuartzCore
import SwiftUI
import Testing

/// The live canvas keeps presenting through a resize: the renderer acquires drawables from the layer itself, so the
/// layer's drawable size has to follow the view's. Run on both backends (`CHROMA_METAL_BACKEND=legacy`).
@MainActor
@Suite(.serialized) struct CanvasPresentationTests {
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
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end {
            spin()
            try? await Task.sleep(for: .milliseconds(2))
        }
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

    @Test func float32SRGBDrawablePreservesExtendedColor() throws {
        _ = NSApplication.shared
        let size = IntSize(width: 16, height: 16)
        let color = RGBA(r: 1.5, g: -0.2, b: 0.5)
        let document = Document(size: size, pixelFormat: .rgba32f, background: color)
        let context = MetalContext.shared
        let view = MTKView(frame: CGRect(origin: .zero, size: size.cgSize), device: context.device)
        let renderer = CanvasRenderer(view: view)
        renderer.document = document
        let layer = try #require(view.layer as? CAMetalLayer)
        layer.drawableSize = size.cgSize
        layer.framebufferOnly = false
        let drawable = try #require(layer.nextDrawable())
        let frame = try #require(try CanvasPreparation(compositor: Compositor()).prepare(
            document, dirty: nil, selection: nil, pixelFormat: drawable.texture.pixelFormat))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let command = try context.makeFrameCommand(label: "Float32 drawable test")
        let viewport = Viewport(zoom: 1, center: CGPoint(x: 8, y: 8))
        try #require(encodeCanvasFrame(frame, into: pass, command: command, viewport: viewport, viewSize: size.cgSize,
                                       drawableSize: size, pasteboard: .zero, displaysGrid: false))
        try command.complete()
        let pixel = context.readback(drawable.texture).pixel(8, 8)
        #expect(pixel == SIMD4(1.5, Float(Float16(-0.2)), 0.5, 1))
        let space = try #require(layer.colorspace)
        let linear = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let tagged = try #require(CGColor(colorSpace: space, components: [CGFloat(pixel.x), CGFloat(pixel.y), CGFloat(pixel.z), 1]))
        let displayed = try #require(tagged.converted(to: linear, intent: .relativeColorimetric, options: nil)?.components)
        let conversion = try ColorConversion.make(from: document.colorProfile.apple, to: WorkingColorProfile.displayP3.apple,
                                                  options: .init(blackPoint: .iso18619, policy: .chroma))
        let expected = try conversion.linearDisplayP3(SIMD4<Double>(color.premultiplied))
        print("Float32 drawable \(pixel) linear P3 \(displayed) reference \(expected)")
        for c in 0..<3 { #expect(abs(displayed[c] - expected[c]) < 0.003) }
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
