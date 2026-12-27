import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
import ChromaUI
import CoreGraphics
import Darwin
import Foundation
import Testing

/// Resource benchmarks for representative projects. Opt-in (they allocate gigabytes and take a while):
///
///     CHROMA_BENCH=simple|medium|complex swift test -c release -Xswiftc -enable-testing --filter ResourceBenchmarks
///
/// Run one size per process so memory numbers aren't polluted by the previous case (`scripts/bench.sh`
/// runs every size × format and gates on `Benchmarks/budgets.json`). Uses only public API so it builds
/// in release. Prints one `BENCH key=value` line per metric; keys are stable (the baseline keys on them).
/// Single-shot timings are the median of `Bench.repeats` samples; frame loops report median and p95.
/// `after_<phase>_footprint_mb` is the process footprint growth since start, after that phase.
@MainActor
@Suite(.serialized) struct ResourceBenchmarks {
    nonisolated static let size = ProcessInfo.processInfo.environment["CHROMA_BENCH"]
    /// CHROMA_BENCH_FORMAT=rgba16u benchmarks 16-bit documents (default: 8-bit, the app default).
    static let format = PixelFormat(rawValue: ProcessInfo.processInfo.environment["CHROMA_BENCH_FORMAT"] ?? "") ?? .rgba8

    @Test(.enabled(if: size != nil)) func project() throws {
        let kind = Self.size ?? "simple"
        let baseline = Bench.footprintMB()
        report("baseline_footprint_mb", baseline)
        // Shader compilation is app-launch work, not document work: keep it out of first-frame numbers.
        report("metal_warmup_ms", try Bench.warmUpMetal(format: Self.format))

        // ---- Build the project
        var t = ContinuousClock.now
        let doc = Self.makeProject(kind)
        report("build_s", Bench.seconds(since: t))
        report("canvas", "\(doc.size.width)x\(doc.size.height) \(doc.pixelFormat.rawValue)")
        report("layers", doc.allLayers.count)
        report("document_pixels_mb", Bench.pixelMB([doc]))
        report("after_build_footprint_mb", Bench.footprintMB() - baseline)

        // ---- Full-resolution display composite
        let display = Compositor()
        var compositors = [display]
        report("first_composite_ms", try Bench.median {
            let c = compositors.popLast() ?? Compositor()
            return try Bench.time { _ = try c.render(doc); Bench.fence() }
        })
        // First canvas frame of a freshly opened document at fit (the first sample is the canvas's compositor).
        let canvas = Compositor()
        compositors = [canvas]
        let viewSize = CGSize(width: 1512, height: 900)
        report("first_viewport_frame_ms", try Bench.median {
            let c = compositors.popLast() ?? Compositor()
            return try Bench.time {
                try c.renderViewportFrame(doc, viewport: Viewport.fit(doc.size, in: viewSize), viewSize: viewSize, dirty: nil)
            }
        })
        // Time until that first display is final (progressive canvases show a coarser image first).
        report("first_viewport_refined_ms", try Bench.median {
            let c = Compositor()
            return try Bench.time {
                _ = try c.renderViewportFramesUntilRefined(doc, viewport: Viewport.fit(doc.size, in: viewSize),
                                                           viewSize: viewSize, dirty: nil)
            }
        })
        report("after_display_footprint_mb", Bench.footprintMB() - baseline)

        // Panels: navigator/histogram preview from a fresh compositor
        let panels = Compositor()
        compositors = [panels]
        // What the Navigator/Histogram/Info panels call (derived from the display overview).
        report("panel_preview_ms", try Bench.median {
            let c = compositors.popLast() ?? Compositor()
            return try Bench.time { _ = try c.displayPreview(doc, maxDimension: 512) }
        })
        // The exact full-resolution thumbnail (export-quality path), tracked separately.
        report("thumbnail_exact_ms", try Bench.median {
            let c = Compositor()
            return try Bench.time { _ = try c.thumbnail(doc, maxDimension: 512) }
        })
        report("after_panels_footprint_mb", Bench.footprintMB() - baseline)

        // ---- Painting: a 200-px soft brush stroke across the top pixel layer, then incremental composite
        let app = AppModel()
        app.openWindow = nil
        let session = EditorSession(document: doc, name: "Bench", app: app)
        guard let paintLayer = doc.allLayers.last(where: { $0.kind == .pixels })?.id else {
            Issue.record("The benchmark project has no pixel layer"); return
        }
        session.selectLayer(paintLayer)
        app.toolOptions.paint.brush.diameter = 200
        app.toolOptions.paint.brush.hardness = 0.3
        app.foregroundColor = RGBA(r: 0.9, g: 0.2, b: 0.1)
        app.activeToolID = .brush
        let brush = session.tool(for: .brush)
        let ctx = BenchContext(baseline: baseline, session: session, canvas: canvas, paintLayer: paintLayer)
        let w = CGFloat(doc.size.width), h = CGFloat(doc.size.height)
        let steps = 240
        var frameTimes: [Double] = []
        var eventTimes: [Double] = []
        t = .now
        brush.mouseDown(ToolEvent(location: CGPoint(x: w * 0.1, y: h * 0.5), timestamp: 0), session)
        for i in 1...steps {
            let u = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: w * (0.1 + 0.8 * u), y: h * (0.5 + 0.2 * sin(u * 6.28)))
            // Main-thread time the tool spends handling one input event (owner budget: ≤ 1 ms median).
            eventTimes.append(Bench.time {
                brush.mouseDragged(ToolEvent(location: p, timestamp: Double(i) / 120), session)
            })
            // The canvas recomposites once per display frame (≈ every 2 events at 120 Hz input).
            if i % 2 == 0 {
                let f = ContinuousClock.now
                _ = try display.render(session.document, dirty: nil)
                Bench.fence()
                frameTimes.append(Bench.ms(since: f))
            }
        }
        // Mouse-up through the history commit, on the main thread (tool finish + session commit).
        let finishMs = Bench.time {
            brush.mouseUp(ToolEvent(location: CGPoint(x: w * 0.9, y: h * 0.5), timestamp: 3), session)
        }
        let strokeMs = Bench.ms(since: t)
        Bench.reportFrames("stroke_event_main", eventTimes)
        report("stroke_event_main_p99_ms", Bench.percentile(eventTimes, 0.99))
        report("stroke_finish_main_ms", finishMs)
        report("stroke_total_ms", strokeMs)
        report("stroke_events_per_s", Double(steps) / (strokeMs / 1000))
        report("paint_frame_composite_median_ms", Bench.percentile(frameTimes, 0.5))
        report("paint_frame_composite_p95_ms", Bench.percentile(frameTimes, 0.95))
        report("after_stroke_footprint_mb", Bench.footprintMB() - baseline)

