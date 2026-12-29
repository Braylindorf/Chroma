import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import CoreGraphics
import Foundation
import Testing

/// A separate run keeps extra waits and timing collection out of the resource gate.
@MainActor
struct BenchMetal4 {
    nonisolated static let size = ProcessInfo.processInfo.environment["CHROMA_BENCH_METAL4"]

    @Test(.enabled(if: size != nil)) func frameWork() throws {
        let kind = Self.size ?? "complex"
        let baseline = Bench.footprintMB()
        _ = try Bench.warmUpMetal(format: ResourceBenchmarks.format)
        var document = ResourceBenchmarks.makeProject(kind)
        let canvas = Compositor()
        let viewSize = CGSize(width: 1512, height: 900)
        let fit = Viewport.fit(document.size, in: viewSize)
        if let phase = ProcessInfo.processInfo.environment["CHROMA_METAL_PROFILE_PHASE"] {
            switch phase {
            case "first": try profileFirstFrame(document, viewport: fit, viewSize: viewSize)
            case "cold": try profileColdRefinement(document, viewport: fit, viewSize: viewSize)
            case "opacity": try profileOpacityDrag(document, viewport: fit, viewSize: viewSize)
            default: Issue.record("Unknown Metal profiling phase: \(phase)")
            }
            return
        }
        let profileResidency = ProcessInfo.processInfo.environment["CHROMA_BENCH_RESIDENCY"] == "1"
        var peakResidentBytes: UInt64 = 0

        func measure(_ viewport: Viewport, dirty: IntRect? = .zero) throws -> ViewportFrameMeasurement {
            let result = try canvas.measureViewportFrame(document, viewport: viewport, viewSize: viewSize, dirty: dirty,
                                                         profileResidency: profileResidency)
            peakResidentBytes = max(peakResidentBytes, result.residentBytes)
            return result
        }

        func report(_ name: String, _ frames: [ViewportFrameMeasurement]) {
            Bench.reportFrames("metal_\(name)_encode_submit", frames.map(\.encodeSubmitMilliseconds))
            Bench.reportFrames("metal_\(name)_gpu", frames.map(\.gpuMilliseconds))
            if profileResidency {
                let counts = frames.map { Double($0.residency.additions) }
                Bench.report("metal_\(name)_residency_additions_median", Bench.percentile(counts, 0.5))
                Bench.reportFrames("metal_\(name)_residency_add", frames.map { Double($0.residency.addNanoseconds) / 1e6 })
                Bench.reportFrames("metal_\(name)_residency_commit", frames.map { Double($0.residency.submitNanoseconds) / 1e6 })
                Bench.reportFrames("metal_\(name)_residency_recycle", frames.map { Double($0.residency.recycleNanoseconds) / 1e6 })
                Bench.report("metal_\(name)_residency_registrations_median",
                             Bench.percentile(frames.map { Double($0.residency.registrations) }, 0.5))
                Bench.reportFrames("metal_\(name)_residency_register", frames.map { Double($0.residency.registrationNanoseconds) / 1e6 })
                Bench.reportFrames("metal_\(name)_residency_evict", frames.map { Double($0.residency.evictionNanoseconds) / 1e6 })
            }
        }

        _ = try canvas.renderViewportFramesUntilRefined(document, viewport: fit, viewSize: viewSize, dirty: nil)
        var pan: [ViewportFrameMeasurement] = [], refinement: [ViewportFrameMeasurement] = []
        for _ in 0..<3 {
            for zoom in [fit.zoom, 1, 3] {
                var viewport = Viewport(zoom: zoom, center: fit.center)
                _ = try measure(viewport)
                for i in 0..<12 {
                    let step: CGPoint = i < 4 ? CGPoint(x: 80, y: 0) : i < 8 ? CGPoint(x: 0, y: 80) : CGPoint(x: -80, y: -80)
                    viewport.center.x += step.x / zoom
                    viewport.center.y += step.y / zoom
                    pan.append(try measure(viewport))
                }
            }
            for zoom in [fit.zoom, 1, 3, 0.5, fit.zoom] {
                let viewport = Viewport(zoom: zoom, center: fit.center)
                for _ in 0..<240 {
                    let frame = try measure(viewport)
                    refinement.append(frame)
                    if frame.isFinal { break }
                }
            }
        }
        report("pan", pan)
        report("zoom_refinement", refinement)
        _ = try canvas.renderViewportFramesUntilRefined(document, viewport: fit, viewSize: viewSize, dirty: .zero)
        if let layer = document.allLayers.first(where: { $0.kind == .adjustment }) {
            let frames = try (0..<24).map { step in
                var hue = HueSaturationParams()
                hue.hue = Float(step * 7)
                hue.saturation = Float(step % 5)
                document.updateLayer(layer.id) { $0.content = .adjustment(.hueSaturation(hue)) }
                return try measure(fit, dirty: nil)
            }
            report("adjustment_drag", frames)
            document.updateLayer(layer.id) { $0.content = layer.content }
            _ = try measure(fit, dirty: nil)
        }
        if let layer = document.layers.first(where: \.isGroup) ?? document.activeLayer {
            let frames = try (0..<24).map { step in
                document.updateLayer(layer.id) { $0.opacity = 1 - Float(step) * 0.03 }
                return try measure(fit, dirty: nil)
            }
            report("opacity_drag", frames)
        }
        Bench.report("metal_residency_peak_mb", Double(peakResidentBytes) / 1_048_576)
        Bench.report("metal_footprint_peak_mb", Bench.peakFootprintMB() - baseline)
    }

    // Keep the scenario on the sampled stack so setup and fixture allocation can
    // be excluded when exporting the Time Profiler tables.
    @inline(never)
    private func profileFirstFrame(_ document: Document, viewport: Viewport, viewSize: CGSize) throws {
        for _ in 0..<48 {
            try autoreleasepool {
                let canvas = Compositor()
                try canvas.renderViewportFrame(document, viewport: viewport, viewSize: viewSize, dirty: nil)
            }
        }
    }

    @inline(never)
    private func profileColdRefinement(_ document: Document, viewport: Viewport, viewSize: CGSize) throws {
        for _ in 0..<12 {
            try autoreleasepool {
                let canvas = Compositor()
                _ = try canvas.renderViewportFramesUntilRefined(document, viewport: viewport, viewSize: viewSize, dirty: nil)
            }
        }
    }

    @inline(never)
    private func profileOpacityDrag(_ source: Document, viewport: Viewport, viewSize: CGSize) throws {
        var document = source
        let canvas = Compositor()
        _ = try canvas.renderViewportFramesUntilRefined(document, viewport: viewport, viewSize: viewSize, dirty: nil)
        guard let layer = document.layers.first(where: \.isGroup) ?? document.activeLayer else { return }
        for _ in 0..<5 {
            for step in 0..<24 {
                try autoreleasepool {
                    document.updateLayer(layer.id) { $0.opacity = 1 - Float(step) * 0.03 }
                    try canvas.renderViewportFrame(document, viewport: viewport, viewSize: viewSize, dirty: nil)
                }
            }
        }
    }
}
