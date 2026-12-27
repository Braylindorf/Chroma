import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
import SwiftUI
import Testing
@testable import ChromaUI

@MainActor @Suite(.serialized) struct CMYKFillAndSampleTests {
    private func make(_ format: CMYKFormat, _ samples: [CMYKSample]) throws -> EditorSession {
        var doc = Document(size: .init(width: samples.count, height: 1), inkFormat: format, profile: try .generic())
        let bounds = doc.bounds
        let id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.withInks { $0.edit(bounds) { p, _ in samples[p.x] } } }
        return session(doc)
    }

    private func session(_ doc: ChromaCore.Document) -> EditorSession {
        let defaults = TestDefaults.make("cmyk-fill-and-sample")
        let app = AppModel(swatchDefaults: defaults)
        app.preferences = GeneralPreferences(defaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: doc, name: "Native fill and sample", app: app)
    }

    private func event(_ x: Int, _ modifiers: ToolModifiers = []) -> ToolEvent {
        ToolEvent(location: CGPoint(x: Double(x) + 0.5, y: 0.5), modifiers: modifiers)
    }

    private func fill(_ session: EditorSession, from x: Int = 0) {
        session.setActiveTool(.paintBucket)
        guard let format = session.document.inkFormat else { Issue.record("Expected a native ink document"); return }
        var click = event(x)
        click.input = CanvasGestureInput(tool: .paintBucket, format: format, context: session)
        session.activeTool.mouseDown(click, session)
        session.activeTool.mouseUp(click, session)
        session.endPendingToolEdits()
    }

    private func samples(_ session: EditorSession) -> [CMYKSample] {
        guard let raster = session.document.activeLayer?.inkRaster else { return [] }
        return (0..<session.document.size.width).map { raster.sample(at: IntPoint(x: $0, y: 0)) }
    }

    @Test(arguments: CMYKFormat.allCases, [true, false])
    func toleranceAndConnectivity(format: CMYKFormat, contiguous: Bool) throws {
        let step = format.maximum / 255
        let paper = CMYKSample.paper(format), black = CMYKSample.black(format)
        let edge = CMYKSample(ink: SIMD4(8 * step, 0, 0, 0), alpha: format.maximum)
        let outside = CMYKSample(ink: SIMD4(8 * step + 1, 0, 0, 0), alpha: format.maximum)
        let s = try make(format, [paper, edge, outside, paper])
        s.options.paint.fillTolerance = 8
        s.options.paint.fillContiguous = contiguous
        fill(s)
        #expect(samples(s) == [black, black, outside, contiguous ? paper : black])
    }

    @Test(arguments: CMYKFormat.allCases, [true, false])
    func antialiasAtClippedEdge(format: CMYKFormat, contiguous: Bool) throws {
        let step = format.maximum / 255
        let paper = CMYKSample.paper(format), black = CMYKSample.black(format)
        let edge = CMYKSample(ink: SIMD4(step, 0, 0, 0), alpha: format.maximum)
        let s = try make(format, [paper, edge, edge, paper])
        s.options.paint.fillAntiAlias = true
        s.options.paint.fillContiguous = contiguous
        fill(s)
        let feathered = CMYKSample(ink: SIMD4(UInt16((Float(step) * 65 / 255).rounded()), 0, 0, 190 * step),
                                   alpha: format.maximum)
        #expect(samples(s) == [black, feathered, contiguous ? edge : feathered, contiguous ? paper : black])
    }

    @Test(arguments: CMYKFormat.allCases)
    func exactTransparencyAndSoftSelection(format: CMYKFormat) throws {
        let hidden = CMYKSample(ink: SIMD4(11, 5, 0, 37), alpha: 0)
        let partial = CMYKSample(ink: .zero, alpha: format.maximum / 2)
        let distinct = CMYKSample(ink: SIMD4(1, 0, 0, 0), alpha: partial.alpha)
        let s = try make(format, [.clear, hidden, partial, distinct, partial])
        var selection = GrayBuffer(size: s.document.size, value: 255)
        selection[1, 0] = 128
        selection[4, 0] = 0
        s.setSelection(Selection(mask: selection), name: "Soft selection")
        fill(s)
        let soft = CMYKSample(ink: CMYKSample.black(format).ink, alpha: 128 * (format.maximum / 255))
        #expect(samples(s) == [.black(format), soft, partial, distinct, partial])
        fill(s, from: 2)
        #expect(samples(s) == [.black(format), soft, .black(format), distinct, partial])
    }

    @Test(arguments: CMYKFormat.allCases)
    func associatedToleranceAtPartialCoverage(format: CMYKFormat) throws {
        let coverage = format.maximum / 255 * 51
        let a = CMYKSample(ink: .zero, alpha: coverage)
        let b = CMYKSample(ink: SIMD4(format.maximum, 0, 0, 0), alpha: coverage)
        let s = try make(format, [a, b])
        s.options.paint.fillTolerance = 51
        fill(s)
        #expect(samples(s) == [.black(format), .black(format)])
    }

    @Test func associatedWordDistanceKeepsTheOutsideOfTheToleranceBoundary() throws {
        // 38,749 × 27,818 exceeds 64 × (65,535² / 255) by two associated codes.
        let inside = CMYKSample(ink: SIMD4(27817, 0, 0, 0), alpha: 38749)
        let outside = CMYKSample(ink: SIMD4(27818, 0, 0, 0), alpha: 38749)
        let seed = CMYKSample(ink: .zero, alpha: 38749)
        let s = try make(.cmyk16, [seed, inside, outside])
        s.options.paint.fillTolerance = 64
        fill(s)
        #expect(samples(s) == [.black(.cmyk16), .black(.cmyk16), outside])
    }

    @Test(arguments: CMYKFormat.allCases)
    func mergedSourceAndLockedDestination(format: CMYKFormat) throws {
        let paper = CMYKSample.paper(format)
        let s = try make(format, [.clear, .clear, .clear])
        var bottom = CMYKRaster(format: format)
        bottom.fill(.init(x: 1, y: 0, width: 1, height: 1), with: paper)
        let donor = Layer(name: "Paper", content: .inks(bottom))
        s.perform("Add paper below") { $0.layers.insert(donor, at: 0) }
        s.options.paint.fillSampleAllLayers = true
        fill(s)
        #expect(samples(s) == [.black(format), .clear, .clear])
        #expect(s.document.layer(donor.id)?.inkRaster?.sample(at: IntPoint(x: 1, y: 0)) == paper)
        s.undo()
        let id = try #require(s.document.activeLayerID)
        let middle = IntPoint(x: 1, y: 0)
        let translucent = CMYKSample(ink: .zero, alpha: format.maximum / 2)
        s.perform("Lock alpha") {
            $0.updateLayer(id) {
                $0.locks.insert(.transparency)
                $0.withInks { $0.edit(IntRect(origin: middle, size: .init(width: 1, height: 1))) { _, _ in translucent } }
            }
        }
        s.options.paint.fillTolerance = 255
        fill(s)
        #expect(samples(s) == [.clear, CMYKSample(ink: CMYKSample.black(format).ink, alpha: translucent.alpha), .clear])
        let before = s.history.current.id
        fill(s)
        #expect(s.history.current.id == before)
    }

    #if DEBUG
    /// Holding Option samples with the Eyedropper while the Brush stays the active tool.
    @Test func escapeOnTheCanvasTakesBackASampleMadeWithOption() async throws {
        let size = IntSize(width: 40, height: 30), red = CMYKSample(ink: SIMD4(1, 111, 90, 0), alpha: 255)
        var doc = ChromaCore.Document(size: size, inkFormat: .cmyk8, profile: try .generic())
        doc.updateLayer(try #require(doc.activeLayerID)) { $0.withInks { $0.fill(IntRect(size: size), with: red) } }
        let view = try CanvasBesidePanel(doc)
        defer { view.close() }
        let s = view.session
        s.setActiveTool(.brush)
        let before = s.document.foregroundInk
        view.send(.leftMouseDown, at: CGPoint(x: 10.5, y: 10.5), .option)
        #expect(s.document.foregroundInk == red)
        // An offscreen window is never key.
        let ignored = CanvasNSView.selfTestIgnoresKeyWindow
        CanvasNSView.selfTestIgnoresKeyWindow = true
        view.pressEscape()
        CanvasNSView.selfTestIgnoresKeyWindow = ignored
        view.send(.leftMouseUp, at: CGPoint(x: 20.5, y: 10.5), .option)
        s.endPendingToolEdits()
        #expect(s.document.foregroundInk == before && s.activeToolID == .brush)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 10, y: 10)) == red)
    }
    #endif

    /// Clear and paper hold the same zero ink, so only coverage tells them apart.
    @Test(arguments: CMYKFormat.allCases, [false, true])
    func toleranceComparesCoverage(format: CMYKFormat, merged: Bool) throws {
        let s = try make(format, [.clear, .paper(format)])
        s.options.paint.fillTolerance = 40
        s.options.paint.fillSampleAllLayers = merged
        fill(s)
        #expect(samples(s) == [.black(format), .paper(format)])
    }

    /// Rows are composited a few at a time and dropped again.
    @Test(arguments: CMYKFormat.allCases, [false, true])
    func aTallMergedFillMatchesEachRow(format: CMYKFormat, contiguous: Bool) throws {
        let size = IntSize(width: 3, height: 90)
        // A wall with a gap in every tenth row, and a closed one further down.
        func wall(_ x: Int, _ y: Int) -> Bool { y % 10 == 9 && x != (y / 10) % 3 || y == 69 }
        var doc = ChromaCore.Document(size: size, inkFormat: format, profile: try .generic())
        let bottom = try #require(doc.activeLayerID)
        doc.updateLayer(bottom) { $0.withInks { $0.edit(IntRect(size: size)) { p, _ in wall(p.x, p.y) ? .black(format) : .paper(format) } } }
        let top = Layer(name: "Paint", content: .inks(CMYKRaster(format: format)))
        doc.layers.append(top)
        doc.setActiveLayer(top.id)
        let s = session(doc)
        s.options.paint.fillSampleAllLayers = true
        s.options.paint.fillContiguous = contiguous
        fill(s)
        let painted = try #require(s.document.layer(top.id)?.inkRaster)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let expected: CMYKSample = !wall(x, y) && (y < 69 || !contiguous) ? .black(format) : .clear
                #expect(painted.sample(at: IntPoint(x: x, y: y)) == expected, "\(x), \(y)")
            }
        }
    }

    /// A tile the fill covers from edge to edge still keeps what the fill left out.
    @Test(arguments: CMYKFormat.allCases)
    func aMergedFillOfAWholeTileLeavesTheBoundary(format: CMYKFormat) throws {
        let size = IntSize(width: 256, height: 256), hole = IntRect(x: 90, y: 100, width: 5, height: 7)
        var doc = ChromaCore.Document(size: size, inkFormat: format, profile: try .generic())
        doc.updateLayer(try #require(doc.activeLayerID)) { $0.withInks { $0.fill(hole, with: .paper(format)) } }
        let top = Layer(name: "Paint", content: .inks(CMYKRaster(format: format)))
        doc.layers.append(top)
        doc.setActiveLayer(top.id)
        let s = session(doc)
        s.options.paint.fillSampleAllLayers = true
        fill(s)
        let painted = try #require(s.document.layer(top.id)?.inkRaster)
        for p in [IntPoint.zero, IntPoint(x: 89, y: 100), IntPoint(x: 255, y: 255)] { #expect(painted.sample(at: p) == .black(format)) }
        for p in [hole.origin, IntPoint(x: 94, y: 106)] { #expect(painted.sample(at: p) == .clear) }
    }

    /// Choosing a swatch by hand during a drag wins over the rest of the drag.
    @Test(arguments: [1, 3]) func aSwatchChosenDuringADragStays(sampleSize: Int) throws {
        let paper = CMYKSample.paper(.cmyk8), red = CMYKSample(ink: SIMD4(1, 111, 90, 0), alpha: 255)
        let s = try make(.cmyk8, [paper, paper, paper, paper])
        s.options.paint.eyedropperSampleSize = sampleSize
        s.setActiveTool(.eyedropper)
        let picker = s.activeTool
        picker.mouseDown(event(0), s)
        s.replacePaintInk(red, background: false)
        picker.mouseDragged(event(2), s)
        picker.mouseUp(event(2), s)
        s.endPendingToolEdits()
        #expect(s.document.foregroundInk == red && !picker.hasPendingState)
    }

    @Test(arguments: CMYKFormat.allCases)
    func lockedAndHiddenLayersAreNotFilled(format: CMYKFormat) throws {
        for lock in [true, false] {
            let s = try make(format, [.clear])
            let id = try #require(s.document.activeLayerID)
            if lock { s.setLocks(id, [.pixels]) } else { s.setVisibility(id, false) }
            let before = s.history.current.id
            fill(s)
            #expect(s.statusMessage == "Choose a visible, unlocked CMYK pixel layer.")
            #expect(samples(s) == [.clear] && s.history.current.id == before)
        }
    }

    /// Outside a mask smaller than the layer, the sampler reads the mask's default.
    @Test(arguments: CMYKFormat.allCases)
    func maskSamplesAverageTheDefaultBeyondTheMask(format: CMYKFormat) throws {
        let s = try make(format, [.clear, .clear, .clear])
        let id = try #require(s.document.activeLayerID)
        var mask = LayerMask(size: IntSize(width: 1, height: 1), fill: 0)
        mask.defaultValue = 255
        let small = mask
        s.perform("Add mask") { $0.updateLayer(id) { $0.mask = small } }
        s.paintTarget = .mask
        s.setActiveTool(.eyedropper)
        s.options.paint.eyedropperSampleSize = 3
        s.activeTool.mouseDown(event(1), s)
        s.activeTool.mouseUp(event(1), s)
        #expect(abs(s.foregroundColor.r - 2 / 3) < 1e-5 && s.foregroundColor.r == s.foregroundColor.b)
    }

    @Test(arguments: CMYKFormat.allCases)
    func maskSampleAndFillRoundTrip(format: CMYKFormat) throws {
        let paper = CMYKSample.paper(format)
        let s = try make(format, [paper, paper, paper])
        let id = try #require(s.document.activeLayerID)
        var mask = LayerMask(size: s.document.size)
        mask.buffer[0, 0] = 77
        if format == .cmyk16 {
            mask.setWordBuffer(GrayMask16(size: s.document.size, data: [19849, 65535, 65535]))
        }
        let expected = mask.code(atDocument: .zero)
        let setupMask = mask
        s.perform("Add mask") { $0.updateLayer(id) { $0.mask = setupMask } }
        s.paintTarget = .mask
        s.setActiveTool(.eyedropper)
        s.options.paint.eyedropperSampleAllLayers = true
        s.activeTool.mouseDown(event(0), s)
        s.activeTool.mouseUp(event(0), s)
        fill(s, from: 1)
        #expect(s.document.layer(id)?.mask?.code(atDocument: event(1).pixel) == expected)
        #expect(samples(s) == [paper, paper, paper])
        #expect(s.document.foregroundInk == .black(format))
        s.undo()
        #expect(s.document.layer(id)?.mask?.code(atDocument: event(1).pixel) == 65535)
        s.redo()
        #expect(s.document.layer(id)?.mask?.code(atDocument: event(1).pixel) == expected)
    }

    @Test(arguments: CMYKFormat.allCases)
    func pendingSampleColorsTheFill(format: CMYKFormat) throws {
        let red = CMYKSample(ink: SIMD4(1, 111, 90, 0), alpha: format.maximum)
        let s = try make(format, [red, red, .clear, .clear])
        s.setActiveTool(.paintBucket)
        s.options.paint.eyedropperSampleSize = 3
        s.options.paint.eyedropperSampleAllLayers = false
        s.options.paint.fillTolerance = 1
        let picker = s.tool(for: .eyedropper)
        picker.mouseDown(event(0), s)
        picker.mouseUp(event(0), s)
        #expect(picker.hasPendingState)
        fill(s, from: 2)
        #expect(samples(s) == [red, red, red, red])
        #expect(s.document.foregroundInk == red)
    }

    @Test(arguments: CMYKFormat.allCases)
    func escapeRestoresBothSwatchesAndRemovesRing(format: CMYKFormat) throws {
        let paper = CMYKSample.paper(format)
        let red = CMYKSample(ink: SIMD4(1, 111, 90, 0), alpha: format.maximum)
        let s = try make(format, [paper, red, red])
        s.setActiveTool(.eyedropper)
        let picker = s.activeTool
        picker.mouseDown(event(0), s)
        picker.mouseDragged(event(1, .option), s)
        #expect(s.document.foregroundInk == paper)
        #expect(s.document.backgroundInk == red)
        #expect(picker.overlay(s).contains { item in
            if case .brushOutline(let center, let diameter) = item { return center == event(1).location && diameter == 1 }
            return false
        })
        #expect(picker.keyDown(.escape, modifiers: [], s))
        picker.mouseUp(event(2), s)
        #expect(s.document.foregroundInk == .black(format))
        #expect(s.document.backgroundInk == paper)
        #expect(picker.overlay(s).isEmpty)

        s.options.paint.eyedropperSampleSize = 3
        picker.mouseDown(event(0), s)
        #expect(picker.hasPendingState)
        #expect(picker.overlay(s).contains { item in
            if case .brushOutline(_, let diameter) = item { return diameter == 3 }
            return false
        })
        #expect(picker.keyDown(.escape, modifiers: [], s))
        s.endPendingToolEdits()
        #expect(!picker.hasPendingState)
        #expect(s.document.foregroundInk == .black(format))
        #expect(picker.overlay(s).isEmpty)

        picker.mouseDown(event(2), s)
        picker.mouseUp(event(2), s)
        #expect(picker.overlay(s).isEmpty)
        picker.mouseDown(event(0), s)
        #expect(picker.keyDown(.escape, modifiers: [], s))
        s.endPendingToolEdits()
        #expect(s.document.foregroundInk == red)
    }

    @Test(arguments: CMYKFormat.allCases)
    func aBlendModeChosenElsewhereDoesNotStandInTheWay(format: CMYKFormat) throws {
        let paper = CMYKSample.paper(format)
        let s = try make(format, [paper])
        s.options.paint.fillBlendMode = .screen
        fill(s)
        #expect(samples(s) == [.black(format)])
        #expect(s.options.paint.fillBlendMode == .screen, "kept for other documents")
    }

    @Test(arguments: CMYKFormat.allCases, [ColorScheme.light, .dark])
    func optionsBarKeepsNativeMatchingControlsEnabled(format: CMYKFormat, scheme: ColorScheme) throws {
        _ = NSApplication.shared
        let s = try make(format, [.clear])
        s.setActiveTool(.paintBucket)
        s.options.paint.fillBlendMode = .screen
        let panel = HostedPanel(OptionsBar().environment(s).environment(s.app).environment(\.colorScheme, scheme),
                                size: CGSize(width: 1200, height: 40))
        defer { panel.close() }
        for label in ["Tolerance", "Anti-alias", "Contiguous", "All Layers"] {
            #expect(panel.elements.contains { $0.label == label && $0.isEnabled && !$0.help.isEmpty }, "\(label) is enabled")
        }
        let mode = try #require(panel.elements.first { $0.label == "Mode" && !$0.help.isEmpty })
        #expect(!mode.isEnabled)
        #expect(mode.help == "Paint Bucket supports only Normal blend mode on CMYK plates.")
        #expect(mode.value == "Normal")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_CMYK_FILL_PROBE"] == "1"), arguments: CMYKFormat.allCases)
    func wideMergedFillPublishesOffTheInputPath(format: CMYKFormat) async throws {
        var doc = Document(size: .init(width: 6000, height: 4000), inkFormat: format, profile: try .generic())
        let bottomID = try #require(doc.activeLayerID)
        let marker = IntPoint(x: 100, y: 100)
        doc.updateLayer(bottomID) {
            $0.withInks { $0.fill(IntRect(x: marker.x, y: marker.y, width: 1, height: 1), with: .paper(format)) }
        }
        let target = Layer(name: "Paint target", content: .inks(CMYKRaster(format: format)))
        doc.layers.append(target)
        doc.setActiveLayer(target.id)
        let s = session(doc)
        s.setActiveTool(.paintBucket)
        s.options.paint.fillSampleAllLayers = true
        let tool = s.activeTool
        tool.mouseDown(event(0), s)
        #expect(tool.hasPendingState)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: .zero) == .clear)
        #expect(await eventually(within: 90) { !tool.hasPendingState })
        #expect(s.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 5999, y: 3999)) == .black(format))
        #expect(s.document.activeLayer?.inkRaster?.sample(at: marker) == .clear)
    }

}
