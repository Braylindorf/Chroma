import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
import ChromaUI
import Foundation
import Testing

/// Same complex fixture and real EditorSession brush for half-float and native-word storage.
@MainActor @Suite(.serialized) struct Exact16BrushBenchmark {
    nonisolated private static let variant = ProcessInfo.processInfo.environment["CHROMA_BENCH_EXACT16_BRUSH"]
    nonisolated private static let retouch = ProcessInfo.processInfo.environment["CHROMA_BENCH_EXACT16_RETOUCH"]
        .flatMap(ToolID.init(rawValue:))

    @Test(.enabled(if: variant == "half" || variant == "exact"))
    func brushOnComplexProject() async throws {
        try #require(ResourceBenchmarks.format == .rgba16f)
        let format: PixelFormat = Self.variant == "exact" ? .rgba16u : .rgba16f
        _ = try Bench.warmUpMetal(format: format)
        var fixture = ResourceBenchmarks.makeProject("complex")
        if format == .rgba16u { fixture.convertPixelFormat(to: format) }
        try #require(fixture.size == IntSize(width: 6000, height: 4000) && fixture.allLayers.count == 31)
        let app = AppModel()
        app.openWindow = nil
        let layer = try #require(Self.retouch == nil
            ? fixture.allLayers.last(where: { $0.kind == .pixels })?.id
            : fixture.layers.first?.id)
        let size = fixture.size
        let session = EditorSession(document: fixture, name: "Exact 16 brush", app: app)
        fixture.layers.removeAll()
        session.selectLayer(layer)
        session.setActiveTool(Self.retouch ?? .brush)
        try #require(session.activeToolID == (Self.retouch ?? .brush))
        app.toolOptions.paint.brush.diameter = 200
        app.toolOptions.paint.brush.hardness = 0.3
        if Self.retouch != nil {
            var tip = BrushSettings(diameter: 200, hardness: 0.3, spacing: 0.22)
            tip.flow = 0.5
            app.toolOptions.paint.toning = tip
            app.toolOptions.paint.retouch = tip
            app.toolOptions.paint.mixerBrush.brush = tip
            app.toolOptions.paint.cloneStamp = tip
            app.toolOptions.paint.healingBrush = tip
            app.toolOptions.paint.healing = tip
            app.toolOptions.paint.colorReplacement.brush = tip
            app.toolOptions.paint.spongeMode = .desaturate
        }
        app.foregroundColor = RGBA(r: 0.9, g: 0.2, b: 0.1)

