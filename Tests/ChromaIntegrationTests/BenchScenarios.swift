import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
import ChromaUI
import CoreGraphics
import Foundation

/// State shared by the editing scenarios of one `ResourceBenchmarks` run: the session the user edits
/// and the compositor the canvas draws with. Uses only public API.
@MainActor
final class BenchContext {
    let baseline: Double
    let session: EditorSession
    /// The canvas's compositor: persists across scenarios like the real canvas, so its caches are warm.
    let canvas: Compositor
    let paintLayer: LayerID
    /// A 1512×900 pt window at 2× backing (a 14" MacBook Pro's default full-screen canvas).
    let viewSize = CGSize(width: 1512, height: 900)
    let fit: Viewport
    let full: Viewport
    var w: CGFloat { CGFloat(session.document.size.width) }
    var h: CGFloat { CGFloat(session.document.size.height) }

    init(baseline: Double, session: EditorSession, canvas: Compositor, paintLayer: LayerID) {
        self.baseline = baseline
        self.session = session
        self.canvas = canvas
        self.paintLayer = paintLayer
        let size = session.document.size
        fit = Viewport.fit(size, in: viewSize)
        full = Viewport(zoom: 1, center: CGPoint(x: Double(size.width) / 2, y: Double(size.height) / 2))
    }

    /// No document change since the last frame (pan, zoom).
    static let unchanged = IntRect(x: 0, y: 0, width: 0, height: 0)

    /// One canvas frame through `canvas`; returns milliseconds.
    func frame(_ vp: Viewport? = nil, dirty: IntRect?) throws -> Double {
        try Bench.time {
            try canvas.renderViewportFrame(session.document, viewport: vp ?? fit, viewSize: viewSize, dirty: dirty)
        }
    }

    func footprint(_ phase: String) {
        Bench.report("after_\(phase)_footprint_mb", Bench.footprintMB() - baseline)
    }

    /// A tiny dab on the paint layer, so the next frame has a small dirty rect.
    func dab(_ i: Int) -> IntRect {
        let r = IntRect(x: Int(w * 0.3) + (i % 40) * 20, y: Int(h * 0.5), width: 120, height: 120)
        session.document.updateLayer(paintLayer) { l in l.withPixels { raster in
            raster.modify(documentRect: r) { $0.setPixel(60, 60, SIMD4(1, 0, 0, 1)) }
        } }
        return r
    }

    /// A large layer for property drags: the first top-level group, else the paint layer.
    var dragLayer: LayerID { session.document.layers.first(where: \.isGroup)?.id ?? paintLayer }

    // MARK: Viewing

    /// Fit → 100% → 300% and back, panning at each zoom, like a user inspecting the image.
    func panAndZoom() throws {
        var all: [Double] = [], zooms: [Double] = []
        var byLevel: [String: [Double]] = [:]
        let levels: [(String, Double)] = [("fit", fit.zoom), ("100pct", 1), ("300pct", 3)]
        for _ in 0..<Bench.repeats {
            for (name, zoom) in levels {
                var vp = Viewport(zoom: zoom, center: fit.center)
                let z = try frame(vp, dirty: Self.unchanged)
                zooms.append(z); all.append(z)
                for i in 0..<12 {
                    // Pan 80 pt per frame: right, then down, then back.
                    let step: CGPoint = i < 4 ? CGPoint(x: 80, y: 0) : i < 8 ? CGPoint(x: 0, y: 80) : CGPoint(x: -80, y: -80)
                    vp.center.x += step.x / zoom
                    vp.center.y += step.y / zoom
                    let f = try frame(vp, dirty: Self.unchanged)
                    byLevel[name, default: []].append(f); all.append(f)
                }
            }
        }
        Bench.reportFrames("zoom_change_frame", zooms, max: true)
        for (name, _) in levels { Bench.reportFrames("pan_\(name)_frame", byLevel[name] ?? []) }
        Bench.reportFrames("pan_zoom_frame", all, max: true)
        _ = try frame(dirty: Self.unchanged)
        try zoomRefinement()
        footprint("pan_zoom")
    }

    /// Zooms into regions the canvas hasn't drawn yet, measured to the final image: the zoom frame is
    /// what the user sees at once (`zoom_change_frame_*`); this is how long full detail takes.
    func zoomRefinement() throws {
        var refine: [Double] = [], frames: [Double] = []
        let stops: [(Double, CGPoint)] = [(1, CGPoint(x: w * 0.8, y: h * 0.75)), (fit.zoom, fit.center),
                                          (3, CGPoint(x: w * 0.2, y: h * 0.25)), (0.5, CGPoint(x: w * 0.6, y: h * 0.4)),
                                          (fit.zoom, fit.center)]
        for (zoom, center) in stops {
            var n = 0
            refine.append(try Bench.time {
                n = try canvas.renderViewportFramesUntilRefined(session.document, viewport: Viewport(zoom: zoom, center: center),
                                                                viewSize: viewSize, dirty: Self.unchanged)
            })
            frames.append(Double(n))
        }
        Bench.reportFrames("zoom_refine", refine, max: true)
        Bench.report("zoom_refine_frames", Bench.percentile(frames, 0.5))
    }