        // Canvas frames through the window at fit-to-screen and at 100%, with a dab-sized dirty rect —
        // what the canvas does per frame while painting. Each zoom gets a fresh compositor.
        for (name, vp) in [("fit", ctx.fit), ("100pct", ctx.full)] {
            let viewer = Compositor()
            try viewer.renderViewportFrame(session.document, viewport: vp, viewSize: ctx.viewSize, dirty: nil)
            var times: [Double] = []
            for i in 0..<40 {
                let dirty = ctx.dab(i)
                times.append(try Bench.time {
                    try viewer.renderViewportFrame(session.document, viewport: vp, viewSize: ctx.viewSize, dirty: dirty)
                })
            }
            Bench.reportFrames("viewport_\(name)_paint_frame", times)
        }
        _ = try ctx.frame(dirty: nil)

        // ---- Viewing: zoom and pan through the canvas compositor
        try ctx.panAndZoom()

        // History cost: 10 more strokes, each its own undo step
        let history10 = ctx.strokes(10, brush: brush)
        report("history_10_strokes_mb", history10)

        // ---- Filter on the painted layer (undone after each sample)
        report("gaussian_blur_r20_ms", Bench.median {
            let ms = Bench.time { session.applyFilter(.gaussianBlur(radius: 20)) }
            session.undo()
            return ms
        })
        session.applyFilter(.gaussianBlur(radius: 20))

        // ---- Adjustment-layer slider drag: 30 live updates, full composite (stable key) and canvas frame
        if let adj = session.document.allLayers.first(where: { $0.kind == .adjustment }) {
            var times: [Double] = []
            for i in 0..<30 {
                var p = HueSaturationParams(); p.hue = Float(i * 6)
                session.updateAdjustment(adj.id, .hueSaturation(p), commit: false)
                let f = ContinuousClock.now
                _ = try display.render(session.document)
                Bench.fence()
                times.append(Bench.ms(since: f))
            }
            report("adjustment_drag_frame_median_ms", Bench.percentile(times, 0.5))
            report("adjustment_drag_frame_p95_ms", Bench.percentile(times, 0.95))
        }
        _ = try ctx.frame(dirty: nil)
        try ctx.adjustmentDragViewport()

