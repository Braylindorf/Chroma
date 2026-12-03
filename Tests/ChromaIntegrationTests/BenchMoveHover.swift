import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

/// Main-thread cost of a pointer move over the canvas with the Move tool on the complex project (6000×4000,
/// 31 layers): the canvas's own hover path (`CanvasNSView.pointerHovered`, which includes the hover outline)
/// through a real canvas in a window. Opt-in:
///
///     scripts/bench-lock.sh env CHROMA_BENCH_MOVE_HOVER=1 swift test -c release -Xswiftc -enable-testing --filter BenchMoveHover
///
/// Reports `move_hover_<mode>_<zoom>_{median,p95,max}_us` for Auto-Select off, Layer and Group at fit and 100%.
@MainActor
@Suite(.serialized) struct BenchMoveHover {
    nonisolated static let enabled = ProcessInfo.processInfo.environment["CHROMA_BENCH_MOVE_HOVER"] != nil

    private func report(_ key: String, _ micros: [Double]) {
        let sorted = micros.sorted()
        func at(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * q))] }
        for (name, v) in [("median", at(0.5)), ("p95", at(0.95)), ("max", sorted.last ?? 0)] {
            print("BENCH move_hover_\(key)_\(name)_us=\(String(format: "%.1f", v))")
        }
    }

    @Test(.enabled(if: enabled)) func perEvent() throws {
        let doc = ResourceBenchmarks.makeProject("complex")
        let s = EditorSession(document: doc, name: "Hover Bench", app: AppModel())
        s.setActiveTool(.move)
        let canvas = CanvasNSView(session: s)
        let w = NSWindow(contentRect: NSRect(x: -8000, y: 0, width: 1200, height: 800), styleMask: [.titled],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        w.contentView = canvas
        canvas.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        canvas.layout()
        let size = canvas.bounds.size
        let fit = Viewport(zoom: min(size.width / 6000, size.height / 4000) * 0.95, center: CGPoint(x: 3000, y: 2000))
        let actual = Viewport(zoom: 1, center: CGPoint(x: 3000, y: 2000))
        let events = 400
        for (zoomName, viewport) in [("fit", fit), ("100", actual)] {
            s.setViewport(viewport, animated: false)
            for (mode, autoSelect, target) in [("off", false, AutoSelectTarget.layer), ("layer", true, .layer), ("group", true, .group)] {
                s.options.selection.autoSelectLayer = autoSelect
                s.options.selection.autoSelectTarget = target
                var times: [Double] = []
                times.reserveCapacity(events * 2)
                // Out along one diagonal and back along the other, so the target changes along the way.
                for sweep in 0..<2 {
                    for i in 0..<events {
                        let t = Double(i) / Double(events - 1)
                        let x = 10 + (size.width - 20) * t
                        let y = sweep == 0 ? 10 + (size.height - 20) * t : size.height - 10 - (size.height - 20) * t
                        let start = ContinuousClock.now
                        canvas.pointerHovered(at: CGPoint(x: x, y: y))
                        let d = ContinuousClock.now - start
                        times.append(Double(d.components.attoseconds) / 1e12 + Double(d.components.seconds) * 1e6)
                    }
                }
                report("\(mode)_\(zoomName)", times)
            }
        }
    }
}
