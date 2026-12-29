import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
import Foundation
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct Exact16ResamplingBenchmark {
    nonisolated private static let variant = ProcessInfo.processInfo.environment["CHROMA_BENCH_EXACT16_RESAMPLING"]
    nonisolated private static let operation = ProcessInfo.processInfo.environment["CHROMA_BENCH_EXACT16_OPERATION"] ?? "imageSize"
    nonisolated private static let enabled = variant == "half" || variant == "exact"

    @Test(.enabled(if: enabled && operation == "imageSize"))
    func imageSize() throws {
        let document = try fixture()
        for (name, size) in [("down", IntSize(width: 4500, height: 3000)), ("up", IntSize(width: 7500, height: 5000))] {
            let before = Bench.footprintMB()
            var elapsed: [Double] = []
            for _ in 0..<3 {
                var output = document
                let time = Bench.time { output = ImageOps.resizeImage(document, to: size, interpolation: .bicubic) }
                try #require(output.size == size)
                elapsed.append(time)
                Bench.report("exact_resampling_\(name)_held_mb", Bench.footprintMB() - before)
            }
            report("exact_resampling_\(name)", elapsed)
        }
    }

    @Test(.enabled(if: enabled && operation == "transform"))
    func transform() throws {
        var document = try fixture()
        let id = try #require(document.layers.last?.id)
        document.setActiveLayer(id)
        var mask = LayerMask(size: document.size, fill: 191)
        if Self.variant == "exact" { mask.promoteTo16Bit() }
        document.updateLayer(id) { $0.mask = mask }
        let session = EditorSession(document: document, name: "Transform Benchmark", app: AppModel())
        let view = CGSize(width: 1512, height: 900)
        session.viewport = Viewport.fit(document.size, in: view)
        session.viewSize = view
        session.options.selection.interpolation = .bilinear
        let center = try #require(document.activeLayer?.raster?.contentBounds()).cgRect
        let start = ToolEvent(location: CGPoint(x: center.midX, y: center.midY), modifiers: .control)
        let compositor = Compositor()
        var frames: [Double] = [], commits: [Double] = []
        _ = try compositor.renderViewportFramesUntilRefined(document, viewport: session.viewport, viewSize: view, dirty: nil)
        for _ in 0..<3 {
            SelectionTools.beginFreeTransform(session)
            let tool = session.activeTool
            tool.mouseDown(start, session)
            for i in 0..<7 {
                let e = ToolEvent(location: start.location + CGPoint(x: 0.625 + Double(i) * 2, y: 0.375), modifiers: .control)
                tool.mouseDragged(e, session)
                let preview = try #require(session.transformPreview)
                frames.append(try Bench.time {
                    try compositor.renderViewportFrame(document, viewport: session.viewport, viewSize: view,
                                                       dirty: .zero, transform: preview)
                })
            }
            commits.append(Bench.time { tool.commitPending(session) })
            try #require(session.history.current.name == "Free Transform")
            session.undo()
        }
        report("exact_transform_preview", frames)
        report("exact_transform_commit", commits)
    }

    @Test(.enabled(if: enabled && operation == "export"))
    func scaledExport() throws {
        let document = try fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        var options = ExportOptions()
        options.sixteenBit = true
        options.scale = 0.5
        let elapsed = try (0..<3).map { _ in
            try Bench.time { try DocumentActions.exportDocument(document, format: .png, options: options, to: url) }
        }
        report("exact_scaled_export", elapsed)
    }

    @Test(.enabled(if: enabled && operation == "text"))
    func text() throws {
        let document = try fixture()
        let layer = try #require(document.layers.first { $0.kind == .text })
        guard case .text(let content, _) = layer.content else { return }
        let elapsed = try (0..<5).map { _ in
            var output = RasterContent(format: document.pixelFormat)
            let time = Bench.time { output = TextRenderer.render(content, colorSpace: document.colorSpace, format: document.pixelFormat) }
            try #require(!output.surface.isEmpty)
            return time
        }
        report("exact_text_rasterization", elapsed)
    }

    @Test(.enabled(if: enabled && operation == "style"))
    func style() throws {
        let document = try fixture()
        var layer = try #require(document.layers.first { $0.kind == .text && $0.style?.dropShadow != nil })
        let isExact = Self.variant == "exact"
        layer.style?.dropShadow?.blendMode = .normal
        var isolated = document
        isolated.layers = [layer]
        let pad = try Int(#require(layer.style).maxExtent.rounded(.up))
        let region = try #require(layer.raster?.contentBounds()).insetBy(dx: -pad, dy: -pad)
        let elapsed = try (0..<3).map { _ in
            let compositor = Compositor()
            var output = RasterContent(format: document.pixelFormat)
            let time = try Bench.time {
                if isExact { output = try compositor.bakingExactStyle(for: layer, in: isolated) }
                else {
                    let pixels = try compositor.sample(isolated, in: region)
                    output = RasterContent(buffer: pixels, at: region.origin, format: document.pixelFormat)
                }
            }
            try #require(!output.surface.isEmpty)
            return time
        }
        report("exact_style_rasterization", elapsed)
    }

    private func fixture() throws -> Document {
        try #require(ResourceBenchmarks.format == .rgba16f)
        _ = try Bench.warmUpMetal(format: .rgba16f)
        var document = ResourceBenchmarks.makeProject("complex")
        try #require(document.size == .init(width: 6000, height: 4000) && document.allLayers.count == 31)
        if Self.variant == "exact" {
            document.convertPixelFormat(to: .rgba16u)
            for id in document.allLayers.map(\.id) {
                document.updateLayer(id) { $0.mask?.promoteTo16Bit() }
            }
        }
        Bench.report("exact_resampling_format", document.pixelFormat.rawValue)
        return document
    }

    private func report(_ name: String, _ elapsed: [Double]) {
        Bench.reportFrames(name, elapsed)
        Bench.report("\(name)_fastest_ms", elapsed.min() ?? 0)
        Bench.report("\(name)_peak_process_mb", Bench.peakFootprintMB())
    }
}
