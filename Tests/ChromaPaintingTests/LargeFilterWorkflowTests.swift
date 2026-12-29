import ChromaCore
import ChromaRender
@testable import ChromaTestSupport
import Foundation
import Synchronization
import Testing
@testable import ChromaUI

@MainActor @Suite struct LargeFilterWorkflowTests {
    @Test func lastFilterGathersNativeColorAndMaskAcrossTheCanvas() throws {
        let size = IntSize(width: 16_401, height: 3)
        let left = IntPoint(x: 0, y: 1)
        let right = IntPoint(x: size.width - 1, y: 1)
        let before = SIMD4<Float>(1.231415, -0.281733, 0.1251234, 0.5)
        let from = SIMD4<Float>(2.872345, -0.981345, 0.329167, 0.75)
        var raster = RasterContent(format: .rgba32f)
        raster.writeFloatPixels([before], in: IntRect(origin: left, size: IntSize(width: 1, height: 1)), selection: nil)
        raster.writeFloatPixels([from], in: IntRect(origin: right, size: IntSize(width: 1, height: 1)), selection: nil)
        var layer = Layer(name: "Paint", content: .pixels(raster))
        var mask = LayerMask(size: size, fill: 0)
        mask.buffer[left.x, left.y] = 10
        mask.buffer[right.x, right.y] = 230
        layer.mask = mask
        let defaults = TestDefaults.make("large-filter")
        let app = AppModel(swatchDefaults: defaults)
        let document = Document(size: size, pixelFormat: .rgba32f, layers: [layer], background: nil)
        let session = EditorSession(document: document, name: "Large Filter", app: app, viewDefaults: defaults)
        var coverage = GrayBuffer(size: size)
        coverage[left.x, left.y] = 127
        session.setSelection(Selection(mask: coverage), name: "Set Selection")

        func color(_ p: IntPoint) -> SIMD4<Float>? { session.document.activeLayer?.raster?.pixel(atDocument: p) }
        func maskCode() -> UInt16? { session.document.activeLayer?.mask?.code(atDocument: left) }
        let index = session.history.currentIndex
        session.applyFilter(.offset(dx: 1, dy: 0, wrap: true))
        let blended = before + (from - before) * (Float(127) / 255)
        #expect(session.history.currentIndex == index + 1)
        #expect(color(left) == blended)
        #expect(color(right) == from)
        #expect(maskCode() == UInt16(2570))
        session.undo()
        #expect(color(left) == before)
        session.redo()
        #expect(color(left) == blended)

        session.paintTarget = .mask
        session.applyLastFilter()
        #expect(maskCode() == UInt16(30840))
        #expect(color(left) == blended)
        session.undo()
        #expect(maskCode() == UInt16(2570))
        session.redo()
        #expect(maskCode() == UInt16(30840))
    }

    @Test(arguments: [false, true])
    func oversizedPreviewUsesWorkerAndCancelRestoresBase(_ editsMask: Bool) async throws {
        let size = IntSize(width: 16_401, height: 3)
        let right = IntPoint(x: size.width - 1, y: 1)
        let left = IntPoint(x: 0, y: 1)
        var raster = RasterContent(format: .rgba8)
        raster.write(PixelBuffer(width: 1, height: 1, fill: .white), atDocument: right)
        var layer = Layer(name: "Paint", content: .pixels(raster))
        var mask = LayerMask(size: size, fill: 0)
        mask.buffer[right.x, right.y] = 255
        layer.mask = mask
        let defaults = TestDefaults.make("large-filter-preview")
        let app = AppModel(swatchDefaults: defaults)
        let document = Document(size: size, pixelFormat: .rgba8, layers: [layer], background: nil)
        let session = EditorSession(document: document, name: "Large Filter Preview", app: app, viewDefaults: defaults)
        if editsMask { session.paintTarget = .mask }
        let engine = session.filterEngine
        let filter = Filter.offset(dx: 1, dy: 0, wrap: true)
        let edit = LayerPreview.Edit(pixels: {
            #expect(!Thread.isMainThread)
            try engine.apply(filter, to: &$0, canvas: $1, selection: $2)
        }, mask: {
            #expect(!Thread.isMainThread)
            return try engine.apply(filter, to: &$0, canvas: $1, selection: $2)
        })
        func revealsLeft() -> Bool {
            let active = session.document.activeLayer
            if editsMask { return active?.mask?.value(atDocument: left) == 255 }
            return active?.raster?.pixel(atDocument: left).w == 1
        }

        let preview = LayerPreview()
        let index = session.history.currentIndex
        #expect(preview.begin(session) == nil)
        preview.update(session, delay: .zero, edit)
        #expect(await eventually { revealsLeft() })
        #expect(session.history.currentIndex == index)
        preview.cancel(session)
        #expect(!revealsLeft())
        #expect(session.history.currentIndex == index)

        // OK keeps the pixels already shown as one step.
        let accepted = LayerPreview()
        #expect(accepted.begin(session) == nil)
        accepted.update(session, delay: .zero, edit)
        #expect(await eventually { revealsLeft() })
        var isDone = false
        accepted.commit(session, name: "Offset", edit) { isDone = true }
        #expect(isDone, "nothing to wait for")
        #expect(revealsLeft() && session.history.currentIndex == index + 1)
        session.undo()
        #expect(!revealsLeft())
    }

