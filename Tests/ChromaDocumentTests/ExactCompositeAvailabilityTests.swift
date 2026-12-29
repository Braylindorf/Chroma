import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import Testing

/// Composite commands use the document’s working samples in each additive mode.
@MainActor
@Suite(.serialized) struct ExactCompositeAvailabilityTests {
    nonisolated static let documents: [(ColorMode, PixelFormat)] = [
        (.rgb, .rgba8), (.rgb, .rgba16u), (.rgb, .rgba32f), (.grayscale, .rgba8), (.grayscale, .rgba16u), (.lab, .rgba8), (.lab, .rgba16u),
    ]

    private func session(_ mode: ColorMode, _ format: PixelFormat) -> EditorSession {
        let size = IntSize(width: 32, height: 32)
        var buffer = PixelBuffer(width: size.width, height: size.height, fill: .white)
        for y in 0..<32 { for x in 0..<16 { buffer.setPixel(x, y, SIMD4(0, 0, 0, 1)) } }
        var doc = Document(size: size, pixelFormat: format, layers: [.pixels("Halves", buffer: buffer, format: format)])
        doc.colorMode = mode
        if mode == .grayscale { doc.colorProfile = .genericGray() }
        doc.setActiveLayer(doc.layers[0].id)
        let defaults = TestDefaults.make(#function)
        return EditorSession(document: doc, name: "Halves", app: AppModel(swatchDefaults: defaults), viewDefaults: defaults)
    }

    private func selectPatch(_ s: EditorSession) {
        var mask = GrayBuffer(size: s.document.size)
        for y in 4..<6 { for x in 4..<6 { mask[x, y] = 255 } }
        s.setSelection(Selection(mask: mask), name: "Select")
        s.statusMessage = nil
    }

    @Test(arguments: documents) func colorSelectionsWork(_ mode: ColorMode, _ format: PixelFormat) {
        let s = session(mode, format)
        selectPatch(s)
        #expect(s.inkReason(.colorSelection) == nil)
        s.activeDialog = .colorRange
        #expect(s.activeDialog != nil && s.statusMessage == nil)
        s.activeDialog = nil
        for command in [{ s.growSelection(similar: false) }, { s.growSelection(similar: true) },
                        { _ = s.selectColorRange(.black, fuzziness: 10) }] {
            selectPatch(s)
            let before = s.document.selection
            command()
            #expect(s.document.selection != before, "\(mode) \(format)")
            #expect(s.statusMessage == nil, "\(mode) \(format)")
        }
    }

    @Test(arguments: documents) func copyMergedAndPatternsWork(_ mode: ColorMode, _ format: PixelFormat) {
        let s = session(mode, format)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(s.inkReason(.copyMerged) == nil)
        s.copy(merged: true, to: pasteboard)
        #expect(pasteboard.data(forType: .png) != nil, "\(mode) \(format)")
        // A layer with pixels defines a pattern from them. Any other layer uses the composite.
        #expect(s.availability.definePattern == nil)
        s.addAdjustmentLayer(.invert, clipToBelow: false)
        #expect(s.availability.definePattern == nil)
    }

    @Test(arguments: [ToolID.magicWand, .paintBucket, .magicEraser])
    func toolsSampleAllLayersInExactLab(_ id: ToolID) {
        let s = session(.lab, .rgba16u)
        s.app.toolOptions.selection.wandSampleAllLayers = true
        s.app.toolOptions.paint.fillSampleAllLayers = true
        s.app.toolOptions.paint.magicEraserSampleAllLayers = true
        s.foregroundColor = .white
        #expect(s.observedToolUnavailableReason(id) == nil)
        s.selectTool(id)
        let steps = s.history.entries.count
        let event = ToolEvent(location: CGPoint(x: 5.5, y: 5.5), clickCount: 1)
        s.activeTool.mouseDown(event, s)
        s.activeTool.mouseUp(event, s)
        s.endPendingToolEdits()
        #expect(s.statusMessage == nil, "\(id)")
        #expect(s.history.entries.count == steps + 1)
        if id == .magicWand {
            #expect(s.document.selection?.mask[5, 5] == 255)
            #expect(s.document.selection?.mask[24, 5] == 0)
        } else if id == .paintBucket {
            #expect(s.document.activeLayer?.raster?.exact16Pixel(at: .init(x: 5, y: 5)) == SIMD4(repeating: .max))
        } else {
            #expect(s.document.activeLayer?.raster?.exact16Pixel(at: .init(x: 5, y: 5))?.w == 0)
        }
    }
}
