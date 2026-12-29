import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct CMYKInputOrderingTests {
    private func session(_ format: CMYKFormat = .cmyk16, width: Int = 300, height: Int = 160) throws -> EditorSession {
        EditorSession(document: Document(size: .init(width: width, height: height), inkFormat: format, profile: try .generic()),
                      name: "Ink gestures", app: AppModel())
    }

    private func event(_ x: Int, _ y: Int, modifiers: ToolModifiers = []) -> ToolEvent {
        ToolEvent(location: CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5), modifiers: modifiers)
    }

    private func stroke(_ s: EditorSession, _ e: ToolEvent) {
        s.activeTool.mouseDown(e, s)
        s.activeTool.mouseUp(e, s)
    }

    private func until(_ condition: () -> Bool) async throws {
        try #require(await eventually(condition))
    }

    @Test func undoSkipsPendingColorSample() async throws {
        let s = try session()
        s.newLayer()
        s.setActiveTool(.eyedropper)
        s.options.paint.eyedropperSampleSize = 101
        s.options.paint.eyedropperSampleAllLayers = true
        stroke(s, event(110, 65))
        s.undo()
        await s.waitForPendingToolEdits()
        #expect(s.document.layers.count == 1)
        #expect(s.document.foregroundInk == .clear)
        s.redo()
        #expect(s.document.layers.count == 2)
    }

    @Test func rapidDiscreteEyedropperClicksKeepBothColorTargets() async throws {
        let s = try session()
        let id = try #require(s.document.activeLayerID)
        let foreground = CMYKSample(ink: [31, 65, 999, 19733], alpha: 65535)
        let background = CMYKSample(ink: [19733, 999, 65, 31], alpha: 65535)
        s.perform("Two plate recipes") { d in
            d.updateLayer(id) { $0.withInks {
                $0.fill(.init(x: 0, y: 0, width: 150, height: 160), with: foreground)
                $0.fill(.init(x: 150, y: 0, width: 150, height: 160), with: background)
            } }
        }
        s.setActiveTool(.eyedropper)
        s.options.paint.eyedropperSampleSize = 101
        stroke(s, event(75, 70))
        stroke(s, event(225, 70, modifiers: .option))
        s.setActiveTool(.brush)
        await s.waitForPendingToolEdits()
        #expect(s.document.backgroundInk == background)
        #expect(s.document.foregroundInk == foreground)
    }

    @Test func temporaryAreaPickColorsTheEntireFollowingStroke() async throws {
        let s = try session(width: 500, height: 200)
        let id = try #require(s.document.activeLayerID)
        let chosen = CMYKSample(ink: [31, 65, 999, 19733], alpha: 65535)
        s.perform("Solid mix on left") { d in
            d.updateLayer(id) { $0.withInks { $0.fill(.init(x: 0, y: 0, width: 130, height: 200), with: chosen) } }
        }
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 90
        s.options.paint.brush.hardness = 1
        s.options.paint.eyedropperSampleSize = 101
        s.options.paint.eyedropperSampleAllLayers = true
        let picker = s.tool(for: .eyedropper)
        let pick = event(66, 100)
        picker.mouseDown(pick, s)
        picker.mouseUp(pick, s)
        // The canvas releases the temporary eyedropper without deactivating the persistent brush.
        let start = event(220, 100), end = event(410, 100)
        s.activeTool.mouseDown(start, s)
        try await until { s.document.foregroundInk == chosen }
        let sampleAtStart = s.document.activeLayer?.inkRaster?.sample(at: .init(x: 220, y: 100))
        #expect(s.activeTool.hasPendingState)
        s.activeTool.mouseDragged(end, s)
        s.activeTool.mouseUp(end, s)
        await s.waitForPendingToolEdits()
        let sampleAtEnd = s.document.activeLayer?.inkRaster?.sample(at: .init(x: 410, y: 100))
        #expect(sampleAtStart == chosen)
        #expect(sampleAtEnd == chosen)
    }

    @Test func temporaryPickReadsThePrecedingReleasedStroke() async throws {
        let s = try session(width: 420, height: 200)
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 130
        s.options.paint.brush.hardness = 1
        s.options.paint.brush.opacity = 0.5
        s.options.paint.eyedropperSampleSize = 11
        s.options.paint.eyedropperSampleAllLayers = true
        let first = event(90, 95), second = event(300, 95)
        stroke(s, first)
        let sampler = s.tool(for: .eyedropper)
        sampler.mouseDown(first, s)
        sampler.mouseUp(first, s)
        s.options.paint.brush.opacity = 1
        stroke(s, second)
        await s.waitForPendingToolEdits()
        let expected = CMYKSample.clear.painted(with: .black(.cmyk16), coverage: 0.5, format: .cmyk16,
                                                locked: false, erase: false)
        #expect(s.document.foregroundInk == expected)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .init(x: 300, y: 95)) == expected)
    }

    @Test func queuedStrokesCompositeAndUndoIndividually() async throws {
        let s = try session(width: 420, height: 200)
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 130
        s.options.paint.brush.hardness = 1
        s.options.paint.brush.opacity = 0.5
        let first = event(95, 95), second = event(145, 95)
        let left = IntPoint(x: 52, y: 95), overlap = IntPoint(x: 120, y: 95), right = IntPoint(x: 195, y: 95)
        let ink = CMYKSample.black(.cmyk16)
        let once = CMYKSample.clear.painted(with: ink, coverage: 0.5, format: .cmyk16, locked: false, erase: false)
        let twice = once.painted(with: ink, coverage: 0.5, format: .cmyk16, locked: false, erase: false)
        func sample(_ p: IntPoint) -> CMYKSample? { s.document.activeLayer?.inkRaster?.sample(at: p) }
        stroke(s, first)
        stroke(s, second)
        // Undo must commit both released strokes in order before reverting only the second.
        s.undo()
        await s.waitForPendingToolEdits()
        #expect(sample(left) == once && sample(overlap) == once && sample(right) == .clear)
        s.redo()
        #expect(sample(left) == once && sample(overlap) == twice && sample(right) == once)
        s.undo()
        s.undo()
        await s.waitForPendingToolEdits()
        #expect(sample(left) == .clear)
        // An unfinished follow-up consumes Undo as a cancellation while its released predecessor survives.
        stroke(s, first)
        s.activeTool.mouseDown(second, s)
        s.undo()
        await s.waitForPendingToolEdits()
        #expect(sample(left) == once && sample(right) == .clear)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"))
    func consecutiveWideStrokesMeetInputBudget() async throws {
        let s = try session(width: 6000, height: 4000)
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 1000
        s.options.paint.brush.hardness = 1
        let e = event(3100, 2200), e2 = event(1500, 1800)
        func time(_ body: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            body()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        let first = time { s.activeTool.mouseDown(e, s) }
        let up = time { s.activeTool.mouseUp(e, s) }
        let second = time { s.activeTool.mouseDown(e2, s) }
        let barrier = time { s.endPendingToolEdits() }
        print("Native input 1000px CMYK16 brush first down \(first) ms, first up \(up) ms, next down \(second) ms, command barrier \(barrier) ms")
        await s.waitForPendingToolEdits()
        let donor = try #require(s.document.activeLayer)
        s.perform("31 layers") { d in
            d.layers = (0..<31).map { _ in EditorSession.reidentified(donor) }
            d.setActiveLayer(d.layers.last?.id)
        }
        s.setActiveTool(.eyedropper)
        s.options.paint.eyedropperSampleSize = 101
        s.options.paint.eyedropperSampleAllLayers = true
        let times = (0..<7).map { i in time { s.activeTool.mouseDown(event(3100+i, 2200), s) } }
        let pickerBarrier = time { s.setActiveTool(.brush) }
        print("Native input 101px merged eyedropper downs \(times) ms, tool switch \(pickerBarrier) ms")
        await s.waitForPendingToolEdits()
        #expect(first <= 1 && second <= 1 && barrier < 16 && pickerBarrier < 16)
        #expect((times.max() ?? 0) <= 1)
    }
}

extension CMYKInputOrderingTests {
    @Test(arguments: CMYKFormat.allCases)
    func clippingWaitsForPendingBrushAndHasItsOwnUndo(format: CMYKFormat) async throws {
        let defaults = TestDefaults.make("ink-clip-brush")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        let doc = Document(size: IntSize(width: 300, height: 160), inkFormat: format, profile: try .generic())
        let s = EditorSession(document: doc, name: "Clipped inks", app: app, viewDefaults: defaults)
        let base = try #require(s.document.activeLayerID)
        let inside = IntPoint(x: 50, y: 65), outside = IntPoint(x: 210, y: 65)
        let paper = CMYKSample.paper(format), black = CMYKSample.black(format)
        s.perform("Fill base") { d in
            d.updateLayer(base) { $0.withInks { $0.fill(IntRect(x: 0, y: 0, width: 150, height: 160), with: paper) } }
        }
        s.newLayer()
        let front = try #require(s.document.activeLayerID)
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 40
        s.options.paint.brush.hardness = 1
        stroke(s, event(inside.x, inside.y))
        stroke(s, event(outside.x, outside.y))
        s.toggleClippingMask(front)
        await s.waitForPendingToolEdits()
        #expect(s.document.layer(front)?.isClippingMask == true)
        #expect(s.document.layer(front)?.inkRaster?.sample(at: outside) == black)
        #expect(s.document.mergedInks(at: inside).quantized(to: format) == black)
        #expect(s.document.mergedInks(at: outside).quantized(to: format) == .clear)
        s.undo()
        #expect(s.document.layer(front)?.isClippingMask == false)
        #expect(s.document.mergedInks(at: outside).quantized(to: format) == black)
        s.redo()
        #expect(s.document.layer(front)?.isClippingMask == true)
        #expect(s.document.mergedInks(at: outside).quantized(to: format) == .clear)
    }
}
