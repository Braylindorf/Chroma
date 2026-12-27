import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import CryptoKit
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

    @Test func groupDisclosureKeepsSubmittedFillWithAnotherToolActive() throws {
        let s = fixture(mask: true)
        let group = Layer.group("Folder")
        s.modifyWithoutHistory { $0.layers.append(group) }
        s.paintTarget = .mask
        s.fillSelectionContentAware()
        try #require(s.contentAwareProgress != nil && s.activeToolID != .remove)
        s.setGroupExpanded(group.id, false)
        #expect(s.contentAwareProgress == nil && s.history.current.name == "Content-Aware Fill")
        let p = IntPoint(x: 23, y: 23)
        #expect(s.document.activeLayer?.mask?.value(atDocument: p) == 70)
        s.undo()
        #expect(s.document.activeLayer?.mask?.value(atDocument: p) == 255)
    }

    @Test(arguments: [false, true])
    func groupDisclosurePreservesStagedRemoveAfterSubmittedStroke(_ finishFirst: Bool) throws {
        let s = fixture(selection: false)
        let layer = try #require(s.document.activeLayerID)
        let group = Layer.group("Folder")
        s.modifyWithoutHistory { doc in
            doc.layers.append(group)
            doc.updateLayer(layer) { layer in
                layer.withPixels {
                    $0.surface.fill(premultiplied: Self.defect, in: IntRect(x: 52, y: 20, width: 8, height: 8))
                }
            }
        }
        s.setActiveTool(.remove)
        s.options.contentAware.removeDiameter = 22
        s.options.contentAware.removeAfterEachStroke = false
        let remove = s.activeTool
        let first = CGPoint(x: 56, y: 24)
        let second = CGPoint(x: 25, y: 24)
        let defect = read(s, 23, 23)
        let background = read(s, 1, 1)
        try #require(defect != background)
        drag(remove, s, first, first)
        try #require(remove.keyDown(.return, modifiers: [], s))
        if finishFirst { s.endPendingToolEdits() }
        drag(remove, s, second, second)
        s.setGroupExpanded(group.id, false)
        #expect(s.history.entries.map(\.name) == ["Open", "Remove"])
        #expect(read(s, 56, 24) == background)
        #expect(read(s, 23, 23) == defect)
        try #require(remove.overlay(s).count == 1)
        try #require(remove.keyDown(.return, modifiers: [], s))
        s.endPendingToolEdits()
        #expect(s.history.entries.map(\.name) == ["Open", "Remove", "Remove"])
        #expect(read(s, 23, 23) == background)
        s.undo()
        #expect(read(s, 23, 23) == defect)
        #expect(read(s, 56, 24) == background)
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
    func moveAndExtendPlaceNativePixelsAndTransformInOneStep(_ mode: ContentAwareOptions.MoveMode) throws {
        let s = fixture(depth: .thirtyTwo)
        s.setActiveTool(.contentAwareMove)
        s.options.contentAware.moveMode = mode
        s.options.contentAware.transformOnDrop = true
        let tool = s.activeTool
        let original = try #require(read(s, 23, 23))
        drag(tool, s, CGPoint(x: 23, y: 23), CGPoint(x: 51, y: 23))
        #expect(tool.overlay(s).contains { if case .handles = $0 { true } else { false } })
        #expect(s.history.entries.count == 1)
        s.viewport.zoom = 4
        drag(tool, s, CGPoint(x: 60, y: 30), CGPoint(x: 71, y: 35))
        #expect(tool.keyDown(.return, modifiers: [], s))
        s.endPendingToolEdits()
        let placed = try #require(read(s, 51, 23))
        #expect((0..<4).allSatisfy { abs(placed[$0] - original[$0]) < 1e-6 })
        #expect(s.document.selection?.bounds == IntRect(x: 46, y: 18, width: 25, height: 17))
        if mode == .move { #expect(read(s, 23, 23) == read(s, 1, 1)) }
        else { #expect(read(s, 23, 23) == original) }
        #expect(s.history.entries.count == 2)
    }

    @Test func movingInsidePendingDropMovesItsSelection() {
        let s = fixture()
        s.setActiveTool(.contentAwareMove)
        s.options.contentAware.moveMode = .extend
        s.options.contentAware.transformOnDrop = true
        let tool = s.activeTool
        drag(tool, s, CGPoint(x: 24, y: 24), CGPoint(x: 52, y: 24))
        s.viewport.zoom = 4
        s.viewport.rotation = .pi / 5
        drag(tool, s, CGPoint(x: 53, y: 24), CGPoint(x: 57, y: 35))
        #expect(tool.keyDown(.return, modifiers: [], s))
        s.endPendingToolEdits()
        #expect(s.document.selection?.bounds == IntRect(x: 50, y: 29, width: 14, height: 12))
        #expect(s.history.entries.count == 2)
    }

    @Test(arguments: modes)
    func plainMovePreservesNativeBytes(_ mode: ColorMode, _ depth: BitDepth) throws {
        for transformOnDrop in [false, true] {
            let s = fixture(mode: mode, depth: depth)
            let area = Self.area
            s.perform("Pattern") { doc in
                guard let id = doc.activeLayerID else { return }
                let colors = (0..<area.area).map { index in
                    doc.constrainColor(RGBA(r: Float(index % 7) / 7, g: Float(index % 11) / 11,
                                            b: Float(index % 13) / 13, a: Float(index % 9 + 1) / 9))
                        .premultiplied
                }
                doc.updateLayer(id) { layer in
                    layer.withPixels { raster in
                        let format = raster.surface.format
                        _ = raster.surface.editTileBytes(at: TileCoord(x: 0, y: 0)) { bytes in
                            for y in area.minY..<area.maxY {
                                for x in area.minX..<area.maxX {
                                    PixelConversion.write(colors[(y - area.y) * area.width + x - area.x],
                                                          to: bytes, at: y * Tile.size + x, format: format)
                                }
                            }
                            return true
                        }
                    }
                }
                var coverage = GrayBuffer(size: doc.size)
                for y in area.minY..<area.maxY {
                    for x in area.minX..<area.maxX { coverage[x, y] = UInt8(40 + (17 * x + 7 * y) % 216) }
                }
                doc.selection = Selection(mask: coverage)
            }
            s.setActiveTool(.contentAwareMove)
            s.options.contentAware.transformOnDrop = transformOnDrop
            drag(s.activeTool, s, CGPoint(x: 24, y: 24), CGPoint(x: 52, y: 24))
            if transformOnDrop { #expect(s.activeTool.keyDown(.return, modifiers: [], s)) }
            s.endPendingToolEdits()
            #expect(s.history.entries.count == 3)
            let tiles = try #require(s.document.activeLayer?.raster?.surface.tiles)
            #expect(tiles.count == 1)
            let tile = try #require(tiles[TileCoord(x: 0, y: 0)])
            let hash = tile.withUnsafeBytes { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
            // SHA-256 of the sole native tile after the same move on batch-3a (ef2d6d2).
            let baseline = Self.plainMoveHashes[mode]?[depth]
            #expect(hash == baseline)
        }
    }

    private static let plainMoveHashes: [ColorMode: [BitDepth: String]] = [
        .rgb: [
            .eight: "69b7714d073b825fdc2a35e0b5d702be66809417669d18a96e2f96a18ae74745",
            .sixteen: "79732438d06bbf548e8942dd0d29b61ab95aa1829600546a324ced25e902a2e3",
            .thirtyTwo: "5b4306bc4bb8ab135f352caf2ad6c4019bdf9b65dfb1813060289676a186bfa0",
        ],
        .grayscale: [
            .eight: "0aefe80e50d3251971e732d084f5c56cb181b564c9437dc91c2ba07d57207a56",
            .sixteen: "8829418374c69e547b1a92675c07b1e77d63c8596f7a4ef5636e0fc4f06a4f5a",
            .thirtyTwo: "3955fc63340e72301c25802d8e6a5e4341f6972f7db26446caa5ab2911e4c4d5",
        ],
        .lab: [
            .eight: "69b7714d073b825fdc2a35e0b5d702be66809417669d18a96e2f96a18ae74745",
            .sixteen: "79732438d06bbf548e8942dd0d29b61ab95aa1829600546a324ced25e902a2e3",
        ],
        .bitmap: [
            .one: "0f2553833d31fb29f410181d4594d0c62b4716f9ab9d806bf7658f0866ceb2d2",
        ],
    ]

    private func dropHandles(_ tool: any Tool, _ s: EditorSession) throws -> [CGPoint] {
        let handles = tool.overlay(s).compactMap { item -> [CGPoint]? in
            if case .handles(let points) = item { return points }
            return nil
        }.first
        let points = try #require(handles)
        try #require(points.count == 9)
        return points
    }

    private func transformGesture(_ tool: any Tool, _ s: EditorSession, from start: CGPoint, to end: CGPoint,
                                  modifiers: ToolModifiers = []) {
        func event(_ p: CGPoint) -> ToolEvent {
            let size = CGSize(width: 480, height: 360)
            let view = s.viewport.documentToView(p, viewSize: size)
            return ToolEvent(location: s.viewport.viewToDocument(view, viewSize: size),
                             viewLocation: view, modifiers: modifiers)
        }
        tool.mouseDown(event(start), s)
        tool.mouseDragged(event(end), s)
        tool.mouseUp(event(end), s)
    }

    @Test(arguments: 0..<8) func allDropHandlesScaleTheirAxes(_ index: Int) throws {
        let s = fixture()
        s.setActiveTool(.contentAwareMove)
        s.options.contentAware.transformOnDrop = true
        let tool = s.activeTool
        drag(tool, s, CGPoint(x: 24, y: 24), CGPoint(x: 52, y: 24))
        s.viewport.zoom = 4
        s.viewport.rotation = .pi / 2
        let handles = try dropHandles(tool, s)
        let start = handles[index]
        let offset = CGPoint(x: index == 3 || index == 7 ? 0 : 1.5, y: index == 3 || index == 7 ? 1.5 : 0)
        let grab = CGPoint(x: start.x + offset.x, y: start.y + offset.y)
        let end = CGPoint(x: grab.x + 5, y: grab.y + 4)
        let cursor = tool.cursor(at: grab, s)
        if index == 3 || index == 7 { #expect(cursor == .resizeVertical) }
        else if index == 1 || index == 5 { #expect(cursor == .resizeHorizontal) }
        else { #expect(cursor == .resizeDownRight || cursor == .resizeUpRight) }
        transformGesture(tool, s, from: grab, to: end)
        let resized = try dropHandles(tool, s)
        let dx: CGFloat = index == 1 || index == 5 ? 0 : 5
        let dy: CGFloat = index == 3 || index == 7 ? 0 : 4
        #expect(hypot(resized[index].x - start.x - dx, resized[index].y - start.y - dy) < 1e-8)
        let opposite = (index + 4) % 8
        #expect(hypot(resized[opposite].x - handles[opposite].x, resized[opposite].y - handles[opposite].y) < 1e-8)
        #expect(s.contentAwareProgress == nil)
        #expect(s.history.entries.count == 1)
    }

    @Test(arguments: [false, true]) func dropModifiersAndRotationSettleBeforeCommands(_ switchTool: Bool) throws {
        let s = fixture(depth: .thirtyTwo)
        s.setActiveTool(.contentAwareMove)
        s.options.contentAware.moveMode = .extend
        s.options.contentAware.transformOnDrop = true
        let tool = s.activeTool
        let before = s.document.selection
        drag(tool, s, CGPoint(x: 24, y: 24), CGPoint(x: 52, y: 24))
        s.viewport.zoom = 4
        s.viewport.rotation = .pi / 5
        let handles = try dropHandles(tool, s)
        tool.mouseDown(ToolEvent(location: handles[3]), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 64, y: 24)), s)
        let oneSided = try dropHandles(tool, s)
        #expect(abs(oneSided[0].x - 46) < 1e-8)
        tool.modifiersChanged(.option, s)
        let centered = try dropHandles(tool, s)
        #expect(abs(centered[0].x - 42) < 1e-8)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 64, y: 24), modifiers: .option), s)
        let wider = try dropHandles(tool, s)
        #expect(abs(wider[0].x - 42) < 1e-8)
        #expect(abs(wider[4].x - 64) < 1e-8)
        transformGesture(tool, s, from: wider[4], to: CGPoint(x: 75, y: 33), modifiers: .shift)
        let larger = try dropHandles(tool, s)
        #expect(hypot(larger[4].x - 75, larger[4].y - 36) < 1e-8)
        let center = CGPoint(x: 54.5, y: 29)
        #expect(tool.cursor(at: CGPoint(x: 58, y: 27), s) == .hand)
        transformGesture(tool, s, from: CGPoint(x: 58, y: 27), to: CGPoint(x: 54, y: 29))
        let moved = try dropHandles(tool, s)
        let start = switchTool ? CGPoint(x: moved[8].x, y: moved[8].y - 3) : moved[8]
        #expect(tool.cursor(at: start, s) == .rotate)
        let angle = Double.pi * 28 / 180
        let radius = start.y - center.y
        let end = CGPoint(x: center.x - radius * sin(angle), y: center.y + radius * cos(angle))
        transformGesture(tool, s, from: start, to: end, modifiers: .shift)
        let rotated = try dropHandles(tool, s)
        #expect(abs(atan2(rotated[2].y - rotated[0].y, rotated[2].x - rotated[0].x) - .pi / 6) < 1e-8)

        if switchTool {
            s.setActiveTool(.brush)
            #expect(s.activeToolID == .brush)
        } else {
            s.perform("Rename layer") { doc in
                guard let id = doc.activeLayerID else { return }
                doc.updateLayer(id) { $0.name = "Renamed" }
            }
            #expect(s.history.current.name == "Rename layer")
            s.undo()
        }
        #expect(s.history.current.name == "Content-Aware Move")
        let applied = s.document.selection
        #expect(applied?.mask[54, 29] == 255)
        #expect(applied?.mask[24, 24] == 0)
        let placed = try #require(read(s, 54, 29))
        let source = try #require(read(s, 24, 24))
        #expect((0..<4).allSatisfy { abs(placed[$0] - source[$0]) < 1e-6 })
        s.undo()
        #expect(s.document.selection == before)
        #expect(read(s, 54, 29) != placed)
        s.redo()
        #expect(s.document.selection == applied)
        #expect(read(s, 54, 29) == placed)
    }

    @Test func dropRefusesInvalidGeometryAndCanStillBeAdjusted() throws {
        let s = fixture()
        s.setActiveTool(.contentAwareMove)
        s.options.contentAware.transformOnDrop = true
        let tool = s.activeTool
        drag(tool, s, CGPoint(x: 24, y: 24), CGPoint(x: 52, y: 24))
        s.viewport.zoom = 6
        transformGesture(tool, s, from: CGPoint(x: 53, y: 24), to: CGPoint(x: 153, y: 24))
        #expect(tool.keyDown(.return, modifiers: [], s))
        #expect(s.statusMessage?.contains("inside the canvas") == true)
        #expect(tool.hasPendingState)
        transformGesture(tool, s, from: CGPoint(x: 153, y: 24), to: CGPoint(x: 53, y: 24))

        let start = try dropHandles(tool, s)[3]
        transformGesture(tool, s, from: start, to: CGPoint(x: 5000, y: 24))
        #expect(tool.keyDown(.return, modifiers: [], s))
        #expect(s.statusMessage?.contains("too large") == true)
        #expect(tool.hasPendingState)
        transformGesture(tool, s, from: CGPoint(x: 5000, y: 24), to: CGPoint(x: 46.5, y: 24))
        #expect(tool.keyDown(.return, modifiers: [], s))
        #expect(s.statusMessage?.contains("at least one pixel") == true)
        #expect(tool.hasPendingState)
        #expect(s.history.entries.count == 1)
        #expect(tool.keyDown(.escape, modifiers: [], s))
        #expect(!tool.hasPendingState)

        drag(tool, s, CGPoint(x: 24, y: 24), CGPoint(x: 52, y: 24))
        let box = try dropHandles(tool, s)
        transformGesture(tool, s, from: box[4], to: box[0])
        #expect(tool.keyDown(.return, modifiers: [], s))
        #expect(tool.hasPendingState)
        let collapsed = try dropHandles(tool, s)
        transformGesture(tool, s, from: collapsed[4], to: box[4])
        #expect(tool.keyDown(.return, modifiers: [], s))
        s.endPendingToolEdits()
        #expect(s.document.selection?.bounds == IntRect(x: 46, y: 18, width: 14, height: 12))
        #expect(s.history.entries.count == 2)
    }

    @Test func crossingAHandleFlipsAndReturningATranslationToItsSourceIsANoop() throws {
        let s = fixture()
        s.setActiveTool(.contentAwareMove)
        s.options.contentAware.moveMode = .extend
        s.options.contentAware.transformOnDrop = true
        let tool = s.activeTool
        drag(tool, s, CGPoint(x: 24, y: 24), CGPoint(x: 52, y: 24))
        s.viewport.zoom = 4
        transformGesture(tool, s, from: CGPoint(x: 53, y: 24), to: CGPoint(x: 25, y: 24))
        #expect(tool.keyDown(.return, modifiers: [], s))
        #expect(!tool.hasPendingState)
        #expect(s.history.entries.count == 1)
        drag(tool, s, CGPoint(x: 24, y: 24), CGPoint(x: 52, y: 24))
        let right = try dropHandles(tool, s)[3]
        transformGesture(tool, s, from: right, to: CGPoint(x: 32, y: 24))
        let reflected = try dropHandles(tool, s)
        #expect(abs(reflected[2].x - 32) < 1e-8)
        #expect(abs(reflected[0].x - 46) < 1e-8)
        #expect(tool.keyDown(.return, modifiers: [], s))
        s.endPendingToolEdits()
        #expect(s.document.selection?.bounds == IntRect(x: 32, y: 18, width: 14, height: 12))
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
