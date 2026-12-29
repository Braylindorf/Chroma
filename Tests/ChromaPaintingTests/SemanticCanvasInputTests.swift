import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing
import Synchronization

@MainActor @Suite(.serialized) struct SemanticCanvasInputTests {
    private let points = [IntPoint(x: 900, y: 1100), IntPoint(x: 2500, y: 1600), IntPoint(x: 4100, y: 2000)]
    private let black = CMYKSample.black(.cmyk16)
    private let chosen = CMYKSample(ink: [2570, 5140, 10280, 20560], alpha: 65535)

    private func make(_ w: Int = 6000, _ h: Int = 4000) throws -> EditorSession {
        let s = EditorSession(document: Document(size: .init(width: w, height: h), inkFormat: .cmyk16,
                                                 profile: try .generic()), name: "Semantic canvas input", app: AppModel())
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = w > 2000 ? 180 : 18
        s.options.paint.brush.hardness = 1
        return s
    }

    private func point(_ p: IntPoint) -> CGPoint { CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5) }
    private func stroke(_ s: EditorSession, at p: IntPoint, drag: Bool = true) {
        let e = ToolEvent(location: point(p))
        s.activeTool.mouseDown(e, s)
        if drag { s.activeTool.mouseDragged(e, s) }
        s.activeTool.mouseUp(e, s)
    }

    private func until(_ predicate: () -> Bool) async throws {
        try #require(await eventually(predicate))
    }

    private func inks(_ s: EditorSession, _ layer: LayerID) -> [CMYKSample?] {
        points.map { s.document.layer(layer)?.inkRaster?.sample(at: $0) }
    }

    private func window(_ w: CGFloat = 600, _ h: CGFloat = 400) -> NSWindow {
        let result = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: w, height: h),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        result.isReleasedWhenClosed = false
        return result
    }

    private func mouse(_ type: NSEvent.EventType, at p: IntPoint, canvas: CanvasNSView, session: EditorSession,
                       flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let viewPoint = session.viewport.documentToView(point(p), viewSize: canvas.bounds.size)
        return try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(viewPoint, to: nil),
                                               modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: canvas.window?.windowNumber ?? 0, context: nil,
                                               eventNumber: 1, clickCount: 1, pressure: 1))
    }

    @Test func conversionKeepsLiveGuidePosition() async throws {
        let s = try make(360, 180)
        s.addGuide(.vertical, at: 35)
        let guide = try #require(s.document.guides.first?.id)
        s.convertMode(to: .cmyk, depth: .eight)
        s.moveGuide(guide, to: 70, commit: false)
        try #require(s.document.guides.first?.position == 70)
        try await until { !s.isConvertingMode }
        #expect(s.document.guides.first?.position == 70)
    }

    @Test func thumbnailClicksKeepTheirOrder() async throws {
        let s = try make()
        let id = try #require(s.document.activeLayerID)
        s.addMask(id, .revealAll)
        let w = window()
        let canvas = CanvasNSView(session: s)
        w.contentView = canvas
        canvas.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        canvas.layout()
        defer { w.close() }
        s.setViewport(Viewport(zoom: 0.2, center: CGPoint(x: 2400, y: 1600)), animated: false)
        stroke(s, at: points[0])
        // Same calls as clicking first the mask thumbnail and then the pixel thumbnail in LayersList.
        s.selectLayer(id)
        s.paintTarget = .mask
        #expect(s.paintTarget == .mask)
        s.selectLayer(id)
        s.paintTarget = .pixels
        let p = points[1]
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: p, canvas: canvas, session: s))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: p, canvas: canvas, session: s))
        await s.waitForPendingToolEdits()
        let mask = s.document.layer(id)?.mask?.value(atDocument: p)
        #expect(s.paintTarget == .pixels)
        #expect(inks(s, id)[1] == black && mask == 255)
    }

    @Test func pointerUsesViewAtClickTime() async throws {
        let s = try make()
        let id = try #require(s.document.activeLayerID)
        let w = window()
        let canvas = CanvasNSView(session: s)
        w.contentView = canvas
        canvas.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        canvas.layout()
        defer { w.close() }
        s.setViewport(Viewport(zoom: 0.2, center: CGPoint(x: 2500, y: 1600)), animated: false)
        stroke(s, at: points[0])
        s.endPendingToolEdits()
        let target = points[1], afterPan = IntPoint(x: 3500, y: 1600)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: target, canvas: canvas, session: s))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: target, canvas: canvas, session: s))
        // Pan before the released worker publishes.
        s.setViewport(Viewport(zoom: 0.2, center: CGPoint(x: 3500, y: 1600)), animated: false)
        await s.waitForPendingToolEdits()
        let raster = s.document.layer(id)?.inkRaster
        let clicked = raster?.sample(at: target), shifted = raster?.sample(at: afterPan)
        #expect(clicked == black && shifted == .clear)
    }

    @Test func toolSwitchAcrossWindowsKeepsLatestRequest() async throws {
        let first = try make()
        let app = first.app
        let busy = app.adopt(first.document, name: "Busy")
        let other = app.adopt(first.document, name: "Other")
        busy.options.paint.brush.diameter = 180
        busy.options.paint.brush.hardness = 1
        for p in points { stroke(busy, at: p) }
        other.setActiveTool(.pencil)
        #expect(other.activeToolID == .pencil)
        other.setActiveTool(.brush)
        #expect(other.activeToolID == .brush)
        await busy.waitForPendingToolEdits()
        #expect(other.activeToolID == .brush)
    }
}

