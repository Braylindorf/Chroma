import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import PrismColorCatalog
import PrismColorCore
import Testing

/// Runs on both sides of a Grayscale change under bench-lock.sh. Uses the regular complex project.
@MainActor @Suite(.serialized) struct GrayProfileBenchmark {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_BENCH_GRAY"] == "1"))
    func paintFillAndNativeFiles() throws {
        _ = try Bench.warmUpMetal(format: .rgba8)
        var document = ResourceBenchmarks.makeProject("complex")
        document.convertColorMode(to: .grayscale, depth: .eight)
        try #require(document.colorMode == .grayscale && document.pixelFormat == .rgba8)
        let session = try measurePaint(document)
        let fill = RGBA(r: 0.9, g: 0.2, b: 0.1)
        Bench.report("gray_fill_ms", Bench.median {
            let time = Bench.time { session.fillSelection(with: fill) }
            session.undo()
            return time
        })

        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("chroma-gray-bench-\(UUID())")
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let native = directory.appendingPathComponent("complex.chroma")
        let saved = session.document
        try Bench.fileOperation("gray_save_chroma") { try DocumentIO.writeNative(saved, to: native) }
        try Bench.fileOperation("gray_open_chroma") { _ = try DocumentIO.read(from: native) }
        Bench.report("gray_file_mb", Bench.fileMB(native))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_BENCH_DISPLAY_PROFILE"] != nil))
    func profilePresentation() throws {
        let id = try #require(ProcessInfo.processInfo.environment["CHROMA_BENCH_DISPLAY_PROFILE"])
        let entry = try #require(ProfileCatalog.entry(id: id))
        guard case .available(let icc, _) = CatalogResolver(files: []).resolve(entry).availability else {
            throw ColorError("Unavailable benchmark profile")
        }
        let profile = try WorkingColorProfile(bytes: icc.bytes, origin: .assigned)
        _ = try Bench.warmUpMetal(format: ResourceBenchmarks.format)
        var document = ResourceBenchmarks.makeProject("complex")
        if entry.colorModel == .gray {
            document = try document.convertingGrayMode(to: .grayscale, depth: document.bitDepth, profile: profile)
        } else {
            document.colorProfile = profile
        }
        _ = try measurePaint(document)
    }

    private func measurePaint(_ document: Document) throws -> EditorSession {
        let app = AppModel()
        let session = EditorSession(document: document, name: "Gray benchmark", app: app)
        session.selectLayer(try #require(document.allLayers.last(where: { $0.kind == .pixels && !$0.locks.contains(.pixels) })?.id))
        session.setActiveTool(.brush)
        app.foregroundColor = RGBA(r: 0.9, g: 0.2, b: 0.1)
        let brush = session.activeTool
        app.toolOptions.paint.brush.diameter = 200
        app.toolOptions.paint.brush.hardness = 0.3
        let viewSize = CGSize(width: 1512, height: 900)
        let fit = Viewport.fit(document.size, in: viewSize)
        var full = fit
        full.zoom = 1

        for (label, viewport) in [("fit", fit), ("100pct", full)] {
            let compositor = Compositor()
            Bench.report("gray_\(label)_first_ms", try Bench.time {
                try compositor.renderViewportFrame(session.document, viewport: viewport, viewSize: viewSize, dirty: nil)
            })
            var frames = [Double](), events = [Double](), commits = [Double]()
            for stroke in 0..<5 {
                let y = document.size.height / 2 + stroke * 35
                let start = document.size.width / 2 - 400
                brush.mouseDown(ToolEvent(location: CGPoint(x: start, y: y), timestamp: 0), session)
                for i in 1...48 {
                    let x = start + i * 16
                    events.append(Bench.time {
                        brush.mouseDragged(ToolEvent(location: CGPoint(x: x, y: y), timestamp: Double(i) / 120), session)
                    })
                    if i.isMultiple(of: 2) {
                        let dirty = IntRect(x: x - 132, y: y - 100, width: 232, height: 200)
                        frames.append(try Bench.time {
                            try compositor.renderViewportFrame(session.document, viewport: viewport, viewSize: viewSize, dirty: dirty)
                        })
                    }
                }
                commits.append(Bench.time {
                    brush.mouseUp(ToolEvent(location: CGPoint(x: start + 768, y: y), timestamp: 1), session)
                    session.endPendingToolEdits()
                })
            }
            Bench.reportFrames("gray_\(label)_paint_frame", frames)
            Bench.reportFrames("gray_\(label)_brush_event_main", events)
            Bench.reportFrames("gray_\(label)_brush_finish", commits)
        }

        return session
    }
}
