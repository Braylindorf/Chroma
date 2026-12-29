import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct MaskEffectsBenchmark {
    private nonisolated static let workload = ProcessInfo.processInfo.environment["CHROMA_BENCH_MASK_EFFECTS"]

    @Test(.enabled(if: workload == "1" || workload == "plain" || workload == "pixels"))
    func maskStrokeWithShadow() async throws {
        let size = IntSize(width: 6000, height: 4000)
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: size.width, height: size.height, fill: .white),
                                 format: .rgba8)
        layer.mask = LayerMask(size: size)
        layer.style = LayerStyle()
        layer.style?.dropShadow = DropShadowEffect()
        layer.style?.dropShadow?.size = 50
        let paintsMask = Self.workload != "pixels"
        if Self.workload == "plain" { layer.style = nil }
        let defaults = TestDefaults.make("mask-effects-benchmark")
        let app = AppModel(swatchDefaults: defaults)
        app.openWindow = nil
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba8, layers: [layer]),
                                    name: "Mask effects benchmark", app: app, viewDefaults: defaults)
        session.paintTarget = paintsMask ? .mask : .pixels
        session.setActiveTool(.brush)
        session.app.foregroundColor = .black
        session.app.toolOptions.paint.brush = BrushSettings(diameter: 36, hardness: 0.75, spacing: 0.1)
        let compositor = Compositor()
        let view = CGSize(width: 1200, height: 800)
        let viewport = Viewport(zoom: 1, center: CGPoint(x: 3000, y: 2000))
        _ = try compositor.renderViewportFramesUntilRefined(session.document, viewport: viewport, viewSize: view,
                                                            backingScale: 1, dirty: nil)
        var dirty: IntRect?
        session.onInvalidate = { dirty = dirty.union($0) }
        let tool = session.activeTool
        func event(_ dab: Int) -> ToolEvent {
            ToolEvent(location: CGPoint(x: 2770 + dab * 16, y: 2010), timestamp: Double(dab) / 120)
        }
        tool.mouseDown(event(0), session)
        func revision() -> UInt64? {
            let layer = session.document.activeLayer
            return paintsMask ? layer?.mask?.revision : layer?.raster?.surface.storageRevision
        }
        var samples: [Double] = []
        for dab in 1...24 {
            let previous = revision()
            tool.mouseDragged(event(dab), session)
            let published = await eventually {
                revision() != previous && dirty != nil
            }
            try #require(published)
            let rect = try #require(dirty)
            dirty = nil
            samples.append(try Bench.time {
                try compositor.renderViewportFrame(session.document, viewport: viewport, viewSize: view, backingScale: 1, dirty: rect)
            })
        }
        tool.mouseUp(event(24), session)
        session.endPendingToolEdits()
        session.onInvalidate = nil
        let point = IntPoint(x: 2930, y: 2010)
        let edited = session.document.activeLayer
        if paintsMask {
            try #require(edited?.mask?.value(atDocument: point) == 0)
        } else {
            try #require(edited?.raster?.pixel(atDocument: point) == RGBA.black.premultiplied)
        }
        Bench.reportFrames("mask_effects_stroke", samples)
    }
}