        // ---- Layer properties, panels, structural edits, filter previews
        try ctx.opacityDrag()
        try ctx.visibilityToggle()
        try ctx.panelPreviewUpdates(panels)
        try ctx.mergeDown()
        try ctx.transformCommit()
        try ctx.transformDrag()
        try ctx.filterPreviews()
        report("after_edits_footprint_mb", Bench.footprintMB() - baseline)

        // ---- Save / open / export
        try ctx.files(display: display, kind: kind)

        // ---- Undo/redo of a big operation, then history after 50 strokes in total
        try ctx.undoRedoBigOperation()
        let history40 = ctx.strokes(40, brush: brush, from: 10)
        report("history_50_strokes_mb", history10 + history40)
        ctx.reportHistoryRetained()
        report("end_footprint_mb", Bench.footprintMB() - baseline)
        report("peak_footprint_mb", Bench.peakFootprintMB() - baseline)
    }

    // MARK: Projects

    static func makeProject(_ kind: String) -> Document {
        switch kind {
        case "simple":
            // A social graphic: 1080p, background, two painted layers, a headline with a shadow, a shape.
            var d = Document(size: IntSize(width: 1920, height: 1080), pixelFormat: format, background: .white)
            d.layers.append(painted(d.size, coverage: 0.3, seed: 1))
            d.layers.append(painted(d.size, coverage: 0.2, seed: 2))
            d.layers.append(text("Summer Sale", in: d, size: 140, shadow: true))
            d.layers.append(shape(in: d, stroke: false))
            return d
        case "medium":
            // A photo retouch: 12 MP photo, 8 retouch/paint layers, 2 adjustments, masks, a group, styled type.
            var d = Document(size: IntSize(width: 4000, height: 3000), pixelFormat: format, layers: [photo(IntSize(width: 4000, height: 3000))])
            for i in 0..<6 { d.layers.append(painted(d.size, coverage: 0.15, seed: UInt64(10 + i))) }
            var group = Layer.group("Retouch", children: [painted(d.size, coverage: 0.1, seed: 30), painted(d.size, coverage: 0.1, seed: 31)])
            group.mask = projectMask(d.size)
            d.layers.append(group)
            d.layers.append(adjustment(.curves({ var c = CurvesParams(); c.rgb = [CurvePoint(0, 0), CurvePoint(0.3, 0.25), CurvePoint(1, 1)]; return c }())))
            d.layers.append(adjustment(.hueSaturation(HueSaturationParams())))
            d.layers.append(text("Coastline", in: d, size: 260, shadow: true))
            return d
        default:
            // A composite/poster: 24 MP, 30 layers — photo, 20 painted/collage layers, 4 adjustments,
            // styled text and shapes, nested groups with masks and clipping.
            let size = IntSize(width: 6000, height: 4000)
            var d = Document(size: size, pixelFormat: format, layers: [photo(size)])
            var kids: [Layer] = []
            for i in 0..<10 { kids.append(painted(size, coverage: 0.25, seed: UInt64(100 + i))) }
            var g1 = Layer.group("Collage A", children: kids)
            g1.mask = projectMask(size)
            d.layers.append(g1)
            var kids2: [Layer] = []
            for i in 0..<10 {
                var l = painted(size, coverage: 0.25, seed: UInt64(200 + i))
                if i % 3 == 1 { l.isClippingMask = true }
                if i.isMultiple(of: 3) { l.blendMode = [.multiply, .screen, .overlay, .softLight][i / 3] }
                kids2.append(l)
            }
            d.layers.append(Layer.group("Collage B", children: kids2))
            d.layers.append(adjustment(.curves(CurvesParams())))
            d.layers.append(adjustment(.hueSaturation(HueSaturationParams())))
            d.layers.append(adjustment(.levels(LevelsParams())))
            d.layers.append(adjustment(.colorBalance(ColorBalanceParams())))
            d.layers.append(text("NIGHT MARKET", in: d, size: 420, shadow: true))
            d.layers.append(text("Saturday · 7 pm", in: d, size: 160, shadow: false))
            d.layers.append(shape(in: d, stroke: true))
            d.layers.append(painted(size, coverage: 0.2, seed: 300))
            return d
        }
    }

    private static func projectMask(_ size: IntSize) -> LayerMask {
        var mask = LayerMask(size: size)
        if format == .rgba16u { mask.promoteTo16Bit() }
        return mask
    }

    /// Smooth gradients plus fine noise: compresses and composites like a real photo.
    static func photo(_ size: IntSize) -> Layer {
        var buf = PixelBuffer(size: size)
        var rng = SplitMix(seed: 7)
        buf.data.withUnsafeMutableBufferPointer { p in
            for y in 0..<size.height {
                let fy = Float(y) / Float(size.height)
                for x in 0..<size.width {
                    let fx = Float(x) / Float(size.width)
                    let n = Float(rng.next() & 0xFF) / 255 * 0.04
                    let i = (y * size.width + x) * 4
                    p[i] = Float16(0.25 + 0.5 * fx + n)
                    p[i + 1] = Float16(0.35 + 0.3 * sinf(fy * 6) * 0.5 + n)
                    p[i + 2] = Float16(0.6 - 0.3 * fy + n)
                    p[i + 3] = 1
                }
            }
        }
        var l = Layer.pixels("Photo", buffer: buf, format: format)
        l.locks = [.position]
        return l
    }

    /// A layer painted over roughly `coverage` of the canvas with soft-edged, noisy strokes.
    static func painted(_ size: IntSize, coverage: Double, seed: UInt64) -> Layer {
        var rng = SplitMix(seed: seed)
        let w = Int(Double(size.width) * coverage.squareRoot()), h = Int(Double(size.height) * coverage.squareRoot())
        let ox = Int(rng.next() % UInt64(max(1, size.width - w))), oy = Int(rng.next() % UInt64(max(1, size.height - h)))
        var buf = PixelBuffer(width: w, height: h)
        let r = Float(rng.next() & 0xFF) / 255, g = Float(rng.next() & 0xFF) / 255, b = Float(rng.next() & 0xFF) / 255
        buf.data.withUnsafeMutableBufferPointer { p in
            for y in 0..<h {
                for x in 0..<w {
                    let dx = Float(x) / Float(w) - 0.5, dy = Float(y) / Float(h) - 0.5
                    let a = max(0, 1 - (dx * dx + dy * dy) * 4) * (0.85 + Float(rng.next() & 0x1F) / 255)
                    let i = (y * w + x) * 4
                    p[i] = Float16(r * a); p[i + 1] = Float16(g * a); p[i + 2] = Float16(b * a); p[i + 3] = Float16(min(1, a))
                }
            }
        }
        return Layer.pixels("Paint \(seed)", buffer: buf, at: IntPoint(x: ox, y: oy), format: format)
    }

    static func adjustment(_ a: Adjustment) -> Layer {
        Layer(name: a.kind.displayName, content: .adjustment(a))
    }

    static func text(_ s: String, in d: Document, size: Double, shadow: Bool) -> Layer {
        var t = TextContent(string: s, fontName: "HelveticaNeue-Bold", fontSize: size, color: .white,
                            origin: CGPoint(x: Double(d.size.width) * 0.08, y: Double(d.size.height) * 0.12))
        t.tracking = 20
        var l = Layer(name: s, content: .text(t, rendered: d.pixelFormat == .rgba16u
                      ? TextRenderer.render(t, colorSpace: d.colorSpace, format: .rgba16u)
                      : TextRenderer.render(t, colorSpace: d.colorSpace)))
        if shadow {
            var style = LayerStyle()
            var ds = DropShadowEffect(); ds.distance = size / 10; ds.size = size / 6; style.dropShadow = ds
            var st = StrokeEffect(); st.size = max(2, size / 40); style.stroke = st
            l.style = style
        }
        return l
    }

    static func shape(in d: Document, stroke: Bool) -> Layer {
        let w = Double(d.size.width), h = Double(d.size.height)
        var s = ShapeContent(kind: .rectangle(cornerRadius: h / 30), rect: CGRect(x: w * 0.55, y: h * 0.6, width: w * 0.35, height: h * 0.25),
                             fill: RGBA(r: 1, g: 0.8, b: 0.1), stroke: stroke ? .black : nil, strokeWidth: stroke ? h / 200 : 0)
        s.strokeAlignment = .inside
        var l = Layer(name: "Badge", content: .shape(s, rendered: d.pixelFormat == .rgba16u
                      ? ShapeRenderer.render(s, colorSpace: d.colorSpace, format: .rgba16u)
                      : ShapeRenderer.render(s, colorSpace: d.colorSpace)))
        var style = LayerStyle(); var bevel = BevelEmbossEffect(); bevel.size = h / 150; style.bevelEmboss = bevel
        style.dropShadow = DropShadowEffect()
        l.style = style
        return l
    }

    func report(_ key: String, _ value: Any) { Bench.report(key, value) }
}