    // MARK: Live property drags

    /// Adjustment-layer slider drag drawn through the canvas (the existing key measures a full composite).
    func adjustmentDragViewport() throws {
        guard let adj = session.document.allLayers.first(where: { $0.kind == .adjustment }),
              case .adjustment(let original) = adj.content else { return }
        var times: [Double] = []
        for i in 0..<24 {
            var p = HueSaturationParams(); p.hue = Float(i * 7); p.saturation = Float(i % 5)
            session.updateAdjustment(adj.id, .hueSaturation(p), commit: false)
            times.append(try frame(dirty: nil))
        }
        session.updateAdjustment(adj.id, original, commit: true)
        _ = try frame(dirty: nil)
        Bench.reportFrames("adjustment_drag_viewport_frame", times)
    }

    /// Layers panel opacity slider on a big layer: one canvas frame per slider step.
    func opacityDrag() throws {
        let id = dragLayer
        var times: [Double] = []
        for i in 0..<24 {
            session.setOpacity(id, 1 - Float(i) * 0.03, commit: false)
            times.append(try frame(dirty: nil))
        }
        session.setOpacity(id, 1, commit: true)
        _ = try frame(dirty: nil)
        Bench.reportFrames("opacity_drag_frame", times)
    }

    /// Eye-icon clicks on a big layer.
    func visibilityToggle() throws {
        let id = dragLayer
        var times: [Double] = []
        for i in 0..<10 {
            session.setVisibility(id, i % 2 == 1)
            times.append(try frame(dirty: nil))
        }
        Bench.reportFrames("visibility_toggle_frame", times)
        footprint("property_drags")
    }

    /// The panels' navigator/histogram preview refreshing after a small edit (warm compositor).
    func panelPreviewUpdates(_ panels: Compositor) throws {
        var times: [Double] = []
        for i in 0..<12 {
            _ = dab(i)
            times.append(try Bench.time { _ = try panels.displayPreview(session.document, maxDimension: 512); Bench.fence() })
        }
        Bench.reportFrames("panel_preview_update", times)
    }

    // MARK: Structural edits (each sample is undone so every sample does the same work)

    func mergeDown() throws {
        // The first pixel layer whose sibling below is also a painted layer.
        let doc = session.document
        guard let top = doc.allLayers.first(where: { l in
            guard l.kind == .pixels, l.name.hasPrefix("Paint"), let s = doc.siblings(of: l.id), s.index > 0 else { return false }
            let below = s.layers[s.index - 1]
            return below.kind == .pixels && below.name.hasPrefix("Paint")
        }) else { return }
        var frames: [Double] = []
        let op = try Bench.median {
            session.selectLayer(top.id)
            let t = Bench.time { session.mergeDown() }
            frames.append(try frame(dirty: nil))
            session.undo()
            _ = try frame(dirty: nil)
            return t
        }
        Bench.report("merge_down_ms", op)
        Bench.report("merge_down_frame_ms", Bench.percentile(frames, 0.5))
        session.selectLayer(paintLayer)
    }

    /// Free Transform commit (rotate 12°, scale 115%) of the paint layer, through `ImageOps.transform`.
    func transformCommit() throws {
        guard let source = session.document.layer(paintLayer)?.raster?.contentBounds() else { return }
        let c = CGPoint(x: CGFloat(source.x) + CGFloat(source.width) / 2, y: CGFloat(source.y) + CGFloat(source.height) / 2)
        let a = 12 * Double.pi / 180, s = 1.15
        let corners = [CGPoint(x: source.x, y: source.y), CGPoint(x: source.x + source.width, y: source.y),
                       CGPoint(x: source.x + source.width, y: source.y + source.height), CGPoint(x: source.x, y: source.y + source.height)]
        let quad = corners.map { p -> CGPoint in
            let dx = (p.x - c.x) * s, dy = (p.y - c.y) * s
            return CGPoint(x: c.x + dx * cos(a) - dy * sin(a), y: c.y + dx * sin(a) + dy * cos(a))
        }
        let id = paintLayer
        var frames: [Double] = []
        let op = try Bench.median {
            let t = Bench.time {
                session.perform("Free Transform") { d in
                    d.updateLayer(id) { l in l.withPixels {
                        $0 = ImageOps.transform($0, sourceRect: source, to: quad, interpolation: .bicubic)
                    } }
                }
            }
            frames.append(try frame(dirty: nil))
            session.undo()
            _ = try frame(dirty: nil)
            return t
        }
        Bench.report("transform_commit_ms", op)
        Bench.report("transform_commit_frame_ms", Bench.percentile(frames, 0.5))
    }

