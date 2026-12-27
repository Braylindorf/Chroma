import AppKit
@testable import ChromaTestSupport
import Foundation
import ChromaCore
import ChromaRender
@testable import ChromaTools
@testable import ChromaUI
import Testing

@MainActor
@Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
func gradientFillRasterizeMaskMergeAndUndo(format: PixelFormat) throws {
    let fill = GradientFill(gradient: .twoColor(.clear, RGBA(r: format == .rgba32f ? 4.123456 : 0.823456, g: 0.25, b: 0.13)),
                            style: .linear, angle: 0)
    var layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let size = IntSize(width: 24, height: 13)
    layer.mask = LayerMask(size: size, fill: 137)
    layer.opacity = 0.75
    let paint = Layer.pixels("Paint", format: format)
    let defaults = TestDefaults.make("gradient-fill")
    let app = AppModel(swatchDefaults: defaults)
    let s = EditorSession(document: Document(size: size, pixelFormat: format, layers: [paint, layer]),
                          name: "Gradient Fill", app: app, viewDefaults: defaults)
    let point = IntPoint(x: 18, y: 4)
    let region = IntRect(origin: point, size: IntSize(width: 1, height: 1))
    let expected = CPUComposite(s.document).pixel(at: point)
    let tolerance: Float = format == .rgba8 ? 0.006 : format == .rgba16u ? 0.00003 : 0.000005
    func check(_ expectedPixel: SIMD4<Float>? = nil) throws {
        let reference = expectedPixel ?? expected
        let actual = try #require(s.compositor.samplePrecise(s.document, in: region).colors.first)
        for i in 0..<4 { #expect(abs(actual[i] - reference[i]) <= tolerance) }
    }

    try check()
    s.rasterizeLayer(layer.id)
    #expect(s.document.layer(layer.id)?.raster?.surface.format == format)
    #expect(s.document.layer(layer.id)?.mask?.is16Bit == (format == .rgba16u))
    try check()
    s.undo()
    #expect(s.document.layer(layer.id)?.kind == .gradientFill)
    s.redo()
    #expect(s.document.layer(layer.id)?.kind == .pixels)
    s.undo()
    s.applyMask(layer.id)
    #expect(s.document.layer(layer.id)?.kind == .pixels)
    #expect(s.document.layer(layer.id)?.mask == nil)
    try check()
    s.undo()
    s.mergeDown(layer.id)
    #expect(s.document.layers.count == 1)
    try check()
    s.undo()
    #expect(s.document.layer(layer.id)?.kind == .gradientFill)

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let entry = s.history.current.id
    s.copy(merged: true, to: board)
    #expect(board.data(forType: .png) != nil)
    if format == .rgba16u { #expect(board.string(forType: EditorSession.exact16ClipboardType) != nil) }
    if format == .rgba32f { #expect(board.data(forType: EditorSession.float32ClipboardType) != nil) }
    #expect(s.history.current.id == entry)

    s.flattenImage()
    #expect(s.document.layers.count == 1)
    #expect(s.document.activeLayer?.raster?.surface.format == format)
    let white = SIMD4<Float>(1, 1, 1, 1) * (1 - expected.w)
    try check(expected + white)
    s.undo()
    s.setLocks(layer.id, [.pixels])
    let locked = s.history.current.id
    s.rasterizeLayer(layer.id)
    #expect(s.history.current.id == locked)
    #expect(s.document.layer(layer.id)?.kind == .gradientFill)
}

/// The Magic Wand compares the layer's own 16-bit colors. All eight of these are the same in 8 bits.
@MainActor
@Test func gradientFillWandComparesSixteenBitColors() throws {
    let fill = GradientFill(gradient: .twoColor(RGBA(white: 32768 / 65535), RGBA(white: 32772 / 65535)), angle: 0)
    let layer = Layer(name: "Gradient Fill", content: .gradientFill(fill))
    let defaults = TestDefaults.make("gradient-fill-wand")
    let app = AppModel(swatchDefaults: defaults)
    let s = EditorSession(document: Document(size: IntSize(width: 8, height: 4), pixelFormat: .rgba16u, layers: [layer]),
                          name: "Gradient Fill", app: app, viewDefaults: defaults)
    app.toolOptions.selection.wandTolerance = 0
    app.toolOptions.selection.antiAlias = false
    s.setActiveTool(.magicWand)
    let click = ToolEvent(location: CGPoint(x: 1.5, y: 1.5))
    s.activeTool.mouseDown(click, s)
    s.activeTool.mouseUp(click, s)
    #expect(s.document.selection?.bounds == IntRect(x: 1, y: 0, width: 2, height: 4))
}

/// Beside a pixel layer in a transform, a gradient fill has no place of its own, so its lock doesn't refuse the drag.
@MainActor
@Test func gradientFillStaysPutWhenTransformedWithOthers() throws {
    var fill = Layer(name: "Gradient Fill", content: .gradientFill(GradientFill()))
    fill.locks = [.position]
    let paint = Layer.pixels("Paint", buffer: PixelBuffer(width: 8, height: 8, fill: .white), at: IntPoint(x: 2, y: 2))
    var document = Document(size: IntSize(width: 24, height: 24), layers: [fill, paint])
    document.activeLayerID = paint.id
    document.selectedLayerIDs = [fill.id, paint.id]
    #expect(TransformTarget.interactive.reason(in: document) == nil)
    document.selectedLayerIDs = [fill.id]
    document.activeLayerID = fill.id
    #expect(TransformTarget.interactive.reason(in: document) != nil)
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_BENCH_GRADIENT_FILL"] == "1"))
func gradientFillPairedPanAndBrush() async throws {
    _ = try Bench.warmUpMetal(format: .rgba8)
    let size = IntSize(width: 6000, height: 4000)
    let view = CGSize(width: 1512, height: 900)
    let center = CGPoint(x: 3000, y: 2000)
    let defaults = TestDefaults.make("gradient-fill-bench")
    func measure(gradient: Bool) async throws -> (pan: Double, stroke: Double) {
        let fill = Layer(name: "Fill", content: gradient
            ? .gradientFill(GradientFill(gradient: .twoColor(RGBA(white: 0.25), RGBA(white: 0.75)), angle: 27))
            : .solidColor(RGBA(white: 0.5)))
        let paint = Layer.pixels("Paint", format: .rgba8)
        let document = Document(size: size, pixelFormat: .rgba8, layers: [fill, paint])
        let app = AppModel(swatchDefaults: defaults)
        let session = EditorSession(document: document, name: "Gradient fill benchmark", app: app, viewDefaults: defaults)
        session.selectLayer(paint.id)
        session.setActiveTool(.brush)
        app.toolOptions.paint.brush.diameter = 96
        app.toolOptions.paint.brush.hardness = 0.6
        app.foregroundColor = RGBA(r: 0.9, g: 0.2, b: 0.1)
        let brush = session.activeTool
        let compositor = Compositor()
        let viewport = Viewport(zoom: 1, center: center)
        _ = try compositor.renderViewportFramesUntilRefined(document, viewport: viewport, viewSize: view, dirty: nil)
        func pan(_ i: Int) throws {
            let vp = Viewport(zoom: 1, center: CGPoint(x: center.x + CGFloat((i % 6) * 40), y: center.y))
            try compositor.renderViewportFrame(document, viewport: vp, viewSize: view, dirty: .zero)
        }
        for i in 0..<6 { try pan(i) }
        let pans = try (6..<24).map { i in try Bench.time { try pan(i) } }
        func event(_ i: Int) -> ToolEvent {
            ToolEvent(location: CGPoint(x: 2680 + i * 10, y: 2000), timestamp: Double(i) / 120)
        }
        _ = try compositor.renderViewportFramesUntilRefined(document, viewport: viewport, viewSize: view, dirty: .zero)
        var dirty: IntRect?
        session.onInvalidate = { rect in
            if let rect { dirty = dirty.map { $0.union(rect) } ?? rect }
        }
        brush.mouseDown(event(0), session)
        var frames: [Double] = []
        for i in 1...64 {
            brush.mouseDragged(event(i), session)
            if i.isMultiple(of: 4) {
                let published = await eventually { dirty != nil }
                try #require(published)
                let region = try #require(dirty)
                dirty = nil
                frames.append(try Bench.time {
                    try compositor.renderViewportFrame(session.document, viewport: viewport, viewSize: view, dirty: region)
                })
            }
        }
        brush.mouseUp(event(64), session)
        session.endPendingToolEdits()
        session.onInvalidate = nil
        #expect(session.document.layer(paint.id)?.raster?.surface.isEmpty == false)
        return (Bench.percentile(pans, 0.5), Bench.percentile(frames, 0.5))
    }

    for pair in 0..<12 {
        let firstIsGradient = [false, true, true, false, true, false, true, false, false, true, true, false][pair]
        let first = try await measure(gradient: firstIsGradient)
        let second = try await measure(gradient: !firstIsGradient)
        let (solid, gradient) = firstIsGradient ? (second, first) : (first, second)
        print("GRADIENT_PAIR \(pair + 1) \(solid.pan) \(gradient.pan) \(solid.stroke) \(gradient.stroke)")
    }
}
