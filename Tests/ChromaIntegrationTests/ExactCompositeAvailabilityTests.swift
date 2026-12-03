import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import Testing

/// Commands that read the exact 16-bit composite say why they can't in a 16-bit Lab document, and work everywhere else.
@MainActor
@Suite(.serialized) struct ExactCompositeAvailabilityTests {
    private static let reason = "This needs a 16-bit RGB or Grayscale document."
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
        return EditorSession(document: doc, name: "Halves", app: AppModel())
    }

    private func selectPatch(_ s: EditorSession) {
        var mask = GrayBuffer(size: s.document.size)
        for y in 4..<6 { for x in 4..<6 { mask[x, y] = 255 } }
        s.setSelection(Selection(mask: mask), name: "Select")
        s.statusMessage = nil
    }

    @Test(arguments: documents) func colorSelectionsWorkOrSayWhy(_ mode: ColorMode, _ format: PixelFormat) {
        let refuses = mode == .lab && format == .rgba16u
        let s = session(mode, format)
        selectPatch(s)
        #expect(s.inkReason(.colorSelection) == (refuses ? Self.reason : nil))
        s.activeDialog = .colorRange
        #expect((s.activeDialog == nil) == refuses && s.statusMessage == (refuses ? Self.reason : nil))
        s.activeDialog = nil
        for command in [{ s.growSelection(similar: false) }, { s.growSelection(similar: true) },
                        { _ = s.selectColorRange(.black, fuzziness: 10) }] {
            selectPatch(s)
            let before = s.document.selection
            command()
            #expect((s.document.selection == before) == refuses, "\(mode) \(format)")
            #expect(s.statusMessage == (refuses ? Self.reason : nil), "\(mode) \(format)")
        }
    }

    @Test(arguments: documents) func copyMergedAndPatternsWorkOrSayWhy(_ mode: ColorMode, _ format: PixelFormat) {
        let refuses = mode == .lab && format == .rgba16u
        let s = session(mode, format)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(s.inkReason(.copyMerged) == (refuses ? Self.reason : nil))
        s.copy(merged: true, to: pasteboard)
        #expect((pasteboard.types ?? []).isEmpty == refuses, "\(mode) \(format)")
        if refuses { #expect(s.statusMessage == Self.reason) }
        // A layer with pixels defines a pattern from them. Any other layer uses the composite.
        #expect(s.availability.definePattern == nil)
        s.addAdjustmentLayer(.invert, clipToBelow: false)
        #expect(s.availability.definePattern == (refuses ? Self.reason : nil))
    }

    @Test(arguments: [ToolID.magicWand, .paintBucket, .magicEraser, .magneticLasso])
    func toolsThatSampleAllLayersSayWhy(_ id: ToolID) {
        let s = session(.lab, .rgba16u)
        s.app.toolOptions.selection.wandSampleAllLayers = true
        s.app.toolOptions.paint.fillSampleAllLayers = true
        s.app.toolOptions.paint.magicEraserSampleAllLayers = true
        s.selectTool(id)
        let steps = s.history.entries.count
        let event = ToolEvent(location: CGPoint(x: 5.5, y: 5.5), clickCount: 1)
        s.activeTool.mouseDown(event, s)
        s.activeTool.mouseUp(event, s)
        #expect(s.statusMessage == Self.reason, "\(id)")
        #expect(s.history.entries.count == steps && s.document.selection == nil)
    }
}