    /// Free Transform move at fit, with two fractional drag events per canvas frame.
    func transformDrag() throws {
        session.selectLayer(paintLayer)
        session.viewport = fit
        guard let source = session.document.activeLayer?.raster?.contentBounds() else { return }
        SelectionTools.beginFreeTransform(session)
        let tool = session.tool(for: .move)
        defer { tool.cancelPending(session) }
        let center = CGPoint(x: source.cgRect.midX, y: source.cgRect.midY)
        tool.mouseDown(ToolEvent(location: center, timestamp: 0), session)
        _ = try frame(dirty: nil)
        var eventTimes: [Double] = [], frameTimes: [Double] = []
        for i in 1...30 {
            let point = CGPoint(x: center.x + Double(i) * 2.25, y: center.y + Double(i) * 0.75)
            let event = ToolEvent(location: point, modifiers: .control, timestamp: Double(i) / 120)
            eventTimes.append(Bench.time { tool.mouseDragged(event, session) })
            if i.isMultiple(of: 2) {
                frameTimes.append(try Bench.time {
                    try canvas.renderViewportFrame(session.document, viewport: fit, viewSize: viewSize,
                                                   dirty: .zero, transform: session.transformPreview)
                })
            }
        }
        Bench.reportFrames("free_transform_drag_event_main", eventTimes, max: true)
        Bench.reportFrames("free_transform_drag_frame", frameTimes)
    }

    /// A filter dialog's live preview while a slider drags, on a selection covering the middle quarter.
    func filterPreviews() throws {
        let sel = IntRect(x: Int(w * 0.25), y: Int(h * 0.25), width: Int(w * 0.5), height: Int(h * 0.5))
        session.selectLayer(paintLayer)
        session.setSelection(Selection(rect: sel, canvas: session.document.size), name: "Rectangular Marquee")
        let engine = session.filterEngine
        let id = paintLayer
        let splitTiming = ProcessInfo.processInfo.environment["CHROMA_BENCH_PREVIEW_PHASES"] == "1"
        func preview(_ key: String, _ filters: [Filter]) throws {
            session.beginPreview()
            var times: [Double] = []
            for (index, f) in filters.enumerated() {
                let t = ContinuousClock.now
                try session.updatePreview { d in
                    let size = d.size, selection = d.selection
                    _ = try d.updateLayer(id) { l in try l.withPixels { try engine.apply(f, to: &$0, canvas: size, selection: selection) } }
                }
                if splitTiming {
                    let published = ContinuousClock.now
                    let filtered = Bench.ms(since: t)
                    let frame = try canvas.measureViewportFrame(session.document, viewport: fit,
                                                                viewSize: viewSize, dirty: sel, profileResidency: true)
                    let presented = Bench.ms(since: published)
                    Bench.report("\(key)_\(index)_filter_ms", filtered)
                    Bench.report("\(key)_\(index)_frame_ms", presented)
                    Bench.report("\(key)_\(index)_submit_ms", frame.encodeSubmitMilliseconds)
                    Bench.report("\(key)_\(index)_gpu_ms", frame.gpuMilliseconds)
                    Bench.report("\(key)_\(index)_residency_ms", Double(frame.residency.submitNanoseconds) / 1e6)
                    times.append(filtered + presented)
                } else {
                    try canvas.renderViewportFrame(session.document, viewport: fit, viewSize: viewSize, dirty: sel)
                    times.append(Bench.ms(since: t))
                }
            }
            session.endPreview(commit: nil)
            _ = try frame(dirty: sel)
            Bench.reportFrames(key, times)
        }
        let gaussian: [Filter] = (0..<10).map { (i: Int) -> Filter in .gaussianBlur(radius: Float(4 + 2 * i)) }
        let unsharp: [Filter] = (0..<10).map { (i: Int) -> Filter in
            .unsharpMask(amount: Float(50 + 10 * i), radius: Float(1 + i / 2), threshold: 0)
        }
        try preview("filter_preview_gaussian", gaussian)
        try preview("filter_preview_unsharp", unsharp)
        session.deselect()
        _ = try frame(dirty: nil)
        footprint("filter_previews")
    }

    // MARK: Files

    func files(display _: Compositor, kind: String) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("chroma-bench-\(UUID())")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let doc = session.document

