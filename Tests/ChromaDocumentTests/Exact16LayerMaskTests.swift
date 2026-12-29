import AppKit
import ChromaCore
import ChromaRender
import ChromaTools
@testable import ChromaUI
import Foundation
import Testing

@MainActor @Suite(.serialized) struct Exact16LayerMaskTests {
    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba32f])
    func paintAndUndoTouchOnlyTheSelectedSample(format: PixelFormat) throws {
        let session = makeSession(format)
        let id = try #require(session.document.activeLayerID)
        session.addMask(id, .revealAll)
        if format == .rgba32f { session.document.updateLayer(id) { $0.mask?.promoteTo16Bit() } }
        let mask = try #require(session.document.activeLayer?.mask)
        let target = IntPoint(x: 4, y: 8)
        #expect(mask.is16Bit == (format != .rgba8))
        session.setSelection(Selection(rect: IntRect(origin: target, size: IntSize(width: 1, height: 1)),
                                       canvas: session.document.size), name: "Test selection")
        session.paintTarget = .mask
        session.setActiveTool(.pencil)
        session.app.foregroundColor = .black
        var pencil = BrushSettings()
        pencil.diameter = 1
        pencil.opacity = 0.37
        pencil.flow = 1
        pencil.pressureControlsOpacity = false
        pencil.pressureControlsSize = false
        session.options.paint.pencil = pencil
        let event = ToolEvent(location: target.cgPoint + CGPoint(x: 0.5, y: 0.5))
        session.activeTool.mouseDown(event, session)
        session.activeTool.mouseUp(event, session)
        session.endPendingToolEdits()
        let edited = try #require(session.document.activeLayer?.mask)
        let maximum = format != .rgba8 ? 65535.0 : 255.0
        let nearest = UInt16((maximum * 0.63).rounded())
        let expected = format != .rgba8 ? nearest : nearest * 257
        let reference = (0..<mask.size.area).map { i in i == target.y * mask.size.width + target.x ? expected : .max }
        let words = (0..<edited.size.area).map { edited.code(atDocument: IntPoint(x: $0 % edited.size.width, y: $0 / edited.size.width)) }
        #expect(words == reference)
        #expect(edited.identity == mask.identity && edited.revision != mask.revision)
        session.undo()
        #expect(session.document.activeLayer?.mask?.revision == mask.revision)
        #expect(session.document.activeLayer?.mask?.code(atDocument: target) == .max)
        session.redo()
        #expect(session.document.activeLayer?.mask?.code(atDocument: target) == expected)
    }

    @Test func displayDisableApplyAndLoadSelectionUseTheirDeclaredPrecision() throws {
        let session = makeSession(.rgba16u)
        let id = try #require(session.document.activeLayerID)
        let point = IntPoint(x: 0, y: 0)
        let rect = IntRect(origin: point, size: IntSize(width: 2, height: 1))
        let source = SIMD4<UInt16>(10321, 51113, 63217, 50483)
        session.perform("Set mask test samples") { doc in
            doc.updateLayer(id) {
                $0.withPixels { $0.editExact16(in: rect) { _, _ in source } }
                var mask = LayerMask(size: .zero)
                mask.setWordBuffer(GrayMask16(size: rect.size, data: [23, 32765]))
                $0.mask = mask
            }
        }
        let shown = try session.compositor.sample(session.document, in: rect)
        let coverage = Double(23) / 65535
        let expectedShown = Float16(Double(source.w) / 65535 * coverage)
        #expect(abs(Int(Float16(shown.pixel(0, 0).w).bitPattern) - Int(expectedShown.bitPattern)) <= 1)
        #expect(shown.pixel(0, 0).w > 0) // This coverage would be zero in the byte path.
        session.setMaskEnabled(id, false)
        let disabled = try session.compositor.sample(session.document, in: rect)
        let expectedDisabled = Float16(Double(source.w) / 65535)
        #expect(abs(Int(Float16(disabled.pixel(0, 0).w).bitPattern) - Int(expectedDisabled.bitPattern)) <= 1)
        session.undo()
        session.selectMaskPixels(id)
        #expect(session.document.selection?.mask[0, 0] == 0)
        #expect(session.document.selection?.mask[1, 0] == 127)
        session.applyMask(id)
        try #require(session.document.activeLayer?.mask == nil)
        let result = try #require(session.document.activeLayer?.raster?.exact16Pixel(at: point))
        #expect(result == SIMD4(source.x, source.y, source.z, UInt16((Double(source.w) * coverage).rounded())))
        session.undo()
        #expect(session.document.activeLayer?.mask?.wordBuffer?.data == [23, 32765])
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: point) == source)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale])
    func floatMaskMatchesCPUWithDensity(mode: ColorMode) throws {
        let size = IntSize(width: 4, height: 1)
        var layer = Layer.pixels("Masked", buffer: PixelBuffer(width: 4, height: 1, fill: .white), format: .rgba32f)
        var mask = LayerMask(size: size, origin: IntPoint(x: -1, y: 0))
        mask.setWordBuffer(GrayMask16(size: size, data: [0, 66, 32768, 8091]))
        mask.adjustments = MaskAdjustments(density: 0.75)
        layer.mask = mask
        var document = Document(size: size, pixelFormat: .rgba32f, layers: [layer])
        document.colorMode = mode
        let cpu = CPUComposite(document)
        let actual = try Compositor().samplePrecise(document, in: document.bounds).colors
        for x in 0..<4 {
            let point = IntPoint(x: x, y: 0)
            let expected = cpu.pixel(at: point).w
            #expect(abs(expected - (0.25 + 0.75 * mask.coverage(atDocument: point))) <= 1 / 65535)
            #expect(abs(actual[x].w - expected) <= 1 / 65535)
        }
    }

    @Test func floatMaskSurvivesTransformAndMergedPaste() async throws {
        _ = NSApplication.shared
        let size = IntSize(width: 32, height: 32)
        var layer = Layer.pixels("Masked", buffer: PixelBuffer(width: 32, height: 32, fill: .white), format: .rgba32f)
        var mask = LayerMask(size: size)
        mask.setWordBuffer(GrayMask16(size: size, value: 12345))
        layer.mask = mask
        let session = EditorSession(document: Document(size: size, pixelFormat: .rgba32f, layers: [layer]),
                                    name: "Mask", app: AppModel())
        session.viewport = Viewport(zoom: 8, center: CGPoint(x: 16, y: 16))
        SelectionTools.beginFreeTransform(session)
        let tool = session.activeTool
        tool.mouseDown(ToolEvent(location: CGPoint(x: 14, y: 13), modifiers: .control), session)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 14.625, y: 13.25), modifiers: .control), session)
        #expect(tool.keyDown(.return, modifiers: [], session))
        let point = IntPoint(x: 16, y: 16)
        #expect(session.history.currentIndex == 1)
        #expect(session.document.activeLayer?.mask?.code(atDocument: point) == 12345)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        session.copy(merged: true, to: board)
        await session.paste(from: board)?.value
        #expect(session.document.layers.count == 2)
        let pasted = try #require(session.document.activeLayer?.raster)
        #expect(abs(pasted.pixel(atDocument: point).w - 12345.0 / 65535) <= 1.0 / 65535)
    }

    private func makeSession(_ format: PixelFormat) -> EditorSession {
        let size = IntSize(width: 16, height: 16)
        let layer = Layer.pixels("Mask test", format: format)
        return EditorSession(document: Document(size: size, pixelFormat: format, layers: [layer]),
                             name: "Mask", app: AppModel())
    }
}