extension SemanticCanvasInputTests {
    @Test func burstDragPreservesEndpointAndInputBudget() async throws {
        let s = try make()
        let w = window(), canvas = CanvasNSView(session: s)
        w.contentView = canvas
        defer { w.close() }
        stroke(s, at: points[0])
        s.endPendingToolEdits()
        s.options.paint.brush.diameter = 3
        s.setViewport(Viewport(zoom: 1, center: point(points[1])), animated: false)
        let start = points[1], end = IntPoint(x: start.x+220, y: start.y)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: start, canvas: canvas, session: s))
        var times = [(start: UInt64, stop: UInt64, wall: Double, cpu: Double)]()
        let probe = ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"
        let trace = probe && ProcessInfo.processInfo.environment["CHROMA_DRAG_TRACE"] == "1" ? DragThreadTrace() : nil
        defer { trace?.stop() }
        for index in 0..<2048 {
            let p = IntPoint(x: start.x + 220*index/2048, y: start.y)
            let event = try mouse(.leftMouseDragged, at: p, canvas: canvas, session: s)
            let start = DispatchTime.now().uptimeNanoseconds
            let cpu = probe ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : 0
            canvas.mouseDragged(with: event)
            if probe {
                let stop = DispatchTime.now().uptimeNanoseconds
                let work = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu
                times.append((start, stop, Double(stop - start) / 1e6, Double(work) / 1e6))
            }
        }
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: end, canvas: canvas, session: s))
        if probe {
            let sorted = times.sorted { $0.wall < $1.wall }
            let max = sorted[2047]
            print("CMYK16 2048 AppKit drags wall p99 \(sorted[2027].wall) ms, max \(max.wall) ms, CPU at wall maximum \(max.cpu) ms")
            if let trace { print("Worst drag thread state samples", trace.states(from: max.start, to: max.stop)) }
            #expect(sorted[2027].wall <= 1 && times.allSatisfy { $0.cpu <= 1 })
            // Unified logging can block the emitter waiting for logd's buffer during a synthetic burst.
            // The paired logging-disabled probe also enforces the strict wall-clock limit on every event.
            if ProcessInfo.processInfo.environment["OS_ACTIVITY_MODE"] == "disable" {
                #expect(max.wall <= 1)
            }
        }
        await s.waitForPendingToolEdits()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: end) == black)
    }
}

extension SemanticCanvasInputTests {
    @Test func brushKeepsLayerRecipeTipAndSelection() async throws {
        let s = try make(720, 400)
        let base = try #require(s.document.activeLayerID)
        s.newLayer()
        let other = try #require(s.document.activeLayerID)
        s.selectLayer(base)
        s.options.paint.brush.diameter = 240
        stroke(s, at: .init(x: 50, y: 80))
        s.endPendingToolEdits()
        s.options.paint.brush.diameter = 16
        s.setInk(chosen, target: .foreground)
        let canvas = CanvasNSView(session: s), w = window()
        w.contentView = canvas
        defer { w.close() }
        let p = IntPoint(x: 310, y: 180)
        s.setViewport(Viewport(zoom: 1, center: point(p)), animated: false)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: p, canvas: canvas, session: s))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: p, canvas: canvas, session: s))
        s.setSelection(Selection(rect: IntRect(x: 0, y: 0, width: 32, height: 32), canvas: s.document.size), name: "Select Corner")
        s.options.paint.brush.diameter = 180
        s.selectLayer(other)
        s.resetPaintColors()
        await s.waitForPendingToolEdits()
        let raster = s.document.layer(base)?.inkRaster
        #expect(raster?.sample(at: p) == chosen)
        #expect(raster?.sample(at: .init(x: p.x + 30, y: p.y)) == .clear)
        #expect(s.document.layer(other)?.inkRaster?.sample(at: p) == .clear)
        #expect(s.document.activeLayerID == other)
    }

    @Test func replacementMaskCannotReceiveAnEarlierGesture() async throws {
        let s = try make(720, 400), w = window()
        let id = try #require(s.document.activeLayerID)
        s.addMask(id, .revealAll)
        let oldMask = try #require(s.document.layer(id)?.mask?.identity)
        let canvas = CanvasNSView(session: s)
        w.contentView = canvas
        defer { w.close() }
        s.options.paint.brush.diameter = 240
        stroke(s, at: .init(x: 60, y: 100))
        s.endPendingToolEdits()
        s.paintTarget = .mask
        let p = IntPoint(x: 360, y: 200)
        s.setViewport(Viewport(zoom: 1, center: point(p)), animated: false)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: p, canvas: canvas, session: s))
        // Add Layer Mask protects an existing mask. Replace it through the two layer commands.
        s.deleteMask(id)
        s.addMask(id, .revealAll)
        let replacement = try #require(s.document.layer(id)?.mask?.identity)
        #expect(replacement != oldMask)
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: p, canvas: canvas, session: s))
        await s.waitForPendingToolEdits()
        let mask = try #require(s.document.layer(id)?.mask)
        #expect(mask.identity == replacement)
        #expect(mask.value(atDocument: p) == 255)
        #expect(s.document.layer(id)?.inkRaster?.sample(at: p) == .clear)
    }

    @Test func saveSealsSubmittedStrokeSamples() async throws {
        let s = try make(720, 400)
        let canvas = CanvasNSView(session: s), w = window()
        w.contentView = canvas
        defer { w.close() }
        s.options.paint.brush.diameter = 240
        stroke(s, at: .init(x: 60, y: 80))
        s.endPendingToolEdits()
        s.options.paint.brush.diameter = 9
        let p = IntPoint(x: 320, y: 200), q = IntPoint(x: 370, y: 210)
        s.setViewport(Viewport(zoom: 1, center: point(p)), animated: false)
        canvas.mouseDown(with: try mouse(.leftMouseDown, at: p, canvas: canvas, session: s))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: q, canvas: canvas, session: s))
        canvas.mouseUp(with: try mouse(.leftMouseUp, at: q, canvas: canvas, session: s))
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = await withCheckedContinuation { done in
            DocumentActions.write(s, to: url, format: .chroma) { done.resume(returning: $0) }
        }
        try #require(saved)
        let savedRaster = try DocumentIO.read(from: url).activeLayer?.inkRaster
        #expect(savedRaster?.sample(at: p) == black && savedRaster?.sample(at: q) == black)
    }
}

