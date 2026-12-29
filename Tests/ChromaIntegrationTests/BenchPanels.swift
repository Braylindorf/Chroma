import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Darwin
import Foundation
import SwiftUI
import Testing

/// Main-thread cost of the panels (Layers, Properties, Color: the default dock) after commits and layer
/// selection, on the complex probe poster (6000×4000, 31 layers). Opt-in:
///
///     CHROMA_BENCH_PANELS=1 swift test -c release -Xswiftc -enable-testing --filter BenchPanels
///
/// The dock is hosted in an offscreen window, so it measures SwiftUI/AppKit/Core Animation work without the
/// Metal canvas, and it works with the display asleep (the responsiveness probe needs a lit display).
/// Each sample is the main thread's CPU time (CLOCK_THREAD_CPUTIME_ID) from the action until the run loop
/// has drained its follow-up work (thumbnail and bounds results landing, layout, CA commit). Keys:
/// `panels_<scenario>_cpu_median_ms` / `_p95_ms`.
@MainActor
@Suite struct BenchPanels {
    @Test func panelsAfterCommits() throws {
        guard ProcessInfo.processInfo.environment["CHROMA_BENCH_PANELS"] != nil else { return }
        _ = NSApplication.shared
        let doc = ProbeDocuments.poster()
        let app = AppModel()
        let session = EditorSession(document: doc, name: "Bench Panels", app: app)
        let host = NSHostingView(rootView: PanelDock().environment(session).environment(app).frame(width: 300, height: 860))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 300, height: 860), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        drain(2)

        let pixels = doc.allLayers.filter { $0.kind == .pixels }.map(\.id)
        try #require(pixels.count > 10)
        var results: [(String, [Double])] = []

        // Probe `select_layer`: consecutive pixel layers (rows scroll into view).
        results.append(("select_layer", (0..<10).map { i in measure { session.selectLayer(pixels[1 + i % (pixels.count - 1)]) } }))
        // Probe `select_pixel_layers`: two neighbours, both visible.
        results.append(("select_alternate", (0..<20).map { i in measure { session.selectLayer(pixels[2 + i % 2]) } }))
        // Two neighbours with different opacities (the header's opacity field changes with the selection).
        session.setOpacity(pixels[3], 0.6, commit: true)
        drain(0.3)
        results.append(("select_mixed", (0..<20).map { i in measure { session.selectLayer(pixels[2 + i % 2]) } }))
        session.setOpacity(pixels[3], 1, commit: true)
        // Commits on a layer that isn't active.
        let other = pixels[4]
        results.append(("commit_visibility", (0..<20).map { i in measure { session.setVisibility(other, i % 2 == 1) } }))
        results.append(("commit_opacity", (0..<10).map { i in measure { session.setOpacity(other, i % 2 == 0 ? 0.6 : 1, commit: true) } }))
        // A brush-like commit on the active layer: new tile versions (thumbnail, bounds) and a history step.
        session.selectLayer(pixels[2])
        drain(0.5)
        results.append(("stroke_commit", (0..<10).map { i in
            measure {
                session.document.updateLayer(pixels[2]) { l in
                    l.withPixels { r in
                        var px = PixelBuffer(width: 96, height: 96)
                        px.fill(RGBA(r: Float(i % 3) / 2, g: 0.4, b: 0.8))
                        r.write(px, atDocument: IntPoint(x: 800 + i * 60, y: 900))
                    }
                }
                session.commit("Brush")
            }
        }))
        // Properties: a Levels adjustment commit.
        if let levels = doc.allLayers.first(where: { if case .adjustment(.levels) = $0.content { true } else { false } }),
           case .adjustment(.levels(let base)) = levels.content {
            session.selectLayer(levels.id)
            drain(1)
            results.append(("levels_commit", (0..<10).map { i in
                measure {
                    var p = base
                    p.rgb.gamma = Float(0.8 + Double(i) * 0.05)
                    session.updateAdjustment(levels.id, .levels(p), commit: true)
                }
            }))
        }
        for (name, samples) in results {
            Bench.report("panels_\(name)_cpu_median_ms", Bench.percentile(samples, 0.5))
            Bench.report("panels_\(name)_cpu_p95_ms", Bench.percentile(samples, 0.95))
        }
    }

    /// Main-thread CPU milliseconds from `action` until the run loop has settled.
    private func measure(_ action: () -> Void) -> Double {
        drain(0.15)
        let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        action()
        drain(0.5)
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t0) / 1e6
    }

    /// Runs the main run loop for `seconds` (SwiftUI updates, tasks finishing, Core Animation commits).
    private func drain(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: min(end, Date().addingTimeInterval(0.01))) }
    }
}