    /// A slow edit leaves the main thread alone: slider changes return at once, and OK waits for it without blocking.
    @Test func previewAndOKLeaveTheMainThreadFree() async throws {
        let defaults = TestDefaults.make("preview-off-main")
        let document = Document(size: IntSize(width: 16, height: 16), background: .white)
        let session = EditorSession(document: document, name: "Slow", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
        let engine = session.filterEngine
        let gate = DispatchSemaphore(value: 0)
        let edit = LayerPreview.Edit(pixels: {
            #expect(!Thread.isMainThread)
            gate.wait()
            try engine.applyAdjustment(.invert, to: &$0, canvas: $1, selection: $2)
        })
        func isInverted() -> Bool { session.document.activeLayer?.raster?.pixel(atDocument: .zero).x == 0 }

        let preview = LayerPreview()
        #expect(preview.begin(session) == nil)
        preview.update(session, delay: .zero, edit)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!isInverted())
        gate.signal()
        #expect(await eventually { isInverted() })

        // A newer value is still pending when OK comes. Slider reports from then on are ignored.
        preview.update(session, delay: .seconds(60), edit)
        var isDone = false
        preview.commit(session, name: "Invert", edit) { isDone = true }
        #expect(preview.isCommitting && !isDone)
        #expect(session.history.entries.count == 1 && preview.okDisabledReason != nil)
        preview.update(session, delay: .zero, edit)
        gate.signal()
        #expect(await eventually { isDone })
        #expect(isInverted() && session.history.entries.map(\.name) == ["Open", "Invert"])

        // Cancel wins even after OK starts a worker that won't stop until it returns its pixels.
        let cancelled = LayerPreview()
        #expect(cancelled.begin(session) == nil)
        cancelled.update(session, delay: .seconds(60), edit)
        let started = Mutex(false)
        let applying = LayerPreview.Edit(pixels: { [apply = edit.pixels] in
            started.withLock { $0 = true }
            try apply(&$0, $1, $2)
        })
        cancelled.commit(session, name: "Invert", applying) { Issue.record("OK finished after Cancel") }
        #expect(await eventually { started.withLock { $0 } })
        #expect(cancelled.isCommitting)
        cancelled.cancel(session)
        gate.signal()
        #expect(await eventually { !cancelled.isCommitting })
        #expect(isInverted() && session.history.entries.count == 2)
    }

    /// Edits that can't stop when they are replaced don't pile up: one may go on beside the newest, and a value replaced
    /// while it waits is never worked out.
    @Test func replacedPreviewsDontPileUp() async throws {
        let defaults = TestDefaults.make("preview-pile")
        let session = EditorSession(document: Document(size: IntSize(width: 16, height: 16), background: .white), name: "Pile",
                                    app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
        let engine = session.filterEngine, gate = DispatchSemaphore(value: 0), started = Mutex<[Int]>([])
        func edit(_ number: Int, stuck: Bool = true) -> LayerPreview.Edit {
            LayerPreview.Edit(pixels: {
                started.withLock { $0.append(number) }
                if stuck { gate.wait() }
                try engine.applyAdjustment(.invert, to: &$0, canvas: $1, selection: $2)
            })
        }
        func isInverted() -> Bool { session.document.activeLayer?.raster?.pixel(atDocument: .zero).x == 0 }
        let preview = LayerPreview()
        #expect(preview.begin(session) == nil)
        for number in 1...2 {
            preview.update(session, delay: .zero, edit(number))
            #expect(await eventually { started.withLock { $0.count } == number })
        }
        preview.update(session, delay: .zero, edit(3))
        try await Task.sleep(for: .milliseconds(100))
        preview.update(session, delay: .zero, edit(4, stuck: false))
        try await Task.sleep(for: .milliseconds(100))
        #expect(started.withLock { $0 } == [1, 2] && !isInverted())
        gate.signal()
        #expect(await eventually { isInverted() })
        #expect(started.withLock { $0 } == [1, 2, 4])

        // OK waits its turn as well, and Cancel ends the wait.
        preview.update(session, delay: .zero, edit(5))
        #expect(await eventually { started.withLock { $0.last } == 5 })
        preview.commit(session, name: "Invert", edit(6)) { Issue.record("OK finished after Cancel") }
        preview.cancel(session)
        gate.signal()
        gate.signal()
        #expect(await eventually { !preview.isCommitting })
        #expect(started.withLock { $0.last } == 5 && session.history.entries.count == 1 && !isInverted())
    }
}
