import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Main-thread cost per input event for every tool, on a large pasted layer (3000×2000) and on the complex
/// benchmark project (6000×4000, 31 layers), against the budget of ≤ 1 ms per input event.
///
/// Opt in with a release build under the measurement lock.
///
///     scripts/bench-lock.sh env CHROMA_TORTURE_TIMING=1 swift test -c release -Xswiftc -enable-testing \
///         --filter ToolTortureTiming
///
/// `CHROMA_TORTURE_TIMING=large` or `=complex` runs one document; `CHROMA_TORTURE_TOOLS=brush,freeTransform`
/// limits the tools; `CHROMA_TORTURE_TIMING_OUT=<file.md>` also writes the table there.
/// Timed per event: the tool's handler plus the overlay rebuild it triggers (what `CanvasNSView` does on the
/// main thread; rendering runs on the canvas's worker and isn't included). "finish" is Return / closing the
/// type editor for tools that stay pending. Each tool gets one warm-up gesture first (shader compiles, caches).
@MainActor
@Suite(.serialized) struct ToolTortureTiming {
    nonisolated static let mode = ProcessInfo.processInfo.environment["CHROMA_TORTURE_TIMING"]
    static let budgetMs = 1.0

    struct Row {
        var document: String
        var tool: String
        var down: Double
        var dragMedian: Double
        var dragP95: Double
        var dragMax: Double
        var up: Double
        var finish: Double
        var drags: Int
    }

    @Test(.enabled(if: mode != nil)) func perEventCost() throws {
        let docs: [(String, () -> Document)] = [("large", Self.largeLayer), ("complex", Self.complex)]
            .filter { Self.mode == "1" || Self.mode == $0.0 || Self.mode == "all" }
        let only = ProcessInfo.processInfo.environment["CHROMA_TORTURE_TOOLS"].map { Set($0.split(separator: ",").map(String.init)) }
        let tools = TortureTool.all.filter { only?.contains($0.name) ?? true }
        _ = try Bench.warmUpMetal(format: .rgba8)
        var rows: [Row] = []
        for (name, make) in docs {
            let t = ContinuousClock.now
            let doc = make()
            Bench.report("torture_\(name)_build_s", Bench.seconds(since: t))
            for tool in tools {
                _ = Self.measure(tool, doc, name)   // warm-up
                let row = Self.measure(tool, doc, name)
                rows.append(row)
                for (k, v) in [("down", row.down), ("drag_median", row.dragMedian), ("drag_p95", row.dragP95),
                               ("drag_max", row.dragMax), ("up", row.up), ("finish", row.finish)] {
                    Bench.report("torture_\(name)_\(tool.name)_\(k)_ms", v)
                }
                if row.dragP95 > Self.budgetMs {
                    let message = Comment(rawValue: "\(name) \(tool.name): drag p95 \(String(format: "%.2f", row.dragP95)) ms > \(Self.budgetMs) ms per input event")
                    if TortureKnownIssues.timing.contains(tool.name) {
                        withKnownIssue("over the per-event budget today", isIntermittent: true) { Issue.record(message) }
                    } else {
                        Issue.record(message)
                    }
                }
            }
        }
        let table = Self.table(rows)
        print(table)
        if let out = ProcessInfo.processInfo.environment["CHROMA_TORTURE_TIMING_OUT"] {
            try table.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }

    /// One gesture with per-event wall times.
    static func measure(_ tool: TortureTool, _ doc: Document, _ name: String) -> Row {
        let viewSize = CGSize(width: 1512, height: 900)
        let fit = Viewport.fit(doc.size, in: viewSize)
        let run = TortureRun(doc, tool: tool, viewSize: viewSize, zoom: fit.zoom)
        let s = run.s
        s.viewport = fit
        // Realistic brush sizes for a document this big (the fixture's 10 px is for the 128 px matrix).
        let k = CGFloat(doc.size.width) / CGFloat(TortureFixture.size.width)
        for kp in [\ToolOptions.paint.brush, \.paint.eraser, \.paint.cloneStamp, \.paint.healing,
                   \.paint.retouch, \.paint.toning, \.paint.healingBrush, \.paint.patternStamp,
                   \.paint.colorReplacement.brush, \.paint.backgroundEraser.brush, \.paint.mixerBrush.brush] as [WritableKeyPath<ToolOptions, BrushSettings>] {
            run.app.toolOptions[keyPath: kp].diameter = 120
        }
        run.app.toolOptions.contentAware.removeDiameter = 120
        run.begin()
        let steps = tool.gesture(s, scale: k, dragSteps: 60)
        var down = 0.0, up = 0.0, drags: [Double] = []
        for step in steps {
            let ms = Bench.time { run.canvas.perform(step) }
            switch step {
            case .down: down = max(down, ms)
            case .drag, .move: drags.append(ms)
            case .up: up = max(up, ms)
            case .mid: break
            }
        }
        let finish = Bench.time {
            run.canvas.syncTextEditor()
            run.finish()
        }
        return Row(document: name, tool: tool.name, down: down, dragMedian: Bench.percentile(drags, 0.5),
                   dragP95: Bench.percentile(drags, 0.95), dragMax: drags.max() ?? 0, up: up, finish: finish,
                   drags: drags.count)
    }

    static func table(_ rows: [Row]) -> String {
        func f(_ v: Double) -> String { v > budgetMs ? String(format: "**%.2f**", v) : String(format: "%.2f", v) }
        var lines = ["| Document | Tool | down | drag median | drag p95 | drag max | up | finish |",
                     "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
        for r in rows {
            lines.append("| \(r.document) | \(r.tool) | \(f(r.down)) | \(f(r.dragMedian)) | \(f(r.dragP95)) | \(f(r.dragMax)) | \(f(r.up)) | \(f(r.finish)) |")
        }
        return lines.joined(separator: "\n") + "\n\nms on the main thread; **bold** = over the \(budgetMs) ms per-input-event budget.\n"
    }

    // MARK: Documents

    /// A 3000×2000 photo pasted as a layer over a white Background (the ⌘T case), at the
    /// fixture's layout scaled up: gestures land on it the way they land on the 128×96 fixture.
    static func largeLayer() -> Document {
        let size = IntSize(width: 3000, height: 2250)
        var d = Document(size: size, pixelFormat: .rgba8, background: .white)
        var photo = ResourceBenchmarks.photo(IntSize(width: 3000, height: 2000))
        photo.name = "Pasted"
        photo.locks = []
        d.layers.append(photo)
        d.setActiveLayer(photo.id)
        return d
    }

    /// The complex benchmark project with its top pixel layer active (what `ResourceBenchmarks` paints on).
    static func complex() -> Document {
        var d = ResourceBenchmarks.makeProject("complex")
        if let id = d.allLayers.last(where: { $0.kind == .pixels })?.id { d.setActiveLayer(id) }
        return d
    }
}
