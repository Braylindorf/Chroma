import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
import ChromaUI
import Darwin
import Foundation
import Testing

/// Run with `CHROMA_BENCH_BRUSH=all` or one scenario key. Uses the resource gate's
/// complex document and selects the photo so every retouch ink has textured input.
@MainActor
@Suite struct BenchBrush {
    private nonisolated static let scenarioKey = ProcessInfo.processInfo.environment["CHROMA_BENCH_BRUSH"]
    // The value "1" selects the existing storage benchmark in ChromaToolsTests.
    private nonisolated static let enabled = scenarioKey != nil && scenarioKey != "1"

    private struct Scenario {
        let tool: ToolID
        let diameter: Double
        var tablet = false
        var mask = false
        var selection = false

        var key: String {
            if mask { return "mask_\(Int(diameter))" }
            if selection { return "selection_\(Int(diameter))" }
            if tablet { return "fast_tablet_\(Int(diameter))" }
            return "\(tool.rawValue)_\(Int(diameter))"
        }
    }

    @Test(.enabled(if: enabled)) func sweep() async throws {
        let scenarios: [Scenario] = [80, 200, 300, 600, 1000].map { Scenario(tool: .brush, diameter: $0) } + [
            Scenario(tool: .brush, diameter: 600, tablet: true),
            Scenario(tool: .brush, diameter: 600, mask: true),
            Scenario(tool: .brush, diameter: 600, selection: true),
            Scenario(tool: .smudge, diameter: 600),
            Scenario(tool: .blur, diameter: 600),
            Scenario(tool: .spotHealing, diameter: 600),
            Scenario(tool: .cloneStamp, diameter: 600),
        ]
        let selected = scenarios.filter { Self.scenarioKey == "all" || Self.scenarioKey == $0.key }
        try #require(!selected.isEmpty, "Unknown CHROMA_BENCH_BRUSH scenario")
        var doc = ResourceBenchmarks.makeProject("complex")
        let target = try #require(doc.layers.first?.id)
        doc.setActiveLayer(target)
        for scenario in selected {
            try await run(scenario, document: doc, layer: target)
        }
    }

    private func run(_ scenario: Scenario, document: Document, layer: LayerID) async throws {
        var doc = document
        if scenario.mask {
            let size = doc.size
            doc.updateLayer(layer) { $0.mask = LayerMask(size: size) }
        }
        if scenario.selection {
            var mask = GrayBuffer(size: doc.size)
            mask.paste(GrayBuffer(width: 2200, height: 650, value: 160), at: IntPoint(x: 800, y: 1500))
            doc.selection = Selection(mask: mask)
        }
        let app = AppModel()
        var settings = BrushSettings(diameter: scenario.diameter, hardness: 0.3,
                                     spacing: scenario.tablet ? 0.035 : 0.12)
        settings.pressureControlsOpacity = scenario.tablet
        app.toolOptions.paint.brush = settings
        app.toolOptions.paint.retouch = settings
        app.toolOptions.paint.healing = settings
        app.toolOptions.paint.cloneStamp = settings
        app.foregroundColor = RGBA(r: 0.9, g: 0.2, b: 0.1)
        let session = EditorSession(document: doc, name: "Brush Bench", app: app)
        if scenario.mask { session.paintTarget = .mask }
        session.selectTool(scenario.tool)
        let tool = session.activeTool
        if scenario.tool == .cloneStamp {
            tool.mouseDown(ToolEvent(location: CGPoint(x: 900, y: 2200), modifiers: .option), session)
        }

        let events = 48
        func event(_ i: Int) -> ToolEvent {
            let x = 900 + Double(i) * (scenario.tablet ? 82 : 56)
            return ToolEvent(location: CGPoint(x: x, y: 1810 + 170 * sin(Double(i) * 0.13)),
                             pressure: Float(0.7 + 0.25 * cos(Double(i) * 0.2)),
                             timestamp: Double(i) / 120, isTablet: scenario.tablet)
        }

        let energyBefore = Self.energy()
        var eventTimes: [Double] = []
        let start = ContinuousClock.now
        let down = Bench.time { tool.mouseDown(event(0), session) }
        for index in 1...events {
            try await Task.sleep(until: start.advanced(by: .microseconds(index * 8333)), tolerance: .zero)
            eventTimes.append(Bench.time { tool.mouseDragged(event(index), session) })
        }
        let finish = Bench.time { tool.mouseUp(event(events), session) }
        // Keep the benchmark honest if the tool can finish asynchronously.
        if tool.hasPendingState { tool.commitPending(session) }
        let elapsed = Bench.seconds(since: start)
        let energyAfter = Self.energy()

        let prefix = "brush_sweep_\(scenario.key)"
        Bench.report("\(prefix)_down_main_ms", down)
        Bench.reportFrames("\(prefix)_event_main", eventTimes)
        Bench.report("\(prefix)_event_main_p99_ms", Bench.percentile(eventTimes, 0.99))
        Bench.report("\(prefix)_finish_main_ms", finish)
        Bench.report("\(prefix)_events_per_s", Double(events) / elapsed)
        if let energyBefore, let energyAfter, energyAfter >= energyBefore {
            Bench.report("\(prefix)_cpu_energy_mj", Double(energyAfter - energyBefore) / 1_000_000)
        }
        #expect(session.history.entries.count == 2)
    }

    private static func energy() -> UInt64? {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        return result == 0 ? info.ri_energy_nj : nil
    }
}