        let native = dir.appendingPathComponent("p.chroma")
        try Bench.fileOperation("save_chroma") { try DocumentIO.writeNative(doc, to: native) }
        Bench.report("chroma_file_mb", Bench.fileMB(native))
        try Bench.fileOperation("open_chroma") { _ = try DocumentIO.read(from: native) }

        let psd = dir.appendingPathComponent("p.psd")
        try Bench.fileOperation("save_psd") {
            let composite = try Compositor.exportSource(for: doc)
            try DocumentIO.writePSD(doc, composite: composite, to: psd)
        }
        Bench.report("psd_file_mb", Bench.fileMB(psd))
        try Bench.fileOperation("open_psd") { _ = try DocumentIO.read(from: psd) }

        Bench.report("flatten_export_ms", try Bench.median { try Bench.time {
            let composite = try Compositor.exportSource(for: doc)
            var row = 0
            while row < doc.size.height {
                try composite.withBand(containing: row) { row = $0.rows.upperBound }
            }
        } })
        let png = dir.appendingPathComponent("p.png")
        var renderWait = 0.0
        try Bench.fileOperation("export_png", excluding: { renderWait }) {
            let start = ContinuousClock.now
            let composite = TimedExportSource(try Compositor.exportSource(for: doc))
            let setup = Bench.ms(since: start)
            try DocumentIO.export(composite, workingProfile: doc.colorProfile, resolution: doc.resolution,
                                  format: .png, options: ExportOptions(), to: png)
            renderWait = setup + composite.waitMilliseconds
        }
        Bench.report("png_file_mb", Bench.fileMB(png))
        footprint("files")

        // Fixtures for the fresh-process open benchmark (scripts/bench.sh).
        if let out = ProcessInfo.processInfo.environment["CHROMA_BENCH_OUT"] {
            let outDir = URL(fileURLWithPath: out)
            try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
            for f in [native, psd] {
                let dest = outDir.appendingPathComponent(f.lastPathComponent)
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: f, to: dest)
            }
        }
        if ProcessInfo.processInfo.environment["CHROMA_BENCH_KEEP"] != nil {
            let keep = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("chroma-bench-\(kind).chroma")
            try? fm.removeItem(at: keep)
            try fm.copyItem(at: native, to: keep)
            Bench.report("kept", keep.path)
        }
    }

    // MARK: History

    /// Image ▸ Flatten Image, then undo and redo it (each followed by the canvas frame that shows it).
    func undoRedoBigOperation() throws {
        Bench.report("flatten_image_ms", Bench.time { session.flattenImage() })
        _ = try frame(dirty: nil)
        var undo: [Double] = [], undoFrame: [Double] = [], redo: [Double] = [], redoFrame: [Double] = []
        for _ in 0..<Bench.repeats {
            undo.append(Bench.time { session.undo() })
            undoFrame.append(try frame(dirty: nil))
            redo.append(Bench.time { session.redo() })
            redoFrame.append(try frame(dirty: nil))
        }
        session.undo()
        _ = try frame(dirty: nil)
        session.selectLayer(paintLayer)
        Bench.report("undo_big_ms", Bench.percentile(undo, 0.5))
        Bench.report("undo_big_frame_ms", Bench.percentile(undoFrame, 0.5))
        Bench.report("redo_big_ms", Bench.percentile(redo, 0.5))
        Bench.report("redo_big_frame_ms", Bench.percentile(redoFrame, 0.5))
        footprint("undo_redo")
    }

    /// `count` short brush strokes, each its own undo step. Returns the footprint growth in MB.
    func strokes(_ count: Int, brush: any Tool, from k0: Int = 0) -> Double {
        let before = Bench.footprintMB()
        for k in k0..<(k0 + count) {
            let y = h * (0.1 + 0.08 * CGFloat(k % 10)) + CGFloat(k / 10) * 7
            brush.mouseDown(ToolEvent(location: CGPoint(x: w * 0.2, y: y)), session)
            for i in 1...40 {
                brush.mouseDragged(ToolEvent(location: CGPoint(x: w * (0.2 + 0.015 * CGFloat(i)), y: y), timestamp: Double(i) / 120), session)
            }
            brush.mouseUp(ToolEvent(location: CGPoint(x: w * 0.8, y: y)), session)
        }
        return Bench.footprintMB() - before
    }

    /// Pixel memory history keeps alive beyond the current document (exact, from shared tile storages).
    func reportHistoryRetained() {
        let entries = session.history.entries.map(\.document)
        Bench.report("history_entries", entries.count)
        Bench.report("history_retained_mb", Bench.pixelMB(entries + [session.document]) - Bench.pixelMB([session.document]))
    }
}