extension SemanticCanvasInputTests {
    @Test func earlierFillAndDuplicatePreserveLaterLayerChoice() async throws {
        let s = try make(512, 320)
        let base = try #require(s.document.activeLayerID)
        s.newLayer()
        let other = try #require(s.document.activeLayerID)
        s.selectLayer(base)
        s.options.paint.brush.diameter = 200
        stroke(s, at: .init(x: 90, y: 80))
        s.endPendingToolEdits()
        s.setInk(chosen, target: .foreground)
        FillDialog.applyInkFill(.foreground, to: s, opacity: 1, preserve: false)
        s.duplicateActiveLayer()
        s.selectLayer(other)
        s.resetPaintColors()
        await s.waitForPendingToolEdits()
        let p = IntPoint(x: 400, y: 200)
        #expect(s.document.activeLayerID == other)
        #expect(s.document.layer(base)?.inkRaster?.sample(at: p) == chosen)
        #expect(s.document.layer(other)?.inkRaster?.sample(at: p) == .clear)
        #expect(s.document.layers.last { $0.name.hasSuffix(" copy") }?.inkRaster?.sample(at: p) == chosen)
    }
}

extension SemanticCanvasInputTests {
    @Test func pickerOpensImmediatelyWithItsRequestedSample() async throws {
        let s = try make(360, 180)
        s.fillInks(chosen)
        s.options.paint.eyedropperSampleSize = 101
        let sampler = s.tool(for: .eyedropper), e = ToolEvent(location: CGPoint(x: 90, y: 90))
        sampler.mouseDown(e, s)
        sampler.mouseUp(e, s)
        s.activeDialog = .colorPicker(.foreground)
        #expect(s.activeDialog == .colorPicker(.foreground))
        let recipe = try #require(s.pickerInk)
        s.resetPaintColors()
        let initial = await Task.detached { recipe.resolved() }.value
        #expect(initial == chosen)
        #expect(s.document.foregroundInk == black)
    }
}

/// Optional sampler for distinguishing a runnable main thread from one waiting on a lock or fence.
/// A separate thread samples only this test process's main thread. Regular timing runs omit it.
private final class DragThreadTrace: Sendable {
    private let stopped = Atomic(false)
    private let samples = Mutex<[(UInt64, Int32)]>([])
    private let done = DispatchGroup()

    @MainActor init() {
        let main = pthread_mach_thread_np(pthread_self())
        DispatchQueue.global(qos: .userInteractive).async(group: done) { [self] in
            var observations: [(UInt64, Int32)] = []
            while !stopped.load(ordering: .relaxed) {
                var info = thread_basic_info_data_t()
                var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
                let result = withUnsafeMutablePointer(to: &info) { pointer in
                    pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        thread_info(main, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                    }
                }
                if result == KERN_SUCCESS { observations.append((DispatchTime.now().uptimeNanoseconds, info.run_state)) }
                usleep(100)
            }
            samples.withLock { $0 = observations }
        }
    }

    func stop() {
        stopped.store(true, ordering: .relaxed)
        done.wait()
    }

    func states(from start: UInt64, to end: UInt64) -> [Int32: Int] {
        stop()
        return samples.withLock { samples in
            var counts: [Int32: Int] = [:]
            for (time, state) in samples where (start...end).contains(time) { counts[state, default: 0] += 1 }
            return counts
        }
    }
}