        let tool = session.activeTool
        func sampleSource(for tool: any Tool, start: ToolEvent, in session: EditorSession) {
            guard tool.id == .cloneStamp || tool.id == .healingBrush else { return }
            let donor = CGPoint(x: start.location.x + 64, y: start.location.y - 45)
            tool.mouseDown(ToolEvent(location: donor, modifiers: .option), session)
        }
        let view = CGSize(width: 1512, height: 900)
        let fit = Viewport.fit(size, in: view)
        var full = fit
        full.zoom = 1
        var eventTimes: [Double] = [], finishes: [Double] = []
        for (label, viewport) in [("fit", fit), ("100pct", full)] {
            let compositor = Compositor()
            try compositor.renderViewportFrame(session.document, viewport: viewport, viewSize: view, dirty: nil)
            var dirty: IntRect?
            session.onInvalidate = { rect in
                if let rect { dirty = dirty.map { $0.union(rect) } ?? rect }
            }
            let fitStroke = label == "fit"
            let span = fitStroke ? Double(size.width) * 0.72 : Double(view.width) * 0.8
            let center = viewport.center
            let shift = fitStroke ? -230.0 : 0.0
            func event(_ i: Int) -> ToolEvent {
                let progress = Double(i) / 240
                let u = Self.retouch == nil ? progress : 1 - abs(1 - progress * 2)
                return ToolEvent(location: CGPoint(x: Double(center.x) + span * (u - 0.5),
                                                   y: Double(center.y) + shift + sin(u * 6.28) * 200),
                                 timestamp: Double(i) / 120)
            }
            var frames: [Double] = []
            sampleSource(for: tool, start: event(0), in: session)
            tool.mouseDown(event(0), session)
            for i in 1...240 {
                eventTimes.append(Bench.time { tool.mouseDragged(event(i), session) })
                if i.isMultiple(of: 2) {
                    try await Task.sleep(for: .milliseconds(2))
                    guard let region = dirty else { continue }
                    frames.append(try Bench.time {
                        try compositor.renderViewportFrame(session.document, viewport: viewport, viewSize: view, dirty: region)
                    })
                    dirty = nil
                }
            }
            finishes.append(Bench.time {
                tool.mouseUp(event(240), session)
                session.endPendingToolEdits()
            })
            session.onInvalidate = nil
            try #require(!frames.isEmpty)
            Bench.reportFrames("exact_brush_frame_\(label)", frames)
            if Self.retouch != nil { Bench.report("exact_brush_frame_\(label)_best_ms", frames.min() ?? 0) }
            Bench.report("exact_brush_frame_\(label)_samples", frames.count)
        }
        Bench.report("exact_brush_format", format.rawValue)
        Bench.reportFrames("exact_brush_main_event", eventTimes)
        Bench.report("exact_brush_finish_ms", Bench.percentile(finishes, 0.5))
        // A separate long brush run keeps frame allocation out of the scratch measurement.
        let longSession: EditorSession
        if Self.retouch != nil {
            let original = try #require(session.history.entries.first?.document)
            let app = AppModel()
            app.toolOptions = session.app.toolOptions
            app.foregroundColor = session.app.foregroundColor
            longSession = EditorSession(document: original, name: "Long retouch stroke", app: app)
            longSession.selectLayer(layer)
            longSession.setActiveTool(tool.id)
        } else {
            longSession = session
        }
        let longTool = longSession.activeTool
        let scratchStart = Bench.footprintMB()
        let memory = FileFootprintSampler()
        func longEvent(_ i: Int) -> ToolEvent {
            let u = Double(i) / 360
            if Self.retouch != nil {
                let x = 1 - abs(1 - 2 * u)
                return ToolEvent(location: CGPoint(x: 500 + 5000 * x, y: 1800 + 1200 * sin(u * 6.28)),
                                 timestamp: Double(i) / 120)
            }
            return ToolEvent(location: CGPoint(x: 500 + 5000 * u, y: 1800 + 850 * sin(u * 6.28)),
                             timestamp: Double(i) / 120)
        }
        sampleSource(for: longTool, start: longEvent(0), in: longSession)
        longTool.mouseDown(longEvent(0), longSession)
        for i in 1...360 { longTool.mouseDragged(longEvent(i), longSession) }
        longTool.mouseUp(longEvent(360), longSession)
        let drain = ContinuousClock.now
        longSession.endPendingToolEdits()
        let drainMilliseconds = Bench.seconds(since: drain) * 1000
        let longDelta = memory.finish()
        let longRetained = max(0, Bench.footprintMB() - scratchStart)
        Bench.report("exact_brush_long_peak_footprint_delta_mb", longDelta)
        Bench.report("exact_brush_long_transient_footprint_mb", max(0, longDelta - longRetained))
        if let retouch = Self.retouch {
            Bench.report("exact_brush_tool", retouch.rawValue)
            Bench.report("exact_brush_main_event_best_ms", String(format: "%.4f", eventTimes.min() ?? 0))
            Bench.report("exact_brush_finish_best_ms", finishes.min() ?? 0)
            Bench.report("exact_brush_long_drain_ms", drainMilliseconds)
            Bench.report("exact_brush_long_retained_mb", longRetained)
            try #require(longSession.history.current.name == "\(retouch.displayName) Tool")
            let revision = try #require(longSession.document.activeLayer?.raster?.surface.storageRevision)
            // Start into fresh pixels, await publication and cancel with a backlog still queued.
            let start = ToolEvent(location: CGPoint(x: 2700, y: 2350), timestamp: 0)
            sampleSource(for: longTool, start: start, in: longSession)
            longTool.mouseDown(start, longSession)
            for x in [2780, 2860, 2940] {
                longTool.mouseDragged(ToolEvent(location: CGPoint(x: x, y: 2350)), longSession)
            }
            let deadline = ContinuousClock.now + .seconds(90)
            while longSession.document.activeLayer?.raster?.surface.storageRevision == revision, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(longSession.document.activeLayer?.raster?.surface.storageRevision != revision)
            for i in 1...240 { longTool.mouseDragged(longEvent(i), longSession) }
            let cancel = Bench.time { longTool.cancelPending(longSession) }
            Bench.report("exact_brush_cancel_ms", cancel)
            #expect(longSession.document.activeLayer?.raster?.surface.storageRevision == revision)
            return
        }

        func historyTiles() -> Double {
            let live = [session.document]
            return Bench.pixelMB(session.history.entries.map(\.document) + live) - Bench.pixelMB(live)
        }
        let retainedBeforeShortStrokes = historyTiles()
        let footprint = Bench.footprintMB()
        for i in 0..<50 {
            let point = CGPoint(x: 2550 + 19 * i, y: 2050 + 20 * (i % 5))
            app.foregroundColor = i.isMultiple(of: 2) ? .white : .black
            let event = ToolEvent(location: point)
            tool.mouseDown(event, session)
            tool.mouseUp(event, session)
            session.endPendingToolEdits()
        }
        try #require(session.history.entries.count == 54)
        let retained = historyTiles()
        Bench.report("exact_brush_undo_50_retained_mb", retained - retainedBeforeShortStrokes)
        Bench.report("exact_brush_undo_50_footprint_delta_mb", Bench.footprintMB() - footprint)
        let beforeEviction = Bench.footprintMB()
        for _ in 0..<session.history.limit { session.perform("Evict history") { _ in } }
        let remaining = historyTiles()
        #expect(remaining == 0)
        Bench.report("exact_brush_undo_evicted_tiles_mb", retained - remaining)
        Bench.report("exact_brush_undo_evicted_footprint_delta_mb", beforeEviction - Bench.footprintMB())
    }
}
