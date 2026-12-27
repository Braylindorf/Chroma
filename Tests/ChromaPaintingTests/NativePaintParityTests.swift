import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct NativePaintParityTests {
    private let p = IntPoint(x: 310, y: 205), corner = IntPoint(x: 330, y: 95), end = IntPoint(x: 410, y: 210)
    private let chosen = CMYKSample(ink: [2570, 5140, 10280, 20560], alpha: 65535)

    private func session(_ size: IntSize, native: Bool = true) throws -> EditorSession {
        let document = native ? Document(size: size, inkFormat: .cmyk16, profile: try .generic())
            : Document(size: size, pixelFormat: .rgba16f, background: nil)
        let s = EditorSession(document: document, name: "Stroke parity", app: AppModel())
        s.setActiveTool(.brush)
        s.options.paint.brush.hardness = 1
        s.options.paint.brush.spacing = 0.15
        s.options.paint.brush.smoothing = 0
        return s
    }

    private func point(_ p: IntPoint) -> CGPoint { CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5) }
    private func canvas(_ s: EditorSession) -> (NSWindow, CanvasNSView) {
        let w = NSWindow(contentRect: NSRect(x: -6500, y: 0, width: 720, height: 400),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let c = CanvasNSView(session: s)
        w.contentView = c
        c.layout()
        s.setViewport(Viewport(zoom: 1, center: CGPoint(x: 360, y: 200)), animated: false)
        return (w, c)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: IntPoint, _ c: CanvasNSView, _ s: EditorSession,
                       flags: NSEvent.ModifierFlags = []) throws {
        let location = c.convert(s.viewport.documentToView(point(p), viewSize: c.bounds.size), to: nil)
        let e = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: c.window?.windowNumber ?? 0,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        switch type {
        case .leftMouseDown: c.mouseDown(with: e)
        case .leftMouseDragged: c.mouseDragged(with: e)
        default: c.mouseUp(with: e)
        }
    }

    private func priorStroke(_ s: EditorSession) {
        s.options.paint.brush.diameter = 280
        let e = ToolEvent(location: CGPoint(x: 65, y: 335))
        s.activeTool.mouseDown(e, s)
        s.activeTool.mouseUp(e, s)
        s.endPendingToolEdits()
        s.options.paint.brush.diameter = 5
    }

    @Test(arguments: [false, true]) func rapidCornerSurvivesCanvasAndSave(save: Bool) async throws {
        let s = try session(.init(width: 720, height: 400))
        let (w, c) = canvas(s)
        defer { w.close() }
        priorStroke(s)
        try mouse(.leftMouseDown, p, c, s)
        for x in 1...140 { try mouse(.leftMouseDragged, .init(x: p.x + x / 2, y: p.y), c, s) }
        try mouse(.leftMouseDragged, corner, c, s)
        try mouse(.leftMouseDragged, .init(x: corner.x + 1, y: corner.y), c, s)
        try mouse(.leftMouseDragged, end, c, s)
        try mouse(.leftMouseUp, end, c, s)
        var doc: Document
        if save {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
            defer { try? FileManager.default.removeItem(at: url) }
            let ok = await withCheckedContinuation { done in
                DocumentActions.write(s, to: url, format: .chroma) { done.resume(returning: $0) }
            }
            try #require(ok)
            doc = try DocumentIO.read(from: url)
        } else { await s.waitForPendingToolEdits(); doc = s.document }
        for sample in [p, corner, end] { #expect(doc.activeLayer?.inkRaster?.sample(at: sample) == .black(.cmyk16)) }
    }

    @Test func pressureCornerIsIndependentOfDeliveryRate() async throws {
        func draw(paced: Bool) async throws -> [CMYKSample?] {
            let s = try session(.init(width: 6000, height: 4000))
            s.options.paint.brush.diameter = 220
            s.options.paint.brush.pressureControlsOpacity = true
            s.options.paint.brush.pressureControlsSize = true
            let start = ToolEvent(location: point(p), pressure: 0.2, isTablet: true)
            let peak = ToolEvent(location: point(corner), pressure: 1, tilt: .init(x: 0.75, y: -0.1), isTablet: true)
            let last = ToolEvent(location: point(end), pressure: 0.2, isTablet: true)
            s.activeTool.mouseDown(start, s)
            for i in 0..<64 {
                s.activeTool.mouseDragged(start, s)
                if paced && i.isMultiple(of: 8) { try await Task.sleep(for: .milliseconds(22)) }
            }
            s.activeTool.mouseDragged(peak, s)
            s.activeTool.mouseDragged(last, s)
            s.activeTool.mouseUp(last, s)
            await s.waitForPendingToolEdits()
            return [p, corner, end].map { s.document.activeLayer?.inkRaster?.sample(at: $0) }
        }
        let paced = try await draw(paced: true), burst = try await draw(paced: false)
        #expect((paced[1]?.alpha ?? 0) > 50000 && burst == paced)
    }

    @Test func temporaryPickerSeesPrecedingDab() async throws {
        let s = try session(.init(width: 720, height: 400))
        let (w, c) = canvas(s)
        defer { w.close() }
        s.options.paint.eyedropperSampleSize = 1
        s.options.paint.eyedropperSampleAllLayers = false
        s.setInk(chosen, target: .foreground)
        priorStroke(s)
        let clicks: [(IntPoint, NSEvent.ModifierFlags)] = [(p, []), (p, .option), (end, [])]
        for (location, flags) in clicks {
            try mouse(.leftMouseDown, location, c, s, flags: flags)
            try mouse(.leftMouseUp, location, c, s, flags: flags)
        }
        await s.waitForPendingToolEdits()
        #expect(s.document.foregroundInk == chosen && s.document.activeLayer?.inkRaster?.sample(at: end) == chosen)
    }

    @Test func pickerReadsThePrecedingBucket() async throws {
        let s = try session(.init(width: 512, height: 512))
        s.setActiveTool(.paintBucket)
        s.options.paint.fillAntiAlias = false
        s.options.paint.fillSampleAllLayers = false
        s.options.paint.fillTolerance = 0
        s.setInk(chosen, target: .foreground)
        let e = ToolEvent(location: point(p))
        s.activeTool.mouseDown(e, s)
        let picker = s.tool(for: .eyedropper)
        var pick = ToolEvent(location: point(end))
        pick.modifiers = [.option]
        picker.mouseDown(pick, s)
        picker.mouseUp(pick, s)
        s.endPendingToolEdits()
        #expect(s.document.backgroundInk == chosen)
        #expect(s.history.current.name == "Paint Bucket")
    }

    @Test(arguments: CMYKFormat.allCases)
    func maskedFillMatchesSourceOverAcrossOffsetTiles(_ format: CMYKFormat) {
        var original = CMYKRaster(format: format, at: IntPoint(x: -3, y: 1))
        let size = IntSize(width: 520, height: 6)
        let area = IntRect(x: 2, y: 1, width: 516, height: 4)
        original.edit(area) { point, _ in
            let code = UInt16(point.x % 193)
            return CMYKSample(ink: [code, 53, 17, format.maximum - code], alpha: point.x.isMultiple(of: 3) ? 0 : code)
        }
        let ink = CMYKSample(ink: [2, 14, format.maximum, 57], alpha: format.maximum / 2)
        var mask = GrayBuffer(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width { mask[x, y] = UInt8(x % 256) }
        }
        let selection = Selection(mask: mask)
        for (locked, erase) in [(false, false), (true, false), (false, true)] {
            var result = original
            result.paintFill(area, sample: ink, opacity: 0.47, selection: selection, locked: locked, erase: erase)
            var matches = true
            for y in 0..<size.height {
                for x in 0..<size.width {
                    let point = IntPoint(x: x, y: y)
                    let old = original.sample(at: point)
                    let expected = area.contains(point) ? old.painted(with: ink, coverage: 0.47 * selection.coverage(x, y),
                                                                       format: format, locked: locked, erase: erase) : old
                    if result.sample(at: point) != expected { matches = false }
                }
            }
            #expect(matches)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"))
    func matchedBrushUndoAndFill() async throws {
        struct Times {
            var sequence = [Double](), undo = [Double](), block = [Double](), fill = [Double](), fillBlock = [Double]()
        }
        func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
        var results = [Bool: Times]()
        for trial in 0..<5 {
            for native in trial.isMultiple(of: 2) ? [false, true] : [true, false] {
                var times = results[native] ?? Times()
                let s = try session(.init(width: 6000, height: 4000), native: native)
                s.options.paint.brush.diameter = 1000
                let start = now()
                for location in [CGPoint(x: 900.5, y: 1100.5), CGPoint(x: 2500.5, y: 1600.5), CGPoint(x: 4100.5, y: 2000.5)] {
                    let e = ToolEvent(location: location)
                    s.activeTool.mouseDown(e, s)
                    s.activeTool.mouseUp(e, s)
                }
                let undo = now()
                s.undo()
                let returned = now()
                await s.waitForPendingToolEdits()
                let completed = now()
                #expect(s.history.currentIndex == 2)
                times.sequence.append(completed - start)
                times.undo.append(completed - undo)
                times.block.append(returned - undo)
                let f = try session(.init(width: 2048, height: 1536), native: native)
                priorStroke(f)
                await f.waitForPendingToolEdits()
                let begin = now()
                if native { f.fillInks(chosen, opacity: 0.5) }
                else { f.fillSelection(with: RGBA(r: 0.3, g: 0.4, b: 0.6), opacity: 0.5) }
                let fillReturned = now()
                await f.waitForPendingToolEdits()
                times.fill.append(now() - begin)
                times.fillBlock.append(fillReturned - begin)
                #expect(f.history.current.name == "Fill")
                results[native] = times
            }
        }
        let rgb = try #require(results[false]), native = try #require(results[true])
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        for (name, t) in [("RGB16", rgb), ("CMYK16", native)] {
            print("PARITY \(name) 3 strokes + Undo \(median(t.sequence)) ms, Undo complete \(median(t.undo)) main blocked \(median(t.block)) ms, Fill complete \(median(t.fill)) main blocked \(median(t.fillBlock)) ms")
        }
        #expect(median(native.undo) <= median(rgb.undo))
        #expect(median(native.block) <= median(rgb.block))
        #expect(median(native.fillBlock) <= median(rgb.fillBlock))
        #expect(median(native.fill) <= median(rgb.fill))
        #expect(median(native.sequence) <= median(rgb.sequence))
    }
}
