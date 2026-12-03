import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for Remove, Patch, Content-Aware Move, and Edit ▸ Fill ▸ Content-Aware:
/// positive synthesis & 8/16/32-bit Float32 precision, all color modes & depths, hostile targets,
/// masks, locks, offset layers, provisional lassos, transform-on-drop, and worker/command/history interleavings.
@MainActor
@Suite(.serialized) struct Phase234ContentAwareAdversarialTests {
    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                             size: IntSize = IntSize(width: 64, height: 64),
                             background: BackgroundContents = .transparent,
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

    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(90)) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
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

    // MARK: - Remove Tool

    @Test func removeTool8_16_32BitPrecisionStagedStrokesShiftAndSampleAllLayers() async throws {
        let hdrBlue = SIMD4<Float>(0.1003, 0.2507, 2.2503, 1.0)
        let redSpot = SIMD4<Float>(0.9001, 0.0503, 0.0503, 1.0)
        for depth in [BitDepth.eight, .sixteen, .thirtyTwo] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: depth, size: IntSize(width: 64, height: 64), app: app)
            let id = try #require(s.document.activeLayerID)
            let bg = depth == .thirtyTwo ? hdrBlue : SIMD4<Float>(0.1, 0.25, 0.9, 1.0)
            let spot = depth == .thirtyTwo ? redSpot : SIMD4<Float>(0.9, 0.05, 0.05, 1.0)
            fillLayer(s, id, color: bg)
            fillLayer(s, id, color: spot, rect: IntRect(x: 28, y: 28, width: 8, height: 8))

            s.setActiveTool(.remove)
            app.toolOptions.contentAware.removeDiameter = 12
            app.toolOptions.contentAware.removeAfterEachStroke = true
            app.toolOptions.contentAware.removeSampleAllLayers = false
            let tool = s.activeTool

            tool.mouseDown(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
            await waitUntil { !tool.hasPendingState }
            #expect(s.history.current.name == "Remove")

            let fixed = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32)))
            if depth == .thirtyTwo {
                #expect(abs(fixed.z - hdrBlue.z) < 1e-3, "32-bit Remove lost Float32/HDR precision: got \(fixed) vs \(hdrBlue)")
                #expect(abs(fixed.x - hdrBlue.x) < 0.05, "32-bit Remove should eliminate red spot: \(fixed)")
            } else {
                #expect(fixed.z > 0.75 && fixed.x < 0.25, "Remove should replace red spot with blue surround: \(fixed)")
            }

            // Sample All Layers on a transparent upper layer writes ONLY to upper layer (and preserves 32-bit HDR!).
            fillLayer(s, id, color: spot, rect: IntRect(x: 28, y: 28, width: 8, height: 8))
            s.newLayer()
            let upperID = try #require(s.document.activeLayerID)
            app.toolOptions.contentAware.removeSampleAllLayers = true
            tool.mouseDown(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
            await waitUntil { !tool.hasPendingState }
            let upperPx = try #require(s.document.layer(upperID)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32)))
            let lowerPx = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32)))
            #expect(upperPx.z > 0.75 && upperPx.w > 0.9, "Sample All Layers should fill into active upper layer: \(upperPx)")
            #expect(lowerPx.x > 0.8, "Sample All Layers must NOT modify lower layer: \(lowerPx)")
            if depth == .thirtyTwo {
                #expect(abs(upperPx.z - hdrBlue.z) < 0.05, "32-bit Remove Sample All Layers should preserve HDR: \(upperPx)")
            }
        }

        // Remove After Each Stroke = false stages multiple strokes and commits once on Return!
        let app2 = AppModel()
        let s2 = try makeSession(size: IntSize(width: 64, height: 64), app: app2)
        let id2 = try #require(s2.document.activeLayerID)
        fillLayer(s2, id2, color: SIMD4(0, 0.5, 0.9, 1))
        fillLayer(s2, id2, color: SIMD4(1, 0, 0, 1), rect: IntRect(x: 16, y: 16, width: 6, height: 6))
        fillLayer(s2, id2, color: SIMD4(1, 0, 0, 1), rect: IntRect(x: 42, y: 42, width: 6, height: 6))

        s2.setActiveTool(.remove)
        app2.toolOptions.contentAware.removeDiameter = 10
        app2.toolOptions.contentAware.removeAfterEachStroke = false
        let t2 = s2.activeTool
        let h0 = s2.history.entries.count

        t2.mouseDown(ToolEvent(location: CGPoint(x: 19, y: 19)), s2)
        t2.mouseUp(ToolEvent(location: CGPoint(x: 19, y: 19)), s2)
        t2.mouseDown(ToolEvent(location: CGPoint(x: 45, y: 45), modifiers: .shift), s2)
        t2.mouseDragged(ToolEvent(location: CGPoint(x: 47, y: 45), modifiers: .shift), s2)
        t2.mouseUp(ToolEvent(location: CGPoint(x: 47, y: 45), modifiers: .shift), s2)
        #expect(t2.hasPendingState)
        #expect(s2.history.entries.count == h0, "Staged strokes must not commit before Return")

        #expect(t2.keyDown(.return, modifiers: [], s2))
        await waitUntil { !t2.hasPendingState }
        #expect(s2.history.entries.count == h0 + 1, "Multiple staged strokes must commit as one history step")
        let r2 = try #require(s2.document.layer(id2)?.raster)
        #expect(r2.pixel(atDocument: IntPoint(x: 19, y: 19)).z > 0.7)
        #expect(r2.pixel(atDocument: IntPoint(x: 45, y: 45)).z > 0.7)
    }

    // MARK: - Patch Tool

    @Test func patchToolSourceDestinationTransparentProvisionalLassoNormalAndContentAwareAnd32Bit() async throws {
        // 1. Source mode (Normal transfers texture via harmonic blend; Content-Aware with color=0 transfers HDR color directly!).
        let hdrGreen = SIMD4<Float>(0.1003, 2.1234, 0.2007, 1.0)
        let brightDot = SIMD4<Float>(0.9003, 0.9003, 0.9003, 1.0)
        let baseBlue = SIMD4<Float>(0.1003, 0.1003, 0.8003, 1.0)
        for patchMode in [ContentAwareOptions.PatchMode.normal, .contentAware] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 64, height: 64), app: app)
            let id = try #require(s.document.activeLayerID)
            fillLayer(s, id, color: baseBlue, rect: IntRect(x: 0, y: 0, width: 32, height: 64))
            fillLayer(s, id, color: hdrGreen, rect: IntRect(x: 32, y: 0, width: 32, height: 64))
            // Put a high-contrast white dot inside the donor center (43..47, 29..33) so Normal Poisson blend transfers real texture!
            fillLayer(s, id, color: brightDot, rect: IntRect(x: 43, y: 29, width: 4, height: 4))
            s.setSelection(Selection(rect: IntRect(x: 8, y: 24, width: 14, height: 14), canvas: s.document.size), name: "PatchSel")

            s.setActiveTool(.patch)
            app.toolOptions.contentAware.patchMode = patchMode
            app.toolOptions.contentAware.patchDirection = .source
            app.toolOptions.contentAware.patchTransparent = false
            app.toolOptions.contentAware.color = 0
            let tool = s.activeTool

            tool.mouseDown(ToolEvent(location: CGPoint(x: 14, y: 30)), s)
            tool.mouseDragged(ToolEvent(location: CGPoint(x: 44, y: 30)), s)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 44, y: 30)), s)
            await waitUntil { !tool.hasPendingState }
            #expect(s.history.current.name == "Patch")

            let r = try #require(s.document.layer(id)?.raster)
            if patchMode == .normal {
                // Normal Patch preserves donor texture (bright dot at center (14,30) relative to blue edge (10,30)).
                let center = r.pixel(atDocument: IntPoint(x: 14, y: 30))
                let edge = r.pixel(atDocument: IntPoint(x: 10, y: 30))
                #expect(center.x - edge.x > 0.3, "Normal Patch should transfer bright dot texture: center=\(center), edge=\(edge)")
            } else {
                // Content-Aware Patch with color=0 preserves HDR green donor.
                let edge = r.pixel(atDocument: IntPoint(x: 10, y: 30))
                #expect(edge.y > 1.5, "32-bit Content-Aware Patch should preserve HDR green donor: \(edge)")
            }
        }

        // 2. Provisional lasso (with NO prior selection) -> drag inside lasso -> Destination mode!
        let app2 = AppModel()
        let s2 = try makeSession(size: IntSize(width: 64, height: 64), app: app2)
        let id2 = try #require(s2.document.activeLayerID)
        fillLayer(s2, id2, color: SIMD4(0.1, 0.1, 0.8, 1))
        fillLayer(s2, id2, color: SIMD4(0.9, 0.9, 0.1, 1), rect: IntRect(x: 8, y: 24, width: 12, height: 12))
        s2.setActiveTool(.patch)
        app2.toolOptions.contentAware.patchMode = .contentAware
        app2.toolOptions.contentAware.patchDirection = .destination
        app2.toolOptions.contentAware.patchTransparent = false
        app2.toolOptions.contentAware.color = 0
        let t2 = s2.activeTool
        // Draw provisional lasso around [6,22)x[22,38).
        t2.mouseDown(ToolEvent(location: CGPoint(x: 6, y: 22)), s2)
        t2.mouseDragged(ToolEvent(location: CGPoint(x: 22, y: 22)), s2)
        t2.mouseDragged(ToolEvent(location: CGPoint(x: 22, y: 38)), s2)
        t2.mouseDragged(ToolEvent(location: CGPoint(x: 6, y: 38)), s2)
        t2.mouseUp(ToolEvent(location: CGPoint(x: 6, y: 22)), s2)
        #expect(t2.hasPendingState)
        // Drag inside provisional lasso to (44, 30).
        t2.mouseDown(ToolEvent(location: CGPoint(x: 14, y: 30)), s2)
        t2.mouseDragged(ToolEvent(location: CGPoint(x: 44, y: 30)), s2)
        t2.mouseUp(ToolEvent(location: CGPoint(x: 44, y: 30)), s2)
        await waitUntil { !t2.hasPendingState }
        let destPx = try #require(s2.document.layer(id2)?.raster?.pixel(atDocument: IntPoint(x: 44, y: 30)))
        #expect(destPx.x > 0.5 && destPx.y > 0.5, "Destination patch from provisional lasso should transfer yellow: \(destPx)")
        #expect(s2.document.selection?.mask[44, 30] == 255)

        // 3. Patch Transparent retains target beneath transparent donor pixels!
        let app3 = AppModel()
        let s3 = try makeSession(size: IntSize(width: 64, height: 64), background: .transparent, app: app3)
        let id3 = try #require(s3.document.activeLayerID)
        fillLayer(s3, id3, color: SIMD4(1, 0, 0, 1), rect: IntRect(x: 0, y: 0, width: 32, height: 64))
        fillLayer(s3, id3, color: SIMD4(0, 1, 0, 1), rect: IntRect(x: 40, y: 24, width: 6, height: 12))
        s3.setSelection(Selection(rect: IntRect(x: 8, y: 24, width: 12, height: 12), canvas: s3.document.size), name: "TransSel")
        s3.setActiveTool(.patch)
        app3.toolOptions.contentAware.patchMode = .normal
        app3.toolOptions.contentAware.patchDirection = .source
        app3.toolOptions.contentAware.patchTransparent = true
        let t3 = s3.activeTool
        t3.mouseDown(ToolEvent(location: CGPoint(x: 14, y: 30)), s3)
        t3.mouseDragged(ToolEvent(location: CGPoint(x: 44, y: 30)), s3)
        t3.mouseUp(ToolEvent(location: CGPoint(x: 44, y: 30)), s3)
        await waitUntil { !t3.hasPendingState }
        let retained = try #require(s3.document.layer(id3)?.raster?.pixel(atDocument: IntPoint(x: 9, y: 30)))
        #expect(retained.x > 0.8 && retained.w > 0.9, "Transparent patch must retain underlying red where donor is clear: \(retained)")
    }

    // MARK: - Content-Aware Move & Edit ▸ Fill ▸ Content-Aware

    @Test func contentAwareMoveExtendTransformOnDropOffsetLayerAndFillCommand() async throws {
        // 1. Move mode vs Extend mode (on an unlocked pixel layer, including an offset raster!).
        for moveMode in [ContentAwareOptions.MoveMode.move, .extend] {
            let app = AppModel()
            let s = try makeSession(size: IntSize(width: 64, height: 64), background: .transparent, app: app)
            let id = try #require(s.document.activeLayerID)
            s.perform("Offset Raster") { d in
                d.updateLayer(id) { l in l.withPixels { $0.offset = IntPoint(x: 8, y: -6) } }
            }
            fillLayer(s, id, color: SIMD4(0.1, 0.2, 0.8, 1))
            fillLayer(s, id, color: SIMD4(0.95, 0.9, 0.1, 1), rect: IntRect(x: 10, y: 24, width: 12, height: 12))
            s.setSelection(Selection(rect: IntRect(x: 10, y: 24, width: 12, height: 12), canvas: s.document.size), name: "Obj")

            s.setActiveTool(.contentAwareMove)
            app.toolOptions.contentAware.moveMode = moveMode
            app.toolOptions.contentAware.transformOnDrop = false
            app.toolOptions.contentAware.color = 0
            let tool = s.activeTool

            tool.mouseDown(ToolEvent(location: CGPoint(x: 16, y: 30)), s)
            tool.mouseDragged(ToolEvent(location: CGPoint(x: 46, y: 30)), s)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 46, y: 30)), s)
            await waitUntil { !tool.hasPendingState }
            #expect(s.history.current.name == "Content-Aware Move")

            let r = try #require(s.document.layer(id)?.raster)
            let movedPx = r.pixel(atDocument: IntPoint(x: 46, y: 30))
            let origPx = r.pixel(atDocument: IntPoint(x: 16, y: 30))
            #expect(movedPx.x > 0.7 && movedPx.y > 0.7, "Object must land at destination in \(moveMode): \(movedPx)")
            if moveMode == .move {
                #expect(origPx.z > 0.6 && origPx.x < 0.3, "Move mode must fill vacated area with blue: \(origPx)")
            } else {
                #expect(origPx.x > 0.8 && origPx.y > 0.8, "Extend mode must keep original object intact: \(origPx)")
            }
            #expect(s.document.selection?.mask[46, 30] == 255)
        }

        // 2. Transform On Drop: mouseUp enters transform handle state; drag handle resizes; Return commits; Escape cancels!
        let appT = AppModel()
        let sT = try makeSession(size: IntSize(width: 64, height: 64), background: .transparent, app: appT)
        let idT = try #require(sT.document.activeLayerID)
        fillLayer(sT, idT, color: SIMD4(0.1, 0.2, 0.8, 1))
        fillLayer(sT, idT, color: SIMD4(1, 1, 0, 1), rect: IntRect(x: 10, y: 24, width: 10, height: 10))
        sT.setSelection(Selection(rect: IntRect(x: 10, y: 24, width: 10, height: 10), canvas: sT.document.size), name: "Obj")
        sT.setActiveTool(.contentAwareMove)
        appT.toolOptions.contentAware.transformOnDrop = true
        let tT = sT.activeTool
        let hBeforeT = sT.history.entries.count

        tT.mouseDown(ToolEvent(location: CGPoint(x: 15, y: 29)), sT)
        tT.mouseDragged(ToolEvent(location: CGPoint(x: 35, y: 29)), sT)
        tT.mouseUp(ToolEvent(location: CGPoint(x: 35, y: 29)), sT)
        #expect(tT.hasPendingState)
        #expect(sT.history.entries.count == hBeforeT, "Transform on drop must wait for Return before committing")
        #expect(tT.keyDown(.escape, modifiers: [], sT))
        #expect(!tT.hasPendingState)
        #expect(sT.history.entries.count == hBeforeT)

        // Drop again, resize BR corner handle (40, 34) -> (50, 44), and press Return.
        tT.mouseDown(ToolEvent(location: CGPoint(x: 15, y: 29)), sT)
        tT.mouseDragged(ToolEvent(location: CGPoint(x: 35, y: 29)), sT)
        tT.mouseUp(ToolEvent(location: CGPoint(x: 35, y: 29)), sT)
        tT.mouseDown(ToolEvent(location: CGPoint(x: 40, y: 34)), sT)
        tT.mouseDragged(ToolEvent(location: CGPoint(x: 50, y: 44)), sT)
        tT.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 44)), sT)
        #expect(tT.keyDown(.return, modifiers: [], sT))
        await waitUntil { !tT.hasPendingState }
        #expect(sT.history.entries.count == hBeforeT + 1)
        #expect(sT.document.selection?.bounds == IntRect(x: 30, y: 24, width: 20, height: 20))

        // 3. Edit ▸ Fill ▸ Content-Aware while Brush is active!
        let appF = AppModel()
        let sF = try makeSession(size: IntSize(width: 64, height: 64), app: appF)
        let idF = try #require(sF.document.activeLayerID)
        fillLayer(sF, idF, color: SIMD4(0.1, 0.7, 0.2, 1))
        fillLayer(sF, idF, color: SIMD4(0.9, 0.1, 0.1, 1), rect: IntRect(x: 26, y: 26, width: 12, height: 12))
        sF.setActiveTool(.brush)
        sF.setSelection(Selection(rect: IntRect(x: 26, y: 26, width: 12, height: 12), canvas: sF.document.size), name: "Hole")
        sF.fillSelectionContentAware()
        await waitUntil { sF.pendingTool(for: .remove) == nil }
        #expect(sF.history.current.name == "Content-Aware Fill")
        let filled = try #require(sF.document.layer(idF)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32)))
        #expect(filled.y > 0.55 && filled.x < 0.3, "Content-Aware Fill should replace red hole with green: \(filled)")
    }

    // MARK: - Hostile targets, masks, locks, transparency lock & parent-group deletion

    @Test func contentAwareHostileTargetsMasksLocksCMYKAndParentGroupDelete() async throws {
        // 1. CMYK refuses Edit ▸ Fill ▸ Content-Aware as well as all 3 tools.
        let appC = AppModel()
        let cmyk = try makeSession(mode: .cmyk, depth: .eight, size: IntSize(width: 32, height: 32), background: .white, app: appC)
        cmyk.setSelection(Selection(rect: IntRect(x: 8, y: 8, width: 8, height: 8), canvas: cmyk.document.size), name: "S")
        let hC = cmyk.history.entries.count
        cmyk.statusMessage = nil
        cmyk.fillSelectionContentAware()
        #expect(cmyk.history.entries.count == hC)
        #expect(cmyk.statusMessage != nil)

        // 2. Fill and Remove repair the mask. Content-Aware Move requires a pixel target.
        let appM = AppModel()
        appM.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: TestDefaults.make("content-aware-hostile-mask")), files: [])
        let sM = try makeSession(size: IntSize(width: 64, height: 64), app: appM)
        let idM = try #require(sM.document.activeLayerID)
        fillLayer(sM, idM, color: SIMD4(0.2, 0.5, 0.8, 1))
        sM.addMask(idM, .revealAll)
        sM.perform("Paint Black Dot In Mask") { d in
            d.updateLayer(idM) { l in
                for y in 28..<36 { for x in 28..<36 { l.mask?.buffer[x, y] = 0 } }
                l.mask?.touch()
            }
        }
        sM.paintTarget = .mask

        sM.setSelection(Selection(rect: IntRect(x: 28, y: 28, width: 8, height: 8), canvas: sM.document.size), name: "Dot")
        let hFM = sM.history.entries.count
        sM.fillSelectionContentAware()
        await waitUntil { sM.pendingTool(for: .remove) == nil }
        #expect(sM.history.entries.count == hFM + 1)
        #expect(sM.document.layer(idM)?.mask?.value(atDocument: IntPoint(x: 32, y: 32)) == 255)
        sM.undo()
        #expect(sM.document.layer(idM)?.mask?.value(atDocument: IntPoint(x: 32, y: 32)) == 0)
        let indexBeforeMove = sM.history.currentIndex

        sM.setActiveTool(.contentAwareMove)
        sM.statusMessage = nil
        sM.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 32, y: 32)), sM)
        sM.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: 48, y: 32)), sM)
        sM.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 48, y: 32)), sM)
        await waitUntil { !sM.activeTool.hasPendingState }
        #expect(sM.history.currentIndex == indexBeforeMove)
        #expect(sM.statusMessage != nil)

        sM.deselect()
        sM.setActiveTool(.remove)
        appM.toolOptions.contentAware.removeDiameter = 12
        appM.toolOptions.contentAware.removeAfterEachStroke = true
        sM.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 32, y: 32)), sM)
        sM.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 32, y: 32)), sM)
        await waitUntil { !sM.activeTool.hasPendingState }
        let maskAfter = try #require(sM.document.layer(idM)?.mask?.value(atDocument: IntPoint(x: 32, y: 32)))
        #expect(maskAfter > 200, "Remove on mask should fill black dot from white surround (got \(maskAfter))")

        // 3. Remove honors transparency lock: alpha=0 stays 0 and alpha=0.5 stays 0.5!
        sM.paintTarget = .pixels
        let appTL = AppModel()
        let sTL = try makeSession(size: IntSize(width: 64, height: 64), background: .transparent, app: appTL)
        let idTL = try #require(sTL.document.activeLayerID)
        fillLayer(sTL, idTL, color: SIMD4(0.1, 0.2, 0.8, 1), rect: IntRect(x: 0, y: 0, width: 64, height: 32))
        fillLayer(sTL, idTL, color: SIMD4(0.5, 0, 0, 0.5), rect: IntRect(x: 28, y: 26, width: 8, height: 6))
        sTL.setLocks(idTL, .transparency)
        sTL.setActiveTool(.remove)
        appTL.toolOptions.contentAware.removeDiameter = 14
        sTL.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 32, y: 32)), sTL)
        sTL.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 32, y: 32)), sTL)
        await waitUntil { !sTL.activeTool.hasPendingState }
        let rTL = try #require(sTL.document.layer(idTL)?.raster)
        #expect(rTL.pixel(atDocument: IntPoint(x: 32, y: 35)).w == 0, "Transparency lock must keep clear pixels at alpha=0")
        #expect(abs(rTL.pixel(atDocument: IntPoint(x: 32, y: 29)).w - 0.5) < 0.03, "Transparency lock must preserve partial alpha=0.5")

        // 4. Content-Aware Move refuses position-locked, transparency-locked, and pixel-locked layers.
        sM.setSelection(Selection(rect: IntRect(x: 10, y: 10, width: 10, height: 10), canvas: sM.document.size), name: "S")
        sM.setActiveTool(.contentAwareMove)
        for lock in [LayerLocks.position, .transparency, .pixels] {
            sM.setLocks(idM, lock)
            let hL = sM.history.entries.count
            sM.statusMessage = nil
            sM.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 15, y: 15)), sM)
            sM.activeTool.mouseDragged(ToolEvent(location: CGPoint(x: 35, y: 15)), sM)
            sM.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 35, y: 15)), sM)
            await waitUntil { !sM.activeTool.hasPendingState }
            #expect(sM.history.entries.count == hL, "Content-Aware Move must refuse \(lock)")
            #expect(sM.statusMessage != nil)
        }

        // Deleting a parent cancels the child's pending drop transform or submitted fill.
        let appG = AppModel()
        let sG = try makeSession(size: IntSize(width: 64, height: 64), app: appG)
        sG.newLayer()
        let childID = try #require(sG.document.activeLayerID)
        fillLayer(sG, childID, color: SIMD4(0.2, 0.4, 0.8, 1))
        fillLayer(sG, childID, color: SIMD4(1, 0, 0, 1), rect: IntRect(x: 10, y: 10, width: 10, height: 10))
        sG.groupSelectedLayers()
        let groupID = try #require(sG.document.activeLayerID)
        sG.selectLayer(childID)
        sG.setSelection(Selection(rect: IntRect(x: 10, y: 10, width: 10, height: 10), canvas: sG.document.size), name: "S")
        sG.setActiveTool(.contentAwareMove)
        let cam = sG.activeTool
        for transformOnDrop in [true, false] {
            appG.toolOptions.contentAware.transformOnDrop = transformOnDrop
            cam.mouseDown(ToolEvent(location: CGPoint(x: 15, y: 15)), sG)
            cam.mouseDragged(ToolEvent(location: CGPoint(x: 35, y: 15)), sG)
            cam.mouseUp(ToolEvent(location: CGPoint(x: 35, y: 15)), sG)
            #expect(cam.hasPendingState)

            let hBeforeDel = sG.history.currentIndex
            sG.deleteLayers([groupID])
            #expect(!cam.hasPendingState)
            #expect(sG.document.layer(groupID) == nil && sG.document.layer(childID) == nil)
            #expect(sG.history.currentIndex == hBeforeDel + 1)
            #expect(sG.document.activeLayer != nil)
            if transformOnDrop {
                sG.undo()
                sG.selectLayer(childID)
            }
        }
    }

    @Test func contentAwareCommandInterleavingEmptyLayerBitmapAnd1x1() async throws {
        // 1. Released Remove stroke + immediate command (`newLayer`) -> fill MUST land before command!
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 64, height: 64), app: app)
        let id = try #require(s.document.activeLayerID)
        fillLayer(s, id, color: SIMD4(0.1, 0.2, 0.8, 1))
        fillLayer(s, id, color: SIMD4(0.9, 0.1, 0.1, 1), rect: IntRect(x: 28, y: 28, width: 8, height: 8))
        s.setActiveTool(.remove)
        app.toolOptions.contentAware.removeDiameter = 12
        app.toolOptions.contentAware.removeAfterEachStroke = true
        let rm = s.activeTool
        let h0 = s.history.entries.count
        rm.mouseDown(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
        rm.mouseUp(ToolEvent(location: CGPoint(x: 32, y: 32)), s)
        s.newLayer()
        #expect(!rm.hasPendingState)
        #expect(s.history.entries.count == h0 + 2, "Released Remove must commit before New Layer")
        let fixed = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32)))
        #expect(fixed.z > 0.65, "Released Remove pixels must be committed before New Layer: \(fixed)")

        // 2. Empty transparent layer + Remove / Fill Content-Aware: fails gracefully with message, 0 history steps.
        let empty = try makeSession(size: IntSize(width: 32, height: 32), background: .transparent, app: app)
        empty.setSelection(Selection(rect: IntRect(x: 8, y: 8, width: 8, height: 8), canvas: empty.document.size), name: "S")
        let hE = empty.history.entries.count
        empty.statusMessage = nil
        empty.fillSelectionContentAware()
        await waitUntil { empty.pendingTool(for: .remove) == nil }
        #expect(empty.history.entries.count == hE)
        #expect(empty.statusMessage != nil)

        // 3. Bitmap 1-bit mode constrains Remove output to pure black/white.
        let bmp = try makeSession(mode: .bitmap, depth: .one, size: IntSize(width: 48, height: 48), background: .white, app: app)
        let bmpID = try #require(bmp.document.activeLayerID)
        fillLayer(bmp, bmpID, color: SIMD4(0, 0, 0, 1), rect: IntRect(x: 20, y: 20, width: 8, height: 8))
        bmp.setActiveTool(.remove)
        app.toolOptions.contentAware.removeDiameter = 12
        bmp.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 24, y: 24)), bmp)
        bmp.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 24, y: 24)), bmp)
        await waitUntil { !bmp.activeTool.hasPendingState }
        let bp = try #require(bmp.document.layer(bmpID)?.raster?.pixel(atDocument: IntPoint(x: 24, y: 24)))
        #expect(bp.x > 0.99 && bp.y > 0.99 && bp.z > 0.99, "Bitmap Remove should synthesize white surround: \(bp)")

        // 4. 1x1 document with Remove + NaN diameter never crashes.
        let tiny = try makeSession(size: IntSize(width: 1, height: 1), background: .white, app: app)
        tiny.setActiveTool(.remove)
        app.toolOptions.contentAware.removeDiameter = .nan
        tiny.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 0.5, y: 0.5)), tiny)
        tiny.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 0.5, y: 0.5)), tiny)
        await waitUntil { !tiny.activeTool.hasPendingState }
    }
}
