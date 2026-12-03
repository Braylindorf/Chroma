import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for Artboards (create, adopt, move, resize, Move-tool moves, export,
/// commands, locks, CMYK gates, mode constraints, geometry ops, interleavings) and 32-bit Float32
/// precision through Free Transform (whole, lifted, sparse CPU fallback, perspective distort),
/// Straighten Layer, Image Size and Perspective Crop.
@MainActor
@Suite(.serialized) struct Phase234ArtboardAndFloat32AdversarialTests {
    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                             size: IntSize = IntSize(width: 120, height: 120),
                             background: BackgroundContents = .white,
                             app: AppModel = AppModel()) throws -> EditorSession {
        app.openWindow = nil
        let s: EditorSession
        if mode == .cmyk {
            s = try app.createInkDocument(NewDocumentSpec(name: "CMYK", size: size, background: background,
                                                          colorMode: .cmyk, bitDepth: depth),
                                          profile: .generic())
        } else {
            s = app.createDocument(NewDocumentSpec(name: "Doc", size: size, background: background,
                                                   colorMode: mode, bitDepth: depth))
        }
        s.viewport = Viewport(zoom: 1, center: CGPoint(x: Double(size.width) / 2, y: Double(size.height) / 2))
        s.viewSize = CGSize(width: Double(size.width), height: Double(size.height))
        return s
    }

    private func fillLayer(_ s: EditorSession, _ id: LayerID, color: SIMD4<Float>, rect: IntRect? = nil) {
        let area = rect ?? s.document.bounds
        s.perform("Fill") { d in
            d.updateLayer(id) { layer in
                layer.withPixels { raster in
                    raster.surface.fill(premultiplied: color, in: area.offsetBy(dx: -raster.offset.x, dy: -raster.offset.y))
                }
            }
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(90)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Artboard tool, Move-tool moves, commands & export

    @Test func artboardCreateAdoptMoveResizeAndMoveToolMovesSubtree() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 120, height: 120), background: .transparent, app: app)
        let l1 = try #require(s.document.activeLayerID)
        fillLayer(s, l1, color: SIMD4(1, 0, 0, 1), rect: IntRect(x: 15, y: 15, width: 10, height: 10))
        s.newLayer()
        let l2 = try #require(s.document.activeLayerID)
        fillLayer(s, l2, color: SIMD4(0, 1, 0, 1), rect: IntRect(x: 90, y: 90, width: 10, height: 10))
        // Add a shape layer overlapping [10,50)x[10,50).
        s.setActiveTool(.rectangle)
        s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        s.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: 35, y: 35)), s)
        s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 35, y: 35)), s)
        let shapeID = try #require(s.document.activeLayerID)
        s.addMask(l1, .revealAll)

        // Select l1 (overlapping), l2 (non-overlapping), and shapeID (overlapping).
        s.selectLayer(l1)
        s.selectLayer(l2, extend: true)
        s.selectLayer(shapeID, extend: true)

        // Drag with Artboard tool + Shift (square constraint!) from (10,10) to (50, 60) -> 40x40 square!
        s.setActiveTool(.artboard)
        app.toolOptions.artboard.background = .white
        let abTool = s.activeTool
        abTool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        abTool.mouseDragged(ToolEvent(location: CGPoint(x: 50, y: 60), modifiers: .shift), s)
        abTool.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 60), modifiers: .shift), s)

        #expect(s.history.current.name == "New Artboard")
        let boardID = try #require(s.document.activeLayerID)
        let board = try #require(s.document.layer(boardID))
        #expect(board.artboard?.rect == IntRect(x: 10, y: 10, width: 40, height: 40))
        let childIDs = board.children?.map(\.id) ?? []
        #expect(childIDs == [l1, shapeID], "Expected [l1, shapeID] adopted in stacking order, got \(childIDs)")
        #expect(s.document.layers.contains { $0.id == l2 })

        // Resize via Artboard tool handle (BR corner (50,50) -> (60,60)): changes rect, keeps l1 pixels in place!
        let l1OffsetBeforeResize = try #require(s.document.layer(l1)?.raster?.offset)
        abTool.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 50)), s)
        abTool.mouseDragged(ToolEvent(location: CGPoint(x: 60, y: 60)), s)
        abTool.mouseUp(ToolEvent(location: CGPoint(x: 60, y: 60)), s)
        #expect(s.document.layer(boardID)?.artboard?.rect == IntRect(x: 10, y: 10, width: 50, height: 50))
        #expect(s.document.layer(l1)?.raster?.offset == l1OffsetBeforeResize, "Resizing artboard must keep child pixels in place")

        // Move via Artboard tool (inside board, +10, +5): moves board rect, l1 raster offset, l1 mask origin, AND shape!
        let maskBefore = try #require(s.document.layer(l1)?.mask?.origin)
        let shapeBefore = try #require(s.document.layer(shapeID)?.raster?.offset)
        abTool.mouseDown(ToolEvent(location: CGPoint(x: 30, y: 30)), s)
        abTool.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 35)), s)
        abTool.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 35)), s)
        #expect(s.document.layer(boardID)?.artboard?.rect == IntRect(x: 20, y: 15, width: 50, height: 50))
        #expect(s.document.layer(l1)?.raster?.offset == l1OffsetBeforeResize + IntPoint(x: 10, y: 5))
        #expect(s.document.layer(l1)?.mask?.origin == maskBefore + IntPoint(x: 10, y: 5))
        #expect(s.document.layer(shapeID)?.raster?.offset == shapeBefore + IntPoint(x: 10, y: 5))

        // Move via Move tool (with .control to disable smart-guide center snap, +10, +10) AND arrow-key nudge (+10, 0)!
        s.setActiveTool(.move)
        let move = s.activeTool
        move.mouseDown(ToolEvent(location: CGPoint(x: 40, y: 40), modifiers: .control), s)
        move.mouseDragged(ToolEvent(location: CGPoint(x: 50, y: 50), modifiers: .control), s)
        move.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 50), modifiers: .control), s)
        #expect(s.document.layer(boardID)?.artboard?.rect == IntRect(x: 30, y: 25, width: 50, height: 50))
        #expect(s.document.layer(l1)?.raster?.offset == l1OffsetBeforeResize + IntPoint(x: 20, y: 15))
        #expect(move.keyDown(.right, modifiers: .shift, s)) // +10 px
        #expect(s.document.layer(boardID)?.artboard?.rect == IntRect(x: 40, y: 25, width: 50, height: 50))

        // Position lock blocks Artboard tool move/resize, Move tool move, AND resizeArtboard, while allowing background change!
        s.setLocks(boardID, .position)
        let rectLocked = s.document.layer(boardID)?.artboard?.rect
        let hLocked = s.history.entries.count
        move.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 40)), s)
        move.mouseDragged(ToolEvent(location: CGPoint(x: 60, y: 40)), s)
        move.mouseUp(ToolEvent(location: CGPoint(x: 60, y: 40)), s)
        #expect(s.document.layer(boardID)?.artboard?.rect == rectLocked)
        #expect(s.history.entries.count == hLocked)

        s.resizeArtboard(boardID, to: IntSize(width: 20, height: 20))
        #expect(s.document.layer(boardID)?.artboard?.rect == rectLocked)
        #expect(s.history.entries.count == hLocked)

        s.setArtboardBackground(boardID, to: .black)
        #expect(s.document.layer(boardID)?.artboard?.background == .black)
        #expect(s.history.entries.count == hLocked + 1)

        // New content goes inside active artboard via Document.insertNewContent.
        s.newLayer()
        let addedID = try #require(s.document.activeLayerID)
        #expect(s.document.parentID(of: addedID) == boardID)
    }

    @Test func artboardExportIsolationNamingModesGeometryAndDeletionFocus() async throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 100, height: 60), background: .transparent, app: app)
        let bgID = try #require(s.document.activeLayerID)
        fillLayer(s, bgID, color: SIMD4(0, 0, 1, 1))

        s.addArtboard(size: IntSize(width: 40, height: 40), background: .color(RGBA(r: 1, g: 0, b: 0)))
        let b1 = try #require(s.document.activeLayerID)
        s.renameLayer(b1, "Hero/Card")
        s.newLayer()
        fillLayer(s, try #require(s.document.activeLayerID), color: SIMD4(0, 1, 0, 1),
                  rect: IntRect(x: 10, y: 10, width: 20, height: 20))

        s.selectLayer(b1)
        s.addArtboard(size: IntSize(width: 40, height: 40), background: .black)
        let b2 = try #require(s.document.activeLayerID)
        s.renameLayer(b2, "Hero/Card")
        s.addArtboard(size: IntSize(width: 20, height: 20), background: .white)
        let b3 = try #require(s.document.activeLayerID)
        s.setVisibility(b3, false)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-ab-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let urls = try ArtboardExport.write(s.document, baseName: "Doc", format: .png, to: dir)
        #expect(urls.count == 2)
        #expect(Set(urls.map(\.lastPathComponent)).count == 2)

        let dests = ArtboardExport.destinations(s.document, baseName: "Doc", format: .png, in: dir)
        let b1URL = try #require(dests.first { $0.id == b1 }?.url)
        let imported = try DocumentIO.read(from: b1URL)
        #expect(imported.size == IntSize(width: 40, height: 40))
        let r = try #require(imported.layers.first?.raster)
        #expect(r.pixel(atDocument: IntPoint(x: 20, y: 20)).y > 0.85)
        #expect(r.pixel(atDocument: IntPoint(x: 2, y: 2)).x > 0.85 && r.pixel(atDocument: IntPoint(x: 2, y: 2)).z < 0.1)

        #expect(throws: IOError.self) {
            _ = try ArtboardExport.write(s.document, baseName: "Doc", format: .tiff, to: dir)
        }

        // Artboards survive Perspective Crop (including a board completely outside the crop!) and save cleanly to .chroma!
        s.setActiveTool(.perspectiveCrop)
        app.toolOptions.selection.perspectiveWidth = 40
        app.toolOptions.selection.perspectiveHeight = 40
        let pc = s.activeTool
        pc.mouseDown(ToolEvent(location: CGPoint(x: 0, y: 0)), s)
        pc.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 40)), s)
        pc.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 40)), s)
        #expect(pc.keyDown(.return, modifiers: [], s))
        await waitUntil { !pc.hasPendingState }
        let saveURL = dir.appendingPathComponent("after-pc.chroma")
        try DocumentIO.writeNative(s.document, to: saveURL)
        let reopened = try DocumentIO.read(from: saveURL)
        #expect(reopened.layers.contains { $0.artboard != nil })
        s.undo()

        // Grayscale & Bitmap project custom red artboard background to gray / black-white!
        for (mode, depth) in [(ColorMode.grayscale, BitDepth.eight), (.bitmap, .one)] {
            let gm = try makeSession(mode: mode, depth: depth, size: IntSize(width: 60, height: 60), app: app)
            gm.addArtboard(size: IntSize(width: 30, height: 30), background: .color(RGBA(r: 1, g: 0, b: 0)))
            let color = try #require(gm.document.activeLayer?.artboard?.background.color)
            #expect(abs(color.r - color.g) < 1e-4 && abs(color.g - color.b) < 1e-4,
                    "\(mode) artboard custom background should be constrained to neutral: \(color)")
        }

        // CMYK gates + converting document with artboards to CMYK refuses.
        let cmyk = try makeSession(mode: .cmyk, depth: .eight, size: IntSize(width: 64, height: 64), app: app)
        let hC = cmyk.history.entries.count
        cmyk.statusMessage = nil
        cmyk.addArtboard(size: IntSize(width: 32, height: 32), background: .white)
        #expect(cmyk.history.entries.count == hC && cmyk.statusMessage != nil)
        #expect(ArtboardExport.unavailableReason(in: cmyk.document) != nil)

        let hMode = s.history.entries.count
        s.convertMode(to: .cmyk, depth: .eight)
        #expect(s.document.colorMode == .rgb && s.history.entries.count == hMode)

        // Deleting an artboard with an active child moves focus to a surviving layer.
        let childInB1 = try #require(s.document.layer(b1)?.children?.first?.id)
        s.selectLayer(childInB1)
        #expect(s.document.activeLayerID == childInB1)
        s.deleteLayers([b1])
        #expect(s.document.layer(b1) == nil && s.document.layer(childInB1) == nil)
        #expect(s.document.activeLayer != nil, "activeLayerID=\(String(describing: s.document.activeLayerID)) points to deleted layer")
        #expect(s.document.selectedLayerIDs == [bgID])
        #expect(s.document.activeLayerID == bgID)
    }

    @Test func artboardCannotBeNestedInsideGroupViaGroupOrMoveLayer() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 80, height: 80), app: app)
        s.addArtboard(size: IntSize(width: 40, height: 40), background: .white)
        let boardID = try #require(s.document.activeLayerID)
        s.newGroup()
        let groupID = try #require(s.document.activeLayerID)
        if s.document.parentID(of: groupID) != nil {
            s.moveLayer(groupID, toParent: nil, index: s.document.layers.count)
        }
        #expect(s.document.parentID(of: groupID) == nil)

        s.moveLayer(boardID, toParent: groupID, index: 0)
        #expect(s.document.parentID(of: boardID) == nil, "Artboard must never be nested inside a group via moveLayer")

        s.selectLayer(boardID)
        s.groupSelectedLayers()
        #expect(s.document.parentID(of: boardID) == nil, "Artboard must never be nested inside a group via groupSelectedLayers")
    }

    // MARK: - 32-bit Float32 Precision Audit (Free Transform, Straighten Layer, Image Size, Perspective Crop)

    @Test func float32PrecisionThroughFreeTransformWholeLiftedDistortAndSparseCPUFallback() throws {
        let hdrPrecise = SIMD4<Float>(0.50031, 2.50073, 10.12345, 1.0)
        let app = AppModel()
        let s = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 80, height: 80), background: .transparent, app: app)
        let id = try #require(s.document.activeLayerID)
        fillLayer(s, id, color: hdrPrecise, rect: IntRect(x: 20, y: 20, width: 40, height: 40))

        // 1. Free Transform whole layer: scale with Bicubic, Bilinear, and Nearest!
        for interp in [Interpolation.bicubic, .bilinear, .nearestNeighbor] {
            app.toolOptions.selection.interpolation = interp
            s.setActiveTool(.move)
            SelectionTools.beginFreeTransform(s)
            let move = s.activeTool
            move.mouseDown(ToolEvent(location: CGPoint(x: 60, y: 60)), s)
            move.mouseDragged(ToolEvent(location: CGPoint(x: 70, y: 70)), s)
            move.mouseUp(ToolEvent(location: CGPoint(x: 70, y: 70)), s)
            #expect(move.keyDown(.return, modifiers: [], s))
            #expect(s.history.current.name == "Free Transform")

            let p = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 45, y: 45)))
            #expect(abs(p.x - hdrPrecise.x) < 1e-5, "32-bit Free Transform (\(interp)) rounded R: got \(p.x) vs \(hdrPrecise.x)")
            #expect(abs(p.y - hdrPrecise.y) < 1e-4, "32-bit Free Transform (\(interp)) rounded G: got \(p.y) vs \(hdrPrecise.y)")
            #expect(abs(p.z - hdrPrecise.z) < 1e-3, "32-bit Free Transform (\(interp)) rounded HDR B: got \(p.z) vs \(hdrPrecise.z)")
            s.undo()
        }

        // 2. Free Transform perspective distort (Cmd-drag corner handle) at 32-bit!
        app.toolOptions.selection.interpolation = .bicubic
        s.setActiveTool(.move)
        SelectionTools.beginFreeTransform(s)
        let moveD = s.activeTool
        moveD.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        moveD.mouseDragged(ToolEvent(location: CGPoint(x: 26, y: 24), modifiers: .command), s)
        moveD.mouseUp(ToolEvent(location: CGPoint(x: 26, y: 24), modifiers: .command), s)
        #expect(moveD.keyDown(.return, modifiers: [], s))
        let dp = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 40, y: 40)))
        #expect(abs(dp.x - hdrPrecise.x) < 1e-5 && abs(dp.z - hdrPrecise.z) < 1e-3, "32-bit Free Transform distort lost precision: \(dp)")
        s.undo()

        // 3. Free Transform with LiftedPixels (selection!) at 32-bit!
        let altPrecise = SIMD4<Float>(0.333333, 3.14159, 0.777777, 1.0)
        fillLayer(s, id, color: altPrecise, rect: IntRect(x: 24, y: 24, width: 20, height: 20))
        s.setSelection(Selection(rect: IntRect(x: 24, y: 24, width: 20, height: 20), canvas: s.document.size), name: "Lift")
        app.toolOptions.selection.interpolation = .bilinear
        s.setActiveTool(.move)
        SelectionTools.beginFreeTransform(s)
        let move = s.activeTool
        move.mouseDown(ToolEvent(location: CGPoint(x: 44, y: 44)), s)
        move.mouseDragged(ToolEvent(location: CGPoint(x: 54, y: 54)), s)
        move.mouseUp(ToolEvent(location: CGPoint(x: 54, y: 54)), s)
        #expect(move.keyDown(.return, modifiers: [], s))
        let liftedPx = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 38, y: 38)))
        #expect(abs(liftedPx.x - altPrecise.x) < 1e-5, "32-bit LiftedPixels Free Transform rounded R: got \(liftedPx.x) vs \(altPrecise.x)")
        #expect(abs(liftedPx.y - altPrecise.y) < 1e-4, "32-bit LiftedPixels Free Transform rounded HDR G: got \(liftedPx.y) vs \(altPrecise.y)")

        // 4. Sparse 32-bit layer (2 distant tiles so sourceArea > tiles * 4 * 65536 -> exercises CPU Float32 fallback!).
        let sparse = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 1200, height: 1200), background: .transparent, app: app)
        let sid = try #require(sparse.document.activeLayerID)
        fillLayer(sparse, sid, color: hdrPrecise, rect: IntRect(x: 10, y: 10, width: 20, height: 20))
        fillLayer(sparse, sid, color: hdrPrecise, rect: IntRect(x: 1100, y: 1100, width: 20, height: 20))
        sparse.transformDocument("Image Size") { ImageOps.resizeImage($0, to: IntSize(width: 600, height: 600), interpolation: .bicubic) }
        let sp = try #require(sparse.document.layer(sid)?.raster?.pixel(atDocument: IntPoint(x: 10, y: 10)))
        #expect(abs(sp.x - hdrPrecise.x) < 1e-5 && abs(sp.z - hdrPrecise.z) < 1e-3, "32-bit CPU sparse fallback lost precision: \(sp)")
    }

    @Test func float32PrecisionThroughStraightenLayer() throws {
        let hdrPrecise = SIMD4<Float>(0.50031, 2.50073, 10.12345, 1.0)
        let app = AppModel()
        let s = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 80, height: 80), background: .transparent, app: app)
        let id = try #require(s.document.activeLayerID)
        fillLayer(s, id, color: hdrPrecise, rect: IntRect(x: 16, y: 16, width: 48, height: 48))

        s.setActiveTool(.ruler)
        let ruler = s.activeTool
        ruler.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 40)), s)
        ruler.mouseDragged(ToolEvent(location: CGPoint(x: 60, y: 50)), s)
        ruler.mouseUp(ToolEvent(location: CGPoint(x: 60, y: 50)), s)

        app.toolOptions.selection.interpolation = .bicubic
        s.straightenActiveLayer()
        #expect(s.history.current.name == "Straighten Layer")
        let center = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 40, y: 40)))
        #expect(abs(center.x - hdrPrecise.x) < 1e-5, "32-bit Straighten Layer rounded R: got \(center.x) vs \(hdrPrecise.x)")
        #expect(abs(center.y - hdrPrecise.y) < 1e-4, "32-bit Straighten Layer rounded HDR G: got \(center.y) vs \(hdrPrecise.y)")
        #expect(abs(center.z - hdrPrecise.z) < 1e-3, "32-bit Straighten Layer rounded HDR B: got \(center.z) vs \(hdrPrecise.z)")
    }

    @Test func float32PrecisionThroughImageSizeUpscaleAndDownscaleAndGrayscale32() throws {
        let hdrPrecise = SIMD4<Float>(0.50031, 2.50073, 10.12345, 1.0)
        let app = AppModel()
        let s = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 64, height: 64), background: .transparent, app: app)
        let id = try #require(s.document.activeLayerID)
        fillLayer(s, id, color: hdrPrecise)

        for (target, interp) in [(IntSize(width: 32, height: 32), Interpolation.bicubic),
                                 (IntSize(width: 96, height: 96), Interpolation.bicubic),
                                 (IntSize(width: 48, height: 48), Interpolation.bilinear),
                                 (IntSize(width: 48, height: 48), Interpolation.nearestNeighbor)] {
            s.transformDocument("Image Size") { ImageOps.resizeImage($0, to: target, interpolation: interp) }
            let p = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: target.width / 2, y: target.height / 2)))
            #expect(abs(p.x - hdrPrecise.x) < 1e-5, "32-bit Image Size \(target) \(interp) rounded R: got \(p.x) vs \(hdrPrecise.x)")
            #expect(abs(p.y - hdrPrecise.y) < 1e-4, "32-bit Image Size \(target) \(interp) rounded HDR G: got \(p.y) vs \(hdrPrecise.y)")
            #expect(abs(p.z - hdrPrecise.z) < 1e-3, "32-bit Image Size \(target) \(interp) rounded HDR B: got \(p.z) vs \(hdrPrecise.z)")
            s.undo()
        }

        let grayVal = SIMD4<Float>(2.50031, 2.50031, 2.50031, 1.0)
        let gs = try makeSession(mode: .grayscale, depth: .thirtyTwo, size: IntSize(width: 48, height: 48), app: app)
        let gID = try #require(gs.document.activeLayerID)
        fillLayer(gs, gID, color: grayVal)
        gs.transformDocument("Image Size") { ImageOps.resizeImage($0, to: IntSize(width: 32, height: 32), interpolation: .bicubic) }
        let gp = try #require(gs.document.layer(gID)?.raster?.pixel(atDocument: IntPoint(x: 16, y: 16)))
        #expect(abs(gp.x - grayVal.x) < 1e-4, "32-bit Grayscale Image Size lost Float32/HDR precision: got \(gp)")
    }

    @Test func float32PrecisionThroughPerspectiveCropTrapezoidAndSubRect() async throws {
        let hdrPrecise = SIMD4<Float>(0.50031, 2.50073, 10.12345, 1.0)
        let app = AppModel()
        let s = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 80, height: 80), background: .transparent, app: app)
        let id = try #require(s.document.activeLayerID)
        fillLayer(s, id, color: hdrPrecise)

        s.setActiveTool(.perspectiveCrop)
        app.toolOptions.selection.perspectiveWidth = 40
        app.toolOptions.selection.perspectiveHeight = 40
        app.toolOptions.selection.interpolation = .bicubic
        let tool = s.activeTool

        for c in [CGPoint(x: 15, y: 10), CGPoint(x: 65, y: 10), CGPoint(x: 75, y: 70), CGPoint(x: 5, y: 70)] {
            tool.mouseDown(ToolEvent(location: c), s)
            tool.mouseUp(ToolEvent(location: c), s)
        }
        #expect(tool.keyDown(.return, modifiers: [], s))
        await waitUntil { !tool.hasPendingState }
        #expect(s.document.size == IntSize(width: 40, height: 40))

        let p = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 20, y: 20)))
        #expect(abs(p.x - hdrPrecise.x) < 1e-5, "32-bit Perspective Crop rounded R: got \(p.x) vs \(hdrPrecise.x)")
        #expect(abs(p.y - hdrPrecise.y) < 1e-4, "32-bit Perspective Crop rounded HDR G: got \(p.y) vs \(hdrPrecise.y)")
        #expect(abs(p.z - hdrPrecise.z) < 1e-3, "32-bit Perspective Crop rounded HDR B: got \(p.z) vs \(hdrPrecise.z)")
    }
}
