import ChromaCore
@testable import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor @Suite struct FreeTransformDragBenchmark {
    @Test func sizedTransformDrag() throws {
        guard let count = ProcessInfo.processInfo.environment["CHROMA_TRANSFORM_DRAG_LAYERS"].flatMap(Int.init),
              count == 1 || count == 20 else { return }
        let bends = ProcessInfo.processInfo.environment["CHROMA_TRANSFORM_DRAG_WARP"] == "1"
        let size = bends ? IntSize(width: 6000, height: 4000) : IntSize(width: 4000, height: 3000)
        var raster = RasterContent(format: .rgba8)
        raster.surface.fill(premultiplied: SIMD4(0.2, 0.3, 0.4, 0.75), in: IntRect(size: size))
        let layers = (0..<count).map { index in
            var placed = raster
            placed.offset = IntPoint(x: index, y: index)
            return Layer(name: "Layer \(index + 1)", content: .pixels(placed))
        }
        var document = Document(size: size, layers: layers)
        document.selectedLayerIDs = Set(layers.map(\.id))
        let app = AppModel()
        app.openWindow = nil
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("transform-drag")), files: [])
        let session = EditorSession(document: document, name: "Free Transform Drag", app: app)
        let view = CGSize(width: 1512, height: 900)
        let fit = Viewport.fit(size, in: view)
        session.viewport = fit
        let canvas = Compositor()
        try canvas.renderViewportFrame(session.document, viewport: fit, viewSize: view, dirty: nil)

        SelectionTools.beginFreeTransform(session, mode: bends ? .warp : nil)
        let tool = session.activeTool
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        tool.mouseDown(ToolEvent(location: center, modifiers: .control), session)
        defer { tool.cancelPending(session) }

        // A bend that is already strong, so the grid is as fine as it gets.
        if bends { tool.mouseDragged(ToolEvent(location: center + CGPoint(x: 700, y: -900), modifiers: .control), session) }
        let reach = bends ? CGPoint(x: 700, y: -900) : .zero, name = bends ? "warp" : "sized_transform"
        var events: [Double] = []
        var frames: [Double] = []
        for i in 1...32 {
            let point = center + reach + CGPoint(x: Double(i) * 2.25, y: Double(i) * 0.75)
            let event = ToolEvent(location: point, modifiers: .control, timestamp: Double(i) / 120)
            events.append(Bench.time { tool.mouseDragged(event, session) })
            if i.isMultiple(of: 2) {
                let elapsed = try Bench.time {
                    try canvas.renderViewportFrame(session.document, viewport: fit, viewSize: view,
                                                   dirty: .zero, transform: session.transformPreview)
                }
                if i > 2 { frames.append(elapsed) }
            }
        }
        #expect(session.transformPreview != nil)
        Bench.reportFrames("\(name)_\(count)_event_main", Array(events.dropFirst(2)), max: true)
        Bench.reportFrames("\(name)_\(count)_frame", frames)
        guard bends else { return }
        let close = Viewport(zoom: 1, center: center)
        var closeFrames: [Double] = []
        for i in 1...16 {
            tool.mouseDragged(ToolEvent(location: center + reach + CGPoint(x: Double(i) * 3, y: Double(i)), modifiers: .control), session)
            let elapsed = try Bench.time {
                try canvas.renderViewportFrame(session.document, viewport: close, viewSize: view, dirty: .zero, transform: session.transformPreview)
            }
            if i > 2 { closeFrames.append(elapsed) }
        }
        Bench.reportFrames("\(name)_\(count)_frame_100", closeFrames)
        Bench.report("\(name)_\(count)_commit_ms", Bench.time { tool.commitPending(session) })
    }

    /// The resource benchmarks' drag ends with a finished frame and leaves no preview behind.
    @Test func dragBenchmarkSmoke() throws {
        let defaults = TestDefaults.make("transform-drag-smoke")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.toolOptions.selection.interpolation = .bilinear
        let layer = Layer.pixels("Picture", buffer: PixelBuffer(width: 48, height: 40, fill: .black), at: IntPoint(x: 42, y: 43))
        let document = Document(size: IntSize(width: 200, height: 180), layers: [layer])
        let session = EditorSession(document: document, name: "Free Transform", app: app, viewDefaults: defaults)
        let canvas = Compositor()
        let context = BenchContext(baseline: 0, session: session, canvas: canvas, paintLayer: layer.id)
        try context.transformDrag()
        #expect(canvas.benchmarkFrameIsFinal)
        #expect(session.transformPreview == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_FEATHER_DRAG"] == "1"))
    func measureLinkedMaskDrag() throws {
        let size = IntSize(width: 6000, height: 4000)
        let defaults = TestDefaults.make("feather-measure")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.toolOptions.selection.interpolation = .bilinear
        var raster = RasterContent(format: .rgba8)
        raster.surface.fill(premultiplied: SIMD4(0.2, 0.3, 0.4, 1), in: IntRect(size: size))
        var picture = Layer(name: "Picture", content: .pixels(raster))
        var mask = LayerMask(size: size)
        var bytes = GrayBuffer(size: size)
        bytes.data.withUnsafeMutableBufferPointer { data in
            for y in 0..<size.height {
                for x in 0..<size.width {
                    data[y * size.width + x] = UInt8(truncatingIfNeeded: (x &* 57) ^ (y &* 101) ^ (x / 19 &* (y / 37)))
                }
            }
        }
        mask.buffer = bytes
        picture.mask = mask
        let view = CGSize(width: 1280, height: 800)
        let pivot = CGPoint(x: size.width / 2, y: size.height / 2)
        func drag(radius: Double, zoom: Double) throws -> () throws -> (frames: [Double], events: [Double]) {
            var layer = picture
            layer.mask?.adjustments = MaskAdjustments(feather: radius)
            var document = ChromaCore.Document(size: size, pixelFormat: .rgba8, layers: [layer])
            document.setActiveLayer(layer.id)
            let session = EditorSession(document: document, name: "Mask drag", app: app, viewDefaults: defaults)
            let viewport = Viewport(zoom: zoom, center: pivot)
            session.viewport = viewport
            SelectionTools.beginFreeTransform(session)
            let tool = session.activeTool
            tool.mouseDown(ToolEvent(location: pivot, modifiers: .control, timestamp: 0), session)
            let canvas = Compositor()
            var serial = 0
            return {
                try autoreleasepool {
                    var frames: [Double] = [], events: [Double] = []
                    for index in 1...13 {
                        serial += 1
                        let point = pivot + CGPoint(x: Double(index) * 2.25, y: Double(index) * 0.75)
                        let event = ToolEvent(location: point, modifiers: .control, timestamp: Double(serial) / 60)
                        let eventTime = Bench.time { tool.mouseDragged(event, session) }
                        let frameTime = try Bench.time {
                            try canvas.renderViewportFrame(session.document, viewport: viewport, viewSize: view,
                                backingScale: 1, dirty: .zero, transform: session.transformPreview)
                        }
                        if index > 3 { frames.append(frameTime); events.append(eventTime) }
                    }
                    try #require(canvas.benchmarkFrameIsFinal && session.transformPreview?.isIdentity == false)
                    return (frames, events)
                }
            }
        }
        for zoom in [Viewport.fit(size, in: view).zoom, 1.0] {
            for radius in [5.0, 50.0, 250.0, 1000.0] {
                let standard = try drag(radius: 0, zoom: zoom)
                let feather = try drag(radius: radius, zoom: zoom)
                // Balanced seeded order distributes thermal and scheduler drift between the variants.
                let featherFirst = [false, true, true, false, true, false, false, true, true, false, false, true]
                for (pair, first) in featherFirst.enumerated() {
                    let runs = first ? [("feather", feather), ("standard", standard)] : [("standard", standard), ("feather", feather)]
                    for (name, run) in runs {
                        let results = try run()
                        print("FEATHER_DRAG", zoom, radius, pair, name, Bench.percentile(results.frames, 0.5),
                              Bench.percentile(results.frames, 0.95), Bench.percentile(results.events, 0.5),
                              Bench.percentile(results.events, 0.95))
                    }
                }
            }
        }
    }
}
