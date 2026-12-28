// Scripted, measured input against a demanding document, for before/after numbers in the real app (release
// build):
//
//     CHROMA_PROBE=<dir> [CHROMA_PROBE_LABEL=after] build/Chroma.app/Contents/MacOS/Chroma
//     (or scripts/probe.sh <dir> <label>; CHROMA_PROBE_ONLY=a,b subsets, CHROMA_PROBE_BRUSH=<px> brush size)
//
// It opens a 24 MP, 31-layer document, then drives pointer moves, brush strokes, scroll pans and panel
// edits with synthetic events posted into Chroma's own event queue at display rate (only this process,
// never another app). The main run loop's busy time is attributed to each event (`MainThreadMonitor`).
// Results go to <dir>/probe-<label>.txt as `PROBE key=value` lines; the app quits when done.
import AppKit
import ChromaCore
import ChromaTools
import Darwin
import PrismColorCatalog
import QuartzCore

@MainActor
final class ResponsivenessProbe {
    private let dir: URL
    private let label: String
    private var lines: [String] = []
    private let monitor = MainThreadMonitor.shared

    static func startIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CHROMA_PROBE"] else { return }
        let probe = ResponsivenessProbe(dir: URL(fileURLWithPath: path), label: env["CHROMA_PROBE_LABEL"] ?? "run")
        Task { await probe.run() }
    }

    private init(dir: URL, label: String) {
        self.dir = dir
        self.label = label
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    // MARK: Output

    private func report(_ key: String, _ value: String) {
        let line = "PROBE \(key)=\(value)"
        print(line)
        lines.append(line)
        try? (lines.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("probe-\(label).txt"), atomically: true, encoding: .utf8)
    }
    private func report(_ key: String, ms values: [Double]) {
        guard !values.isEmpty else { report(key, "n/a"); return }
        let s = values.sorted()
        func q(_ p: Double) -> Double { s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))] * 1000 }
        let mean = s.reduce(0, +) / Double(s.count) * 1000
        report(key, String(format: "n=%d median=%.3fms p90=%.3fms p99=%.3fms max=%.3fms mean=%.3fms", s.count, q(0.5), q(0.9), q(0.99), q(1), mean))
    }

    private func reportInputs(_ key: String, _ inputs: [Double], in recording: MainThreadMonitor.Recording) {
        let samples = recording.samples(for: inputs)
        report(key + "_latency", ms: samples.latencies)
        report(key + "_dropped", "\(samples.dropped)")
        report(key + "_missing", "\(samples.missing)")
    }

    private func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// CPU time the main thread has used (seconds). Unlike run-loop busy time it doesn't count blocking
    /// waits or time the thread was preempted, so it holds steady when other work loads the machine.
    private static func mainThreadCPU() -> Double {
        precondition(Thread.isMainThread)
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
    }
    /// Main-thread CPU seconds of the last `measureAction`.
    private var lastActionCPU = 0.0

    /// Reports the process's energy, core mix and wakeups since `start` as `energy_<scenario>_…` lines.
    private func reportEnergy(_ scenario: String, since start: EnergySample?) {
        guard let start, let end = EnergySample.now() else { report("energy_\(scenario)", "n/a"); return }
        for (k, v) in EnergyReading(from: start, to: end).probeLines(scenario) { report(k, v) }
    }

    private static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    // MARK: Run

    private func run() async {
        report("label", label)
        report("pid", "\(ProcessInfo.processInfo.processIdentifier)")
        NSApp.activate()
        for _ in 0..<100 where AppModel.shared.openWindow == nil { await wait(0.1) }
        // Profilers that attribute work to views need to attach before the document window exists.
        if let early = Double(ProcessInfo.processInfo.environment["CHROMA_PROBE_EARLY_DELAY"] ?? "") {
            report("waiting_for_profiler_s", "\(early)")
            await wait(early)
        }
        let t0 = CACurrentMediaTime()
        let doc = await Task.detached(priority: .userInitiated) { ProbeDocuments.poster() }.value
        report("build_s", String(format: "%.1f", CACurrentMediaTime() - t0))
        let session = AppModel.shared.adopt(doc, name: "Probe Poster")
        report("layers", "\(doc.allLayers.count)")
        report("canvas", "\(doc.size.width)x\(doc.size.height) \(doc.pixelFormat.rawValue)")

        var canvas: CanvasNSView?
        for _ in 0..<200 {
            canvas = session.canvasHost as? CanvasNSView
            if canvas?.window != nil { break }
            await wait(0.1)
        }
        guard let canvas, let window = canvas.window else {
            report("error", "no canvas window (openWindow \(AppModel.shared.openWindow != nil), windows \(NSApp.windows.map { "\($0.title)" }))")
            finish(); return
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.setFrame(NSRect(x: 40, y: 40, width: 1440, height: 900), display: true)
        await wait(4)   // first composite, thumbnails, panel layout
        monitor.retain()
        canvas.measuresPresentations = true
        session.selectTool(.brush)
        // CHROMA_PROBE_BRUSH=<px> sets the stroke scenario's brush diameter (default 80; dab cost scales with area).
        let brushDiameter = Double(ProcessInfo.processInfo.environment["CHROMA_PROBE_BRUSH"] ?? "") ?? 80
        session.options.paint.brush.diameter = brushDiameter
        report("brush_diameter", "\(Int(brushDiameter))")
        await wait(1)
        report("key_window", "\(window.isKeyWindow)")

        let env = ProcessInfo.processInfo.environment
        let only = Set((env["CHROMA_PROBE_ONLY"] ?? "").split(separator: ",").map(String.init))
        let repeats = Int(env["CHROMA_PROBE_REPEAT"] ?? "") ?? 1
        func on(_ name: String) -> Bool { only.isEmpty || only.contains(name) }
        if let delay = Double(env["CHROMA_PROBE_DELAY"] ?? "") { report("waiting_for_profiler_s", "\(delay)"); await wait(delay) }
        for _ in 0..<repeats {
            if on("idle") { await idle(session, seconds: 30, key: "idle_no_selection") }
            if on("hover") { await hover(canvas, window) }
            if on("stroke") { await stroke(session, canvas, window) }
            if only.contains("edges") { await strokeEdges(session, canvas, window) }
            if only.contains("hold") { await heldDrag(canvas, window) }
            if on("commits") { await commits(session) }
            if on("select") { await selects(session) }
            if on("slider") { await slider(session) }
            if on("pan") { await pan(canvas, window) }
            if on("zoom") { await zoom(session, canvas, window) }
            if on("ants") { await ants(session, window) }
            if on("hud") { await hud(session, canvas, window) }
            if only.contains("snap") { await snap(session, canvas, window) }
            if only.contains("colors") { await colors() }
        }
        report("done", "1")
        canvas.measuresPresentations = false
        monitor.release()
        finish()
    }

    private func finish() {
        // The probe document is never saved; skip the unsaved-changes prompt.
        exit(0)
    }

    // MARK: Event pump

    /// Calls `body(i)` on the main thread `count` times at `hz`, paced from a background thread so the
    /// pacing itself doesn't occupy the main run loop. Returns the main-thread time of each call.
    @discardableResult
    private func pump(count: Int, hz: Double, _ body: @escaping @MainActor (Int) -> Void) async -> [Double] {
        await pump(at: (0..<count).map { Double($0) / hz }, body)
    }

    /// Calls `body(i)` on the main thread at each offset (seconds from now) in `times`, ascending.
    @discardableResult
    private func pump(at times: [Double], _ body: @escaping @MainActor (Int) -> Void) async -> [Double] {
        let box = StampBox()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let queue = DispatchQueue(label: "Chroma probe pacing", qos: .userInteractive)
            queue.async {
                let start = CACurrentMediaTime()
                for (i, offset) in times.enumerated() {
                    let due = start + offset
                    let now = CACurrentMediaTime()
                    if due > now { Thread.sleep(forTimeInterval: due - now) }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            let t = CACurrentMediaTime()
                            box.stamps.append(t)
                            body(i)
                            box.handlers.append(CACurrentMediaTime() - t)
                        }
                    }
                }
                DispatchQueue.main.async { done.resume() }
            }
        }
        lastHandlers = box.handlers
        return box.stamps
    }
    /// Synchronous handling time of each call in the last `pump`.
    private var lastHandlers: [Double] = []

    /// Reports an input scenario: synchronous handler time per event, the main-thread time attributed to
    /// each event (until the next one), and total main-thread time divided by the number of events.
    private func reportEvents(_ key: String, _ stamps: [Double], _ busy: [MainThreadMonitor.Busy], interval: Double, tail: Double,
                              handlers: [Double]? = nil) {
        report(key + "_handler", ms: handlers ?? lastHandlers)
        report(key + "_window", ms: perEvent(stamps, busy, interval: interval))
        if let a = stamps.first, let b = stamps.last {
            let total = busy.busy(from: a, to: b + tail)
            report(key + "_total_per_event_ms", String(format: "%.3f", total / Double(stamps.count) * 1000))
            report(key + "_span_s", String(format: "%.2f", b - a))
        }
    }

    /// Main-thread busy time attributed to each event: from its dispatch until the next one.
    private func perEvent(_ stamps: [Double], _ busy: [MainThreadMonitor.Busy], interval: Double) -> [Double] {
        stamps.indices.map { i in
            let end = i + 1 < stamps.count ? stamps[i + 1] : stamps[i] + interval
            return busy.busy(from: stamps[i], to: end)
        }
    }

    @discardableResult
    private func mouse(_ type: NSEvent.EventType, _ viewPoint: CGPoint, canvas: NSView, window: NSWindow,
                       pressure: Float = 1) -> Double? {
        let p = canvas.convert(viewPoint, to: nil)
        guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                         pressure: pressure) else { return nil }
        if type == .mouseMoved { canvas.mouseMoved(with: e) } else { window.sendEvent(e) }
        return e.timestamp
    }

    // MARK: Scenarios

    private func idle(_ session: EditorSession, seconds: Double, key: String) async {
        await wait(2)
        let cpu0 = Self.cpuSeconds(), t0 = CACurrentMediaTime()
        let e0 = EnergySample.now()
        monitor.startRecording()
        await wait(seconds)
        let rec = monitor.stopRecording()
        reportEnergy(key, since: e0)
        let wall = CACurrentMediaTime() - t0
        let cpu = Self.cpuSeconds() - cpu0
        let busy = rec.busy.busy(from: t0, to: t0 + wall)
        report(key + "_cpu_pct", String(format: "%.2f", cpu / wall * 100))
        report(key + "_main_busy_pct", String(format: "%.3f", busy / wall * 100))
        report(key + "_main_wakeups_per_s", String(format: "%.1f", Double(rec.busy.count) / wall))
        if ProcessInfo.processInfo.environment["CHROMA_PROBE_RUNLOOP"] != nil {
            // Timers and sources still armed while idle (diagnostics for unexpected wakeups).
            let text = CFCopyDescription(CFRunLoopGetMain()).map { $0 as String } ?? ""
            try? text.write(to: dir.appendingPathComponent("runloop-\(key).txt"), atomically: true, encoding: .utf8)
        }
    }

    private func hover(_ canvas: CanvasNSView, _ window: NSWindow) async {
        let b = canvas.bounds
        let n = 600
        let e0 = EnergySample.now()
        monitor.startRecording()
        let stamps = await pump(count: n, hz: 120) { i in
            let a = Double(i) / Double(n) * .pi * 4
            let p = CGPoint(x: b.midX + cos(a) * b.width * 0.3, y: b.midY + sin(a) * b.height * 0.3)
            self.mouse(.mouseMoved, p, canvas: canvas, window: window, pressure: 0)
        }
        await wait(0.5)
        let rec = monitor.stopRecording()
        reportEnergy("hover", since: e0)
        report("hover_pointer_located", "\(canvas.session.pointerLocation != nil)")
        reportEvents("hover", stamps, rec.busy, interval: 1 / 120, tail: 0.5)
    }

    private func stroke(_ session: EditorSession, _ canvas: CanvasNSView, _ window: NSWindow) async {
        let b = canvas.bounds
        let n = 600
        let path: (Int) -> CGPoint = { i in
            let t = Double(i) / Double(n)
            return CGPoint(x: b.minX + b.width * (0.15 + 0.7 * t), y: b.midY + sin(t * .pi * 6) * b.height * 0.25)
        }
        let history0 = session.history.entries.count
        monitor.startRecording()
        let press = mouse(.leftMouseDown, path(0), canvas: canvas, window: window)
        await wait(0.2)
        let e0 = EnergySample.now()
        let stamps = await pump(count: n, hz: 120) { i in self.mouse(.leftMouseDragged, path(i), canvas: canvas, window: window) }
        let dragHandlers = lastHandlers
        let strokeEnergy = e0.flatMap { a in EnergySample.now().map { EnergyReading(from: a, to: $0) } }
        // Let the stroke's last frames drain so the mouse-up window holds the commit, not rendering backlog.
        await wait(1.5)
        var release: Double?
        let upStamps = await pump(count: 1, hz: 120) { _ in
            release = self.mouse(.leftMouseUp, path(n - 1), canvas: canvas, window: window)
        }
        let upHandler = lastHandlers.first ?? 0
        let e1 = EnergySample.now()
        let cpuUp = Self.mainThreadCPU()
        let sp = PerfSignpost.probe.beginInterval("strokeCommit", id: PerfSignpost.probe.makeSignpostID())
        await wait(1.5)
        let commitCPU = Self.mainThreadCPU() - cpuUp
        PerfSignpost.probe.endInterval("strokeCommit", sp)
        let rec = monitor.stopRecording()
        for (k, v) in strokeEnergy?.probeLines("stroke") ?? [] { report(k, v) }
        reportEnergy("stroke_commit", since: e1)
        report("stroke_mouseup_handler_ms", String(format: "%.3f", upHandler * 1000))
        report("stroke_committed", "\(session.history.entries.count > history0)")
        reportEvents("stroke", stamps, rec.busy, interval: 1 / 120, tail: 0, handlers: dragHandlers)
        if let up = upStamps.first {
            report("stroke_commit_ms", String(format: "%.3f", rec.busy.busy(from: up, to: up + 1.5) * 1000))
        }
        report("stroke_commit_cpu_ms", String(format: "%.3f", (commitCPU + upHandler) * 1000))
        if let press, let release {
            reportInputs("stroke_first_dab", [press], in: rec)
            report("stroke_latency", ms: rec.latencies(from: press.nextUp, to: release))
            reportInputs("stroke_release", [release], in: rec)
        } else {
            report("error", "Failed to create a stroke event")
        }
        report("stroke_presents", "\(rec.frames.count)")
        report("stroke_dropped", "\(rec.dropped)")

        // Steady state: later strokes (the first one above is also the document's first edit, which flips
        // the edited dot and the Undo title). Short strokes, each commit measured like the one above.
        var repeats: [Double] = [], repeatsCPU: [Double] = []
        for k in 0..<5 {
            await wait(0.5)
            monitor.startRecording()
            mouse(.leftMouseDown, path(k * 100), canvas: canvas, window: window)
            await pump(count: 60, hz: 120) { i in self.mouse(.leftMouseDragged, path(k * 100 + i), canvas: canvas, window: window) }
            await wait(0.5)
            let c0 = Self.mainThreadCPU()
            let up = await pump(count: 1, hz: 120) { _ in self.mouse(.leftMouseUp, path(k * 100 + 59), canvas: canvas, window: window) }
            await wait(1.5)
            repeatsCPU.append(Self.mainThreadCPU() - c0)
            let r = monitor.stopRecording()
            if let t = up.first { repeats.append(r.busy.busy(from: t, to: t + 1.5)) }
        }
        report("stroke_commit_repeat", ms: repeats)
        report("stroke_commit_repeat_cpu", ms: repeatsCPU)
    }

    private func commits(_ session: EditorSession) async {
        let ids = session.document.allLayers.filter { $0.kind == .pixels }.map(\.id)
        guard ids.count > 3 else { return }
        var visibility: [Double] = [], opacity: [Double] = [], select: [Double] = []
        var visibilityCPU: [Double] = [], opacityCPU: [Double] = [], selectCPU: [Double] = []
        for i in 0..<10 {
            let id = ids[1 + i % (ids.count - 1)]
            visibility.append(await measureAction { session.setVisibility(id, !(session.document.layer(id)?.isVisible ?? true)) })
            visibilityCPU.append(lastActionCPU)
            visibility.append(await measureAction { session.setVisibility(id, true) })
            visibilityCPU.append(lastActionCPU)
            opacity.append(await measureAction { session.setOpacity(id, i % 2 == 0 ? 0.6 : 1, commit: true) })
            opacityCPU.append(lastActionCPU)
            select.append(await measureAction(settle: 0.4) { session.selectLayer(id) })
            selectCPU.append(lastActionCPU)
        }
        if let top = ids.last { session.selectLayer(top) }
        report("commit_visibility", ms: visibility)
        report("commit_opacity", ms: opacity)
        report("select_layer", ms: select)
        report("commit_visibility_cpu", ms: visibilityCPU)
        report("commit_opacity_cpu", ms: opacityCPU)
        report("select_layer_cpu", ms: selectCPU)
    }

    /// Layer selection alone, alternating between two pixel layers (profiling aid).
    private func selects(_ session: EditorSession) async {
        let ids = session.document.allLayers.filter { $0.kind == .pixels }.map(\.id)
        guard ids.count > 3 else { return }
        var times: [Double] = []
        // The window subtitle follows 0.5 s after input pauses; measure the response before it, then it alone.
        var cpu: [Double] = []
        for i in 0..<30 { times.append(await measureAction(settle: 0.4) { session.selectLayer(ids[2 + i % 2]) }); cpu.append(lastActionCPU) }
        report("select_pixel_layers", ms: times)
        report("select_pixel_layers_cpu", ms: cpu)
        if let canvas = session.canvasHost as? CanvasNSView {
            var sub: [Double] = []
            for i in 0..<10 {
                session.selectLayer(ids[2 + i % 2])
                await wait(0.1)
                sub.append(await measureAction(settle: 0.4) { canvas.updateSubtitle() })
            }
            report("subtitle_update_deferred", ms: sub)
        }
        let w = (session.canvasHost as? NSView)?.window
        report("subtitle_after_select", "\(w?.title ?? "?") | \(w?.subtitle ?? "?")")
        session.renameLayer(ids[2], "Renamed")
        await wait(0.5)
        report("subtitle_after_rename", "\(w?.title ?? "?") | \(w?.subtitle ?? "?")")
        // CHROMA_PROBE_BISECT=1: selection with one dock panel hidden at a time (which panel costs what).
        if ProcessInfo.processInfo.environment["CHROMA_PROBE_BISECT"] != nil {
            let layout = WorkspaceLayout.shared
            let saved = layout.hiddenPanels
            for hide in ["none", PanelKind.properties.rawValue, PanelKind.color.rawValue, PanelKind.layers.rawValue] {
                layout.hiddenPanels = hide == "none" ? saved : saved.union([hide])
                await wait(1)
                var cycle: [Double] = []
                for i in 0..<10 { cycle.append(await measureAction(settle: 0.4) { session.selectLayer(ids[4 + i % max(1, ids.count - 4)]) }) }
                report("bisect_select_cycle_hide_\(hide)", ms: cycle)
            }
            layout.hiddenPanels = saved
            await wait(1)
        }
        // Bisect: the same with the dock hidden, then with every panel hidden (session-only flags).
        session.dockHidden = true
        await wait(1)
        times = []
        for i in 0..<20 { times.append(await measureAction(settle: 0.4) { session.selectLayer(ids[2 + i % 2]) }) }
        report("select_pixel_layers_dock_hidden", ms: times)
        session.dockHidden = false
        session.panelsHidden = true
        await wait(1)
        times = []
        for i in 0..<20 { times.append(await measureAction(settle: 0.4) { session.selectLayer(ids[2 + i % 2]) }) }
        report("select_pixel_layers_panels_hidden", ms: times)
        session.panelsHidden = false
        await wait(1)
    }

    /// Runs `action` and returns the main-thread busy time it caused (until things settle).
    private func measureAction(settle: Double = 0.6, _ action: @escaping @MainActor () -> Void) async -> Double {
        await wait(0.2)
        monitor.startRecording()
        let sp = PerfSignpost.probe.beginInterval("action", id: PerfSignpost.probe.makeSignpostID())
        let cpu0 = Self.mainThreadCPU()
        let stamps = await pump(count: 1, hz: 60) { _ in action() }
        await wait(settle)
        lastActionCPU = Self.mainThreadCPU() - cpu0
        PerfSignpost.probe.endInterval("action", sp)
        let rec = monitor.stopRecording()
        guard let t = stamps.first else { return 0 }
        return rec.busy.busy(from: t, to: t + settle)
    }

    private func slider(_ session: EditorSession) async {
        guard let layer = session.document.allLayers.last(where: { $0.kind == .pixels }) else { return }
        session.selectLayer(layer.id)
        await wait(1)
        let n = 120
        monitor.startRecording()
        let stamps = await pump(count: n, hz: 60) { i in
            session.setOpacity(layer.id, Float(0.3 + 0.7 * Double(i) / Double(n)), commit: false)
        }
        await wait(0.3)
        let rec = monitor.stopRecording()
        reportEvents("slider_layer_opacity", stamps, rec.busy, interval: 1 / 60, tail: 0.3)
        let commit = await measureAction { session.setOpacity(layer.id, 1, commit: true) }
        report("slider_layer_opacity_commit_ms", String(format: "%.3f", commit * 1000))
        report("slider_layer_opacity_commit_cpu_ms", String(format: "%.3f", lastActionCPU * 1000))

        // Properties panel: dragging a Levels adjustment's midtone.
        if let adj = session.document.allLayers.first(where: { if case .adjustment(.levels) = $0.content { true } else { false } }),
           case .adjustment(.levels(let base)) = adj.content {
            session.selectLayer(adj.id)
            await wait(1.5)
            monitor.startRecording()
            let s2 = await pump(count: n, hz: 60) { i in
                var p = base
                p.rgb.gamma = Float(0.6 + Double(i) / Double(n))
                session.updateAdjustment(adj.id, .levels(p), commit: false)
            }
            await wait(0.3)
            let r2 = monitor.stopRecording()
            reportEvents("slider_properties_levels", s2, r2.busy, interval: 1 / 60, tail: 0.3)
            let c2 = await measureAction { session.updateAdjustment(adj.id, .levels(base), commit: true) }
            report("slider_properties_levels_commit_ms", String(format: "%.3f", c2 * 1000))
            report("slider_properties_levels_commit_cpu_ms", String(format: "%.3f", lastActionCPU * 1000))
            session.selectLayer(layer.id)
        }
    }

    /// Isolate the press, then alternate a stationary lift with one that paints
    /// beyond the last drag. Each stroke has its own position on the poster.
    private func strokeEdges(_ session: EditorSession, _ canvas: CanvasNSView, _ window: NSWindow) async {
        let b = canvas.bounds
        let rows = 12
        var presses: [Double] = [], stationary: [Double] = [], moving: [Double] = []
        var commits = 0
        // Time the handoff to the canvas separately so a missing display callback
        // cannot be mistaken for slow rasterization or an unproductive release.
        var published: [Double: Double] = [:]
        let invalidate = session.onInvalidate
        session.onInvalidate = { [weak session] rect in
            if let t = session?.canvasPaintTimestamp, published[t] == nil {
                published[t] = CACurrentMediaTime() - t
            }
            invalidate?(rect)
        }
        defer { if session.canvasHost === canvas { session.onInvalidate = invalidate } }
        monitor.startRecording()
        for i in 0..<(2 * rows) {
            guard window.isKeyWindow else { break }
            let before = session.history.current.id
            let still = i.isMultiple(of: 2)
            let offset = CGFloat(i / 2) - CGFloat(rows - 1) * 0.5
            let y = b.midY + offset * b.height / 20
            let x = b.midX + (still ? -0.18 : 0.18) * b.width
            let press = mouse(.leftMouseDown, CGPoint(x: x, y: y), canvas: canvas, window: window)
            await wait(0.12)
            let drag = mouse(.leftMouseDragged, CGPoint(x: x + 12, y: y), canvas: canvas, window: window)
            await wait(still ? 0.05 : 1.0 / 120)
            let end = CGPoint(x: x + (still ? 12 : 24), y: y)
            let release = mouse(.leftMouseUp, end, canvas: canvas, window: window)
            await wait(0.18)
            guard window.isKeyWindow, let press, drag != nil, let release else { break }
            presses.append(press)
            if still { stationary.append(release) } else { moving.append(release) }
            if session.history.current.id != before { commits += 1 }
        }
        let recording = monitor.stopRecording()
        report("edges_committed", "\(commits)")
        guard commits == 2 * rows else {
            report("error", "Incomplete stroke edges scenario")
            return
        }
        for (name, times) in [("edges_first_dab", presses), ("edges_stationary_release", stationary),
                              ("edges_moving_release", moving)] {
            report(name + "_to_canvas", ms: times.compactMap { published[$0] })
            reportInputs(name, times, in: recording)
        }
    }

    /// Give the lookahead curve a single new point, then keep the pen down and stationary.
    private func heldDrag(_ canvas: CanvasNSView, _ window: NSWindow) async {
        let start = CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)
        let end = CGPoint(x: start.x + 64 * canvas.session.viewport.zoom, y: start.y)
        mouse(.leftMouseDown, start, canvas: canvas, window: window)
        await wait(0.2)
        monitor.startRecording()
        mouse(.leftMouseDragged, end, canvas: canvas, window: window)
        await wait(0.35)
        let rec = monitor.stopRecording()
        mouse(.leftMouseUp, end, canvas: canvas, window: window)
        await wait(0.5)
        report("hold_latency", ms: rec.latencies())
        report("hold_presents", "\(rec.frames.count)")
        report("hold_dropped", "\(rec.dropped)")
    }

    static func scrollEvent(_ dy: Int32) -> NSEvent? {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                  wheel1: dy, wheel2: dy / 2, wheel3: 0) else { return nil }
        // These synthetic events go directly to the canvas. The event system never stamps them.
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        return NSEvent(cgEvent: event)
    }

    private func pan(_ canvas: CanvasNSView, _ window: NSWindow) async {
        let n = 300
        let e0 = EnergySample.now()
        monitor.startRecording()
        let stamps = await pump(count: n, hz: 120) { i in
            let dy: Int32 = (i / 60) % 2 == 0 ? 6 : -6
            guard let e = Self.scrollEvent(dy) else { return }
            canvas.scrollWheel(with: e)
        }
        await wait(0.5)
        let rec = monitor.stopRecording()
        reportEnergy("pan", since: e0)
        report("pan_latency", ms: rec.latencies())
        report("pan_presents", "\(rec.frames.count)")
        report("pan_dropped", "\(rec.dropped)")
        reportEvents("pan", stamps, rec.busy, interval: 1 / 120, tail: 0.5)
    }

    /// ⌘+ / ⌘− / ⌘0 as the View menu does them (animated), fit → 100% → 300% → 100% → fit, with 120 Hz
    /// scroll pans between. Reports each zoom step's main-thread time and the time from the step to its
    /// first and last presented canvas frame (the last one is when a progressive canvas has refined).
    private func zoom(_ session: EditorSession, _ canvas: CanvasNSView, _ window: NSWindow) async {
        session.fitOnScreen(animated: false)
        await wait(1)
        enum Event { case zoomIn, zoomOut, fit, pan(Int32) }
        // Steps 0.25 s apart (a held key's repeat rate; the zoom animation is 0.2 s), pans at 120 Hz for 0.5 s.
        var events: [Event] = [], times: [Double] = []
        var t = 0.0, zoom = session.viewSummary.zoom
        func step(_ e: Event, to z: Double) { events.append(e); times.append(t); t += 0.25; zoom = z }
        func pans() {
            for i in 0..<60 { events.append(.pan(i < 30 ? 6 : -6)); times.append(t); t += 1 / 120 }
            t += 0.25
        }
        func steps(up: Bool, until target: Double) {
            var v = Viewport()
            while up ? zoom < target - 1e-6 : zoom > target + 1e-6 {
                v.zoom = zoom
                step(up ? .zoomIn : .zoomOut, to: v.nextZoomStep(up: up))
            }
        }
        let fit = zoom
        steps(up: true, until: 1); pans()
        steps(up: true, until: 3); pans()
        steps(up: false, until: 1); pans()
        step(.fit, to: fit); pans()
        let e0 = EnergySample.now()
        let cpu0 = Self.mainThreadCPU()
        monitor.startRecording()
        let stamps = await pump(at: times) { i in
            switch events[i] {
            case .zoomIn: session.zoomIn()
            case .zoomOut: session.zoomOut()
            case .fit: session.fitOnScreen()
            case .pan(let dy):
                guard let e = Self.scrollEvent(dy) else { return }
                canvas.scrollWheel(with: e)
            }
        }
        let handlers = lastHandlers
        await wait(0.5)
        let rec = monitor.stopRecording()
        let zoomCPU = Self.mainThreadCPU() - cpu0
        reportEnergy("zoom", since: e0)
        report("zoom_main_cpu_ms", String(format: "%.1f", zoomCPU * 1000))
        let presents = rec.frames
        guard stamps.count == events.count else { report("zoom", "n/a"); return }
        var stepHandlers: [Double] = [], stepWindows: [Double] = [], firstFrame: [Double] = [], lastFrame: [Double] = []
        var panHandlers: [Double] = [], panWindows: [Double] = []
        for i in stamps.indices {
            let end = i + 1 < stamps.count ? stamps[i + 1] : stamps[i] + 0.5
            let busy = rec.busy.busy(from: stamps[i], to: end)
            if case .pan = events[i] {
                panHandlers.append(handlers[safe: i] ?? 0); panWindows.append(busy)
            } else {
                stepHandlers.append(handlers[safe: i] ?? 0); stepWindows.append(busy)
                let mine = presents.filter { $0.viewportChangedAt >= stamps[i] && $0.time <= end }
                if let f = mine.first { firstFrame.append(f.time - stamps[i]) }
                if let l = mine.last { lastFrame.append(l.time - stamps[i]) }
            }
        }
        report("zoom_steps", "\(stepWindows.count)")
        report("zoom_step_handler", ms: stepHandlers)
        report("zoom_step_window", ms: stepWindows)
        report("zoom_step_first_frame", ms: firstFrame)
        report("zoom_step_last_frame", ms: lastFrame)
        report("zoom_pan_handler", ms: panHandlers)
        report("zoom_pan_window", ms: panWindows)
        if let a = stamps.first, let b = stamps.last {
            report("zoom_total_per_event_ms", String(format: "%.3f", rec.busy.busy(from: a, to: b + 0.5) / Double(stamps.count) * 1000))
            report("zoom_span_s", String(format: "%.2f", b - a))
            report("zoom_presents_per_s", String(format: "%.1f", Double(presents.count) / max(b + 0.5 - a, 1e-3)))
        }
    }

    /// Panels for a visual check (only when asked for: `CHROMA_PROBE_ONLY=snap`): opens the History group, makes a
    /// few edits and selects a pixel layer, then holds still for `CHROMA_PROBE_SNAP_WAIT` seconds (default 8)
    /// after reporting `snap_window`, so a script can `screencapture -l <window>` this window only.
    private func snap(_ session: EditorSession, _ canvas: CanvasNSView, _ window: NSWindow) async {
        let layout = WorkspaceLayout.shared
        if let g = layout.groups.first(where: { $0.panels.contains(PanelKind.history.rawValue) }), g.collapsed {
            layout.toggleCollapsed(g.id)
        }
        let b = canvas.bounds
        mouse(.leftMouseDown, CGPoint(x: b.midX - 100, y: b.midY), canvas: canvas, window: window)
        await pump(count: 40, hz: 120) { i in
            self.mouse(.leftMouseDragged, CGPoint(x: b.midX - 100 + Double(i) * 5, y: b.midY + sin(Double(i) / 6) * 40), canvas: canvas, window: window)
        }
        mouse(.leftMouseUp, CGPoint(x: b.midX + 100, y: b.midY), canvas: canvas, window: window)
        await wait(0.5)
        let ids = session.document.allLayers.filter { $0.kind == .pixels }.map(\.id)
        if ids.count > 3 {
            session.setVisibility(ids[3], false)
            session.setOpacity(ids[2], 0.6, commit: true)
            session.selectLayer(ids[2])
        }
        // CHROMA_PROBE_SNAP_LAYERS=1: a Layers panel that shows every row feature (groups, masks with the mask as
        // paint target, effects, clipped, locked, hidden and multi-selected rows), given most of the dock.
        if ProcessInfo.processInfo.environment["CHROMA_PROBE_SNAP_LAYERS"] != nil {
            for g in layout.groups where !g.panels.contains(PanelKind.layers.rawValue) && !g.collapsed { layout.toggleCollapsed(g.id) }
            let doc = session.document
            if let b = doc.layers.first(where: { $0.name == "Collage B" }), let kids = b.children, kids.count > 4 {
                session.setGroupExpanded(b.id, true)
                session.addMask(kids[8].id, .revealAll)
                session.setLocks(kids[7].id, .all)
                session.setLocks(kids[6].id, [.pixels])
                session.setVisibility(kids[5].id, false)
                session.selectLayer(kids[9].id)
                session.selectLayer(kids[8].id, extend: true)
                session.paintTarget = .mask
            }
        }
        await wait(2)
        report("snap_window", "\(window.windowNumber)")
        await wait(Double(ProcessInfo.processInfo.environment["CHROMA_PROBE_SNAP_WAIT"] ?? "") ?? 8)
    }

    /// Color surfaces against the canvas (only when asked for: `CHROMA_PROBE_ONLY=colors`). For each catalog profile
    /// in `CHROMA_PROBE_COLORS` (default Adobe RGB, ProPhoto RGB and a 20% dot-gain gray) it opens a document whose
    /// left third is painted with a saturated foreground and whose middle third is a shape filled with the same
    /// color, selects the shape (Properties shows its fill well), makes that color the foreground and a gradient
    /// from it the custom gradient, then holds the Rectangle tool and the Gradient tool for `CHROMA_PROBE_SNAP_WAIT`
    /// seconds each after reporting `colors_snap_<profile>_<tool>=<window number>`, for `screencapture -l`.
    private func colors() async {
        let env = ProcessInfo.processInfo.environment
        let ids = (env["CHROMA_PROBE_COLORS"] ?? "rgb.1998,rgb.prophoto,gray.gain-20").split(separator: ",").map(String.init)
        let hold = Double(env["CHROMA_PROBE_SNAP_WAIT"] ?? "") ?? 8
        let color = RGBA(r: 0.1, g: 0.85, b: 0.2)
        let app = AppModel.shared
        for id in ids {
            guard let entry = ProfileCatalog.entry(id: id),
                  case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability,
                  let profile = try? WorkingColorProfile(bytes: icc.bytes, origin: .assigned) else {
                report("colors_error", id); continue
            }
            let size = IntSize(width: 900, height: 600)
            var doc = Document(size: size, workingProfile: profile)
            if profile.graySpace != nil { doc.colorMode = .grayscale }
            let paint = PixelBuffer(width: size.width / 3, height: size.height, fill: doc.constrainInterfaceColor(color))
            doc.layers.append(Layer.pixels("Painted", buffer: paint, format: doc.pixelFormat))
            let shape = ShapeContent(kind: .rectangle(cornerRadius: 0), rect: CGRect(x: 300, y: 0, width: 300, height: 600),
                                     fill: doc.constrainInterfaceColor(color))
            let rendered = ShapeRenderer.render(shape, colorSpace: doc.colorSpace, format: doc.pixelFormat)
            let shapeLayer = Layer(name: "Shape", content: .shape(shape, rendered: rendered))
            doc.layers.append(shapeLayer)
            let session = app.adopt(doc, name: "Colors \(id)")
            var window: NSWindow?
            for _ in 0..<100 {
                window = (session.canvasHost as? CanvasNSView)?.window
                if window != nil { break }
                await wait(0.1)
            }
            guard let window else { report("colors_error", "no window for \(id)"); continue }
            window.makeKeyAndOrderFront(nil)
            window.setFrame(NSRect(x: 40, y: 40, width: 1440, height: 900), display: true)
            app.foregroundColor = color
            app.toolOptions.paint.customGradient = .twoColor(color, .white)
            app.toolOptions.paint.gradientPreset = .custom
            session.selectLayer(shapeLayer.id)
            for tool in [ToolID.rectangle, .gradient] {
                session.selectTool(tool)
                await wait(3)
                report("colors_snap_\(id)_\(tool.rawValue)", "\(window.windowNumber)")
                await wait(hold)
            }
        }
    }

    /// Shows the HUD during a stroke and marks a moment to screenshot (`SNAP hud <window number>`).
    private func hud(_ session: EditorSession, _ canvas: CanvasNSView, _ window: NSWindow) async {
        let settings = PerformanceHUDSettings.shared
        let was = settings.isVisible
        settings.persists = false
        settings.isVisible = true
        await wait(1)
        let b = canvas.bounds
        mouse(.leftMouseDown, CGPoint(x: b.midX - 200, y: b.midY), canvas: canvas, window: window)
        report("hud_snap", "\(window.windowNumber)")
        await pump(count: 720, hz: 120) { i in
            self.mouse(.leftMouseDragged, CGPoint(x: b.midX - 200 + Double(i) * 0.6, y: b.midY + sin(Double(i) / 20) * 80),
                       canvas: canvas, window: window)
        }
        mouse(.leftMouseUp, CGPoint(x: b.midX + 160, y: b.midY), canvas: canvas, window: window)
        await wait(1)
        settings.isVisible = was
        settings.persists = true
    }

    private func ants(_ session: EditorSession, _ window: NSWindow) async {
        let size = session.document.size
        session.setSelection(Selection(rect: IntRect(x: size.width / 4, y: size.height / 4, width: size.width / 2, height: size.height / 2),
                                       canvas: size), name: "Rectangular Marquee")
        await idle(session, seconds: 10, key: "idle_selection_visible")
        window.miniaturize(nil)
        await wait(1)
        report("minimized", "\(window.isMiniaturized) occlusion_visible=\(window.occlusionState.contains(.visible))")
        await idle(session, seconds: 10, key: "idle_selection_minimized")
        window.deminiaturize(nil)
        await wait(1)
        session.setSelection(nil, name: "Deselect")
    }
}

/// Main-thread-only stamp list shared with the pacing closure.
private final class StampBox: @unchecked Sendable {
    var stamps: [Double] = []
    var handlers: [Double] = []
}
