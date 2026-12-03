import AppKit
import ChromaCore
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct ContentAwareWorkflowTests {
    private static let area = IntRect(x: 18, y: 18, width: 14, height: 12)
    private static let defect = SIMD4<Float>(0.95, 0.8, 0.7, 1)
    private static let original = SIMD4<Float>(0.234567, 0.312345, 0.456789, 1)
    nonisolated private static let modes = [ColorMode.rgb, .grayscale, .lab, .bitmap]
        .flatMap { mode in mode.supportedDepths.map { (mode, $0) } }

    private func fixture(mode: ColorMode = .rgb, depth: BitDepth = .eight, selection: Bool = true,
                         transparent: Bool = false, mask: Bool = false) -> EditorSession {
        _ = NSApplication.shared
        let size = IntSize(width: 80, height: 64)
        var d = Document(size: size, pixelFormat: depth.pixelFormat, background: nil)
        d.colorMode = mode
        d.bitDepth = depth
        var layer = Layer.pixels("Texture", format: d.pixelFormat)
        let background = d.constrainColor(RGBA(r: Self.original.x, g: Self.original.y, b: Self.original.z))
        let defect = d.constrainColor(RGBA(r: Self.defect.x, g: Self.defect.y, b: Self.defect.z))
        layer.withPixels {
            if !transparent { $0.surface.fill(premultiplied: background.premultiplied, in: d.bounds) }
            $0.surface.fill(premultiplied: defect.premultiplied, in: Self.area)
        }
        if mask {
            let origin = IntPoint(x: 5, y: 7)
            var layerMask = LayerMask(size: size, fill: 70, origin: origin)
            for y in Self.area.minY..<Self.area.maxY {
                for x in Self.area.minX..<Self.area.maxX { layerMask.buffer[x - origin.x, y - origin.y] = 255 }
            }
            if depth == .sixteen { layerMask.promoteTo16Bit() }
            layerMask.touch()
            layer.mask = layerMask
        }
        d.insert(layer, above: nil)
        d.setActiveLayer(layer.id)
        if selection { d.selection = Selection(rect: Self.area, canvas: d.size) }
        let app = AppModel()
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("content-aware")), files: [])
        let s = EditorSession(document: d, name: "Content-aware", app: app)
        s.options.contentAware.color = 0
        return s
    }

    @Test(arguments: [BitDepth.eight, .sixteen])
    func fillOnOffsetMaskIsUndoableAndLeavesRasterUntouched(_ depth: BitDepth) throws {
        let s = fixture(depth: depth, mask: true)
        let original = try #require(s.document.activeLayer?.mask)
        let revision = s.document.activeLayer?.raster?.surface.storageRevision
        let selected = s.document.selection
        let p = IntPoint(x: 23, y: 23)
        #expect(original.code(atDocument: p) == .max)
        s.paintTarget = .mask
        s.fillSelectionContentAware()
        #expect(s.contentAwareProgress == "Content-Aware Fill")
        s.endPendingToolEdits()
        let edited = try #require(s.document.activeLayer?.mask)
        #expect(s.history.entries.map(\.name) == ["Open", "Content-Aware Fill"])
        #expect(edited.code(atDocument: p) == 70 * 257)
        #expect(edited.origin == original.origin)
        #expect(edited.identity == original.identity)
        #expect(s.document.activeLayer?.raster?.surface.storageRevision == revision)
        #expect(s.document.selection == selected)
        s.undo()
        #expect(s.document.activeLayer?.mask?.revision == original.revision)
        #expect(s.document.activeLayer?.mask?.code(atDocument: p) == .max)
        s.redo()
        #expect(s.document.activeLayer?.mask?.revision == edited.revision)
    }

    @Test func cancellingMaskFillKeepsTheOriginalMaskAndHistory() throws {
        let s = fixture(depth: .sixteen, mask: true)
        let original = try #require(s.document.activeLayer?.mask)
        s.paintTarget = .mask
        s.fillSelectionContentAware()
        #expect(s.contentAwareProgress == "Content-Aware Fill")
        #expect(ContentAwareTools.cancelFill(in: s))
        s.endPendingToolEdits()
        #expect(s.contentAwareProgress == nil)
        #expect(s.history.entries.count == 1)
        #expect(s.document.activeLayer?.mask?.revision == original.revision)
        #expect(s.document.activeLayer?.mask?.wordBuffer == original.wordBuffer)
    }

    @Test func fillAvailabilityTracksAnAdjustmentMaskWithoutASelection() throws {
        let s = fixture(selection: false)
        var adjustment = Layer(name: "Invert", content: .adjustment(.invert))
        adjustment.mask = LayerMask(size: s.document.size, fill: 70)
        adjustment.mask?.buffer[23, 23] = 255
        let id = adjustment.id
        #expect(s.availability.fill == nil)
        s.perform("Add adjustment") { doc in
            doc.insert(adjustment, above: doc.activeLayerID)
            doc.setActiveLayer(id)
        }
        let pixelFacts = s.menuFacts
        #expect(s.availability.fill?.contains("pixel layer") == true)
        s.paintTarget = .mask
        #expect(s.menuFacts != pixelFacts)
        #expect(s.availability.fill == nil)
        #expect(s.document.selection == nil)
        s.perform("Hide adjustment") { doc in doc.updateLayer(id) { $0.isVisible = false } }
        #expect(s.availability.fill?.contains("hidden") == true)
        s.perform("Lock adjustment") { doc in
            doc.updateLayer(id) { $0.isVisible = true; $0.locks.insert(.pixels) }
        }
        #expect(s.availability.fill?.contains("locked") == true)
        #expect(s.document.selection == nil)

        s.perform("Unlock adjustment") { doc in doc.updateLayer(id) { $0.locks.remove(.pixels) } }
        s.setSelection(Selection(rect: Self.area, canvas: s.document.size), name: "Select area")
        let original = try #require(s.document.activeLayer?.mask)
        s.fillSelection(with: .black)
        #expect(s.history.current.name == "Fill")
        #expect(s.document.activeLayer?.mask?.value(atDocument: IntPoint(x: 23, y: 23)) == 0)
        s.undo()
        #expect(s.document.activeLayer?.mask?.revision == original.revision)
        s.fillSelectionContentAware()
        s.endPendingToolEdits()
        #expect(s.history.current.name == "Content-Aware Fill")
        #expect(s.document.activeLayer?.mask?.value(atDocument: IntPoint(x: 23, y: 23)) == 70)
    }

    @Test(arguments: [false, true])
    func fillSamplesTheRequestedLayers(_ sampleAllLayers: Bool) {
        let s = fixture(depth: .thirtyTwo, transparent: true)
        s.perform("Add backdrop") { doc in
            var backdrop = Layer.pixels("Backdrop", format: doc.pixelFormat)
            backdrop.withPixels { $0.surface.fill(premultiplied: SIMD4(0, 1, 0, 1), in: doc.bounds) }
            doc.layers.insert(backdrop, at: 0)
        }
        let before = read(s, 23, 23)
        let backdropRevision = s.document.layers.first?.raster?.surface.storageRevision
        if sampleAllLayers { s.fillSelectionContentAware(sampleAllLayers: true) }
        else { s.fillSelectionContentAware() }
        s.endPendingToolEdits()
        if sampleAllLayers {
            #expect(read(s, 23, 23) == SIMD4(0, 1, 0, 1))
            #expect(s.history.current.name == "Content-Aware Fill")
        } else {
            #expect(read(s, 23, 23) == before)
            #expect(s.history.current.name == "Add backdrop")
            #expect(s.statusMessage?.contains("source texture") == true)
        }
        #expect(s.document.layers.first?.raster?.surface.storageRevision == backdropRevision)
    }

    private func read(_ s: EditorSession, _ x: Int, _ y: Int) -> SIMD4<Float>? {
        s.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: x, y: y))
    }

    private func drag(_ tool: any Tool, _ s: EditorSession, _ a: CGPoint, _ b: CGPoint) {
        tool.mouseDown(ToolEvent(location: a), s)
        tool.mouseDragged(ToolEvent(location: b), s)
        tool.mouseUp(ToolEvent(location: b), s)
    }

    @Test(arguments: modes)
    func fillWorksAtEachLegalDepthAndKeepsNativePrecision(_ mode: ColorMode, _ depth: BitDepth) throws {
        let s = fixture(mode: mode, depth: depth)
        let background = try #require(read(s, 1, 1))
        let defect = try #require(read(s, 23, 23))
        #expect(background != defect)
        let selection = s.document.selection
        s.fillSelectionContentAware()
        #expect(s.activeToolID != .remove)
        #expect(s.contentAwareProgress == "Content-Aware Fill")
        s.endPendingToolEdits()
        #expect(s.contentAwareProgress == nil)
        #expect(s.history.entries.count == 2)
        #expect(read(s, 23, 23) == background)
        #expect(s.document.selection == selection)
        if mode == .rgb, depth == .thirtyTwo {
            #expect(read(s, 23, 23)?.x == Self.original.x)
            #expect(read(s, 23, 23)?.x != Float(Float16(Self.original.x)))
        }
        s.undo()
        #expect(read(s, 23, 23) == defect)
        s.redo()
        #expect(read(s, 23, 23) == background)
    }

    @Test func removeStagesStrokesPaintsMaskAndFinishesBeforeToolSwitch() {
        let s = fixture(selection: false, mask: true)
        s.paintTarget = .mask
        s.setActiveTool(.remove)
        s.options.contentAware.removeDiameter = 22
        s.options.contentAware.removeAfterEachStroke = false
        let remove = s.activeTool
        let before = read(s, 23, 23)
        let point = CGPoint(x: 25, y: 24)
        drag(remove, s, point, point)
        #expect(remove.hasPendingState)
        #expect(remove.overlay(s).contains { if case .selectionStroke(_, _, true) = $0 { true } else { false } })
        #expect(s.history.entries.count == 1)
        #expect(remove.keyDown(.return, modifiers: [], s))
        s.setActiveTool(.brush)
        #expect(s.history.entries.count == 2)
        #expect(read(s, 23, 23) == before)
        #expect(s.document.activeLayer?.mask?.value(atDocument: IntPoint(x: 23, y: 23)) == 70)
    }

    @Test(arguments: ContentAwareOptions.PatchMode.allCases, [BitDepth.eight, .sixteen, .thirtyTwo])
    func sourcePatchUsesDonorAndPreservesSelection(_ mode: ContentAwareOptions.PatchMode, _ depth: BitDepth) {
        let s = fixture(depth: depth)
        s.setActiveTool(.patch)
        s.options.contentAware.patchMode = mode
        let tool = s.activeTool
        let before = s.document.selection
        drag(tool, s, CGPoint(x: 23, y: 23), CGPoint(x: 51, y: 23))
        s.endPendingToolEdits()
        #expect(read(s, 23, 23) == read(s, 51, 23))
        #expect(s.document.selection == before)
        #expect(s.history.entries.count == 2)
    }

    @Test func destinationPatchLassoTransfersTextureInOneStep() {
        let s = fixture(selection: false)
        s.setActiveTool(.patch)
        s.options.contentAware.patchDirection = .destination
        let tool = s.activeTool
        let p = CGPoint(x: 18, y: 18)
        tool.mouseDown(ToolEvent(location: p), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 32, y: 18)), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 32, y: 30)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 18, y: 30)), s)
        #expect(s.history.entries.count == 1)
        drag(tool, s, CGPoint(x: 23, y: 23), CGPoint(x: 51, y: 23))
        s.endPendingToolEdits()
        #expect((read(s, 51, 23)?.x ?? 0) > 0.7)
        #expect(s.history.entries.count == 2)
    }

    @Test(arguments: ContentAwareOptions.MoveMode.allCases)
    func moveAndExtendPlaceNativePixelsAndTransformInOneStep(_ mode: ContentAwareOptions.MoveMode) {
        let s = fixture(depth: .thirtyTwo)
        s.setActiveTool(.contentAwareMove)
        s.options.contentAware.moveMode = mode
        s.options.contentAware.transformOnDrop = true
        let tool = s.activeTool
        let original = read(s, 23, 23)
        drag(tool, s, CGPoint(x: 23, y: 23), CGPoint(x: 51, y: 23))
        #expect(tool.overlay(s).contains { if case .handles = $0 { true } else { false } })
        #expect(s.history.entries.count == 1)
        s.viewport.zoom = 4
        drag(tool, s, CGPoint(x: 60, y: 30), CGPoint(x: 71, y: 35))
        #expect(tool.keyDown(.return, modifiers: [], s))
        s.endPendingToolEdits()
        #expect(read(s, 51, 23) == original)
        #expect(s.document.selection?.bounds == IntRect(x: 46, y: 18, width: 25, height: 17))
        if mode == .move { #expect(read(s, 23, 23) == read(s, 1, 1)) }
        else { #expect(read(s, 23, 23) == original) }
        #expect(s.history.entries.count == 2)
    }

    @Test func transparentDonorRefusesWithoutChangingPixelsAndCMYKIsGated() throws {
        let s = fixture(transparent: true)
        let original = read(s, 23, 23)
        s.fillSelectionContentAware()
        s.endPendingToolEdits()
        #expect(s.statusMessage?.contains("source texture") == true)
        #expect(s.history.entries.count == 1)
        #expect(read(s, 23, 23) == original)
        let inks = try Document(size: IntSize(width: 40, height: 40), inkFormat: .cmyk8, profile: .generic())
        let inkSession = EditorSession(document: inks, name: "Ink", app: AppModel())
        for id in [ToolID.remove, .patch, .contentAwareMove] {
            #expect(id.unavailableReason(mode: .cmyk, depth: .eight)?.contains("CMYK") == true)
            inkSession.setActiveTool(id)
            #expect(inkSession.activeToolID != id)
            ToolFactory.make(id).mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), inkSession)
            #expect(inkSession.statusMessage?.contains("CMYK") == true)
        }
        inkSession.fillSelectionContentAware()
        #expect(inkSession.statusMessage?.contains("CMYK") == true)
        #expect(inkSession.history.entries.count == 1)
    }

    @Test func commandsSettleReleasedFillAndRejectStaleTargets() async throws {
        let s = fixture()
        s.fillSelectionContentAware()
        s.convertMode(to: .grayscale, depth: .sixteen)
        try await waitForDocumentConversion(s)
        #expect(s.history.entries.map(\.name).suffix(2) == ["Content-Aware Fill", "Convert Mode"])
        #expect(read(s, 23, 23) == read(s, 1, 1))
        let next = fixture()
        next.fillSelectionContentAware()
        next.document.selection = nil
        next.endPendingToolEdits()
        #expect(next.history.entries.count == 1)
        #expect(next.document.selection == nil)
        let deleted = fixture()
        let layer = deleted.document.activeLayerID
        deleted.fillSelectionContentAware()
        deleted.deleteSelectedLayers()
        if let layer { #expect(deleted.document.layer(layer) == nil) }
        #expect(!deleted.history.entries.contains { $0.name == "Content-Aware Fill" })
    }

    @Test func undoRedoAndEscapeCancelAWorkerBeforeItCanOverwriteHistory() {
        let s = fixture()
        let original = read(s, 23, 23)
        s.selectAll()
        s.undo()
        s.fillSelectionContentAware()
        #expect(ContentAwareTools.cancelFill(in: s))
        s.redo()
        #expect(s.history.current.name == "Select All")
        s.undo()
        s.fillSelectionContentAware()
        s.redo()
        #expect(s.history.current.name == "Select All")
        #expect(read(s, 23, 23) == original)
    }

    @Test func sampleAllLayersUsesRegionalCompositeAndWritesOnlyTheActiveLayer() {
        let s = fixture(depth: .thirtyTwo, selection: false, transparent: true)
        let active = s.document.activeLayerID
        s.perform("Add backdrop") { doc in
            let layer = Layer.pixels("Backdrop", buffer: PixelBuffer(width: doc.size.width, height: doc.size.height, fill: .black), format: .rgba32f)
            doc.layers.insert(layer, at: 0)
        }
        s.setActiveTool(.remove)
        s.options.contentAware.removeDiameter = 22
        s.options.contentAware.removeSampleAllLayers = true
        let p = CGPoint(x: 25, y: 24)
        drag(s.activeTool, s, p, p)
        s.endPendingToolEdits()
        #expect(s.document.activeLayerID == active)
        #expect(read(s, 23, 23) == SIMD4(0, 0, 0, 1))
        #expect(s.document.layers.first?.raster?.surface.storageRevision
                == s.history.entries[1].document.layers.first?.raster?.surface.storageRevision)
    }
}
