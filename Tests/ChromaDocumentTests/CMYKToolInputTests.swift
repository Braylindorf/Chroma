import ChromaCore
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct CMYKToolInputTests {
    @Test(arguments: CMYKFormat.allCases)
    func zeroAlphaPaintLeavesHiddenDestinationAlone(format: CMYKFormat) throws {
        let session = EditorSession(document: Document(size: IntSize(width: 2, height: 1),
                                                        inkFormat: format, profile: try .generic()),
                                    name: "Plates", app: AppModel())
        let source = CMYKSample(ink: SIMD4(7, 0, 0, 11), alpha: 0)
        let expected = CMYKSample(ink: SIMD4(0, 0, 0, format.maximum), alpha: 0)
        let p = IntPoint(x: 1, y: 0)
        let id = try #require(session.document.activeLayerID)
        session.perform("Set up plate samples") { doc in
            let bounds = doc.bounds
            doc.updateLayer(id) { layer in
                layer.withInks { raster in
                    raster.edit(bounds) { point, _ in point == p ? expected : source }
                }
            }
        }
        session.setActiveTool(.eyedropper)
        session.options.paint.eyedropperSampleAllLayers = false
        session.options.paint.eyedropperSampleSize = 1
        session.activeTool.mouseDown(ToolEvent(location: .zero), session)
        try #require(session.document.foregroundInk == source)
        session.setActiveTool(.pencil)
        session.options.paint.pencil.diameter = 1
        let dab = ToolEvent(location: CGPoint(x: 1.5, y: 0.5))
        let before = session.history.current.id
        session.activeTool.mouseDown(dab, session)
        session.activeTool.mouseUp(dab, session)
        #expect(session.document.activeLayer?.inkRaster?.sample(at: p) == expected)
        #expect(session.history.current.id == before)
        #expect(expected.painted(with: .clear, coverage: 1, format: format, locked: false, erase: true) == expected)
        #expect(expected.painted(with: .paper(format), coverage: 0.1 / Float(format.maximum),
                                 format: format, locked: false, erase: false) == expected)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CHROMA_INK_PROBE"] == "1"))
    func largeNativeToolInputBudget() async throws {
        let profile = try CMYKProfile.generic()
        let doc = Document(size: IntSize(width: 6000, height: 4000), inkFormat: .cmyk16, profile: profile)
        let session = EditorSession(document: doc, name: "Plates", app: AppModel())
        session.setActiveTool(.brush)
        session.options.paint.brush.diameter = 1000
        session.options.paint.brush.hardness = 1
        let dab = ToolEvent(location: CGPoint(x: 3000.5, y: 2000.5))
        let start = DispatchTime.now().uptimeNanoseconds
        session.activeTool.mouseDown(dab, session)
        let brushTime = Double(DispatchTime.now().uptimeNanoseconds - start)/1e6
        print("CMYK16 1000px brush down:", brushTime, "ms")
        #expect(brushTime <= 1)
        session.activeTool.mouseUp(dab, session)

        await session.waitForPendingToolEdits()
        let donor = try #require(session.document.activeLayer)
        session.perform("Stack layers") { doc in
            doc.layers = (0..<31).map { _ in EditorSession.reidentified(donor) }
            doc.setActiveLayer(doc.layers.last?.id)
        }
        session.setActiveTool(.eyedropper)
        session.options.paint.eyedropperSampleSize = 101
        session.options.paint.eyedropperSampleAllLayers = true
        var timings = [Double]()
        for i in 0..<7 {
            let event = ToolEvent(location: CGPoint(x: dab.location.x + CGFloat(i), y: dab.location.y))
            let start = DispatchTime.now().uptimeNanoseconds
            session.activeTool.mouseDown(event, session)
            timings.append(Double(DispatchTime.now().uptimeNanoseconds - start)/1e6)
        }
        print("CMYK16 101px merged eyedropper down:", timings, "ms")
        #expect((timings.max() ?? 0) <= 1)
        await session.waitForPendingToolEdits()
    }

    @Test func deferredBrushHonorsUndoAndCommandBoundaries() async throws {
        let doc = Document(size: .init(width: 330, height: 256), inkFormat: .cmyk16, profile: try .generic())
        let s = EditorSession(document: doc, name: "Native brush", app: AppModel())
        s.setActiveTool(.brush)
        s.options.paint.brush.diameter = 90
        s.options.paint.brush.hardness = 1
        let first = ToolEvent(location: CGPoint(x: 50, y: 80)), last = ToolEvent(location: CGPoint(x: 275, y: 80))
        let p = IntPoint(x: 50, y: 80), q = IntPoint(x: 272, y: 80)
        let original = s.history.current.id
        s.activeTool.mouseDown(first, s)
        s.undo()
        #expect(s.history.current.id == original)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: p) == .clear)
        s.activeTool.mouseDown(first, s)
        s.activeTool.mouseDragged(last, s)
        s.activeTool.mouseUp(last, s)
        await s.waitForPendingToolEdits()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: p) == .black(.cmyk16))
        #expect(s.document.activeLayer?.inkRaster?.sample(at: q) == .black(.cmyk16))
        s.undo()
        #expect(s.history.current.id == original)
        #expect(s.document.activeLayer?.inkRaster?.sample(at: q) == .clear)
        s.redo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: q) == .black(.cmyk16))
    }

    @Test func clippedAreaSampleKeepsPointAndAverageSemantics() throws {
        var doc = Document(size: .init(width: 1, height: 1), inkFormat: .cmyk8, profile: try .generic())
        let layer = try #require(doc.activeLayerID)
        let hidden = CMYKSample(ink: SIMD4(0, 0, 0, 255), alpha: 0)
        let bounds = doc.bounds
        doc.updateLayer(layer) { $0.withInks { $0.fill(bounds, with: hidden) } }
        let session = EditorSession(document: doc, name: "Clipped sample", app: AppModel())
        session.setActiveTool(.eyedropper)
        session.options.paint.eyedropperSampleAllLayers = false
        session.options.paint.eyedropperSampleSize = 1
        let event = ToolEvent(location: .zero)
        session.activeTool.mouseDown(event, session)
        #expect(session.document.foregroundInk == hidden)
        session.options.paint.eyedropperSampleSize = 3
        session.activeTool.mouseDown(event, session)
        #expect(session.document.foregroundInk == .clear)
    }

    @Test func mergedAreaSamplerPublishesLatestNativeAverageBeforeNextTool() async throws {
        var doc = Document(size: .init(width: 240, height: 110), inkFormat: .cmyk16, profile: try .generic())
        let bottom = try #require(doc.activeLayerID)
        let paper = CMYKSample.paper(.cmyk16)
        let ink = CMYKSample(ink: SIMD4(219, 9011, 27, 50001), alpha: 47001)
        let area = doc.bounds
        doc.updateLayer(bottom) { $0.withInks { $0.fill(area, with: paper) } }
        var raster = CMYKRaster(format: .cmyk16)
        raster.fill(.init(x: 120, y: 0, width: 120, height: 110), with: ink)
        doc.layers.append(Layer(name: "Overprint sample", content: .inks(raster)))
        let s = EditorSession(document: doc, name: "Plate averages", app: AppModel())
        s.setActiveTool(.eyedropper)
        s.options.paint.eyedropperSampleSize = 101
        s.options.paint.eyedropperSampleAllLayers = true
        let first = ToolEvent(location: CGPoint(x: 55, y: 55))
        let last = ToolEvent(location: CGPoint(x: 179, y: 55), modifiers: .option)
        s.activeTool.mouseDown(first, s)
        s.activeTool.mouseDragged(last, s)
        s.activeTool.mouseUp(last, s)
        s.setActiveTool(.pencil)
        await s.waitForPendingToolEdits()
        // Option during the drag starts sampling for the other swatch. The first one keeps its sample.
        for (x, sampled) in [(55, s.document.foregroundInk), (179, s.document.backgroundInk)] {
            #expect(sampled == doc.mergedInks(at: IntPoint(x: x, y: 55)).quantized(to: .cmyk16))
        }
        #expect(s.document.foregroundInk != doc.foregroundInk)
    }
}
