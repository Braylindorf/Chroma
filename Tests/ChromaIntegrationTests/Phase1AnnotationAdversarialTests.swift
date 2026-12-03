import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for Color Sampler (including Info panel readings at 8/16/32-bit and CMYK),
/// Ruler (including Straighten Layer direction, locks, layer types, 32-bit precision and CMYK gate),
/// Slice, Slice Select and Export Slices.
@MainActor
@Suite(.serialized) struct Phase1AnnotationAdversarialTests {
    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                             size: IntSize = IntSize(width: 80, height: 60),
                             app: AppModel = AppModel()) throws -> EditorSession {
        app.openWindow = nil
        if mode == .cmyk {
            return try app.createInkDocument(NewDocumentSpec(name: "CMYK", size: size, colorMode: .cmyk, bitDepth: depth),
                                             profile: .generic())
        }
        return app.createDocument(NewDocumentSpec(name: "Doc", size: size, colorMode: mode, bitDepth: depth))
    }

    private func drag(_ tool: any Tool, _ s: EditorSession, from a: CGPoint, to b: CGPoint,
                      mods: ToolModifiers = [], steps: Int = 4) {
        tool.mouseDown(ToolEvent(location: a, modifiers: mods, timestamp: 0), s)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            tool.mouseDragged(ToolEvent(location: p, modifiers: mods, timestamp: Double(i) * 0.05), s)
        }
        tool.mouseUp(ToolEvent(location: b, modifiers: mods, timestamp: Double(steps + 1) * 0.05), s)
    }

    // MARK: - Color Sampler

    @Test func colorSamplerPlacementLimitDragOffBackAndUndo() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 100, height: 80), app: app)
        s.setActiveTool(.colorSampler)
        let tool = s.activeTool

        // Click outside canvas does nothing.
        tool.mouseDown(ToolEvent(location: CGPoint(x: -5, y: 10)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: -5, y: 10)), s)
        tool.mouseDown(ToolEvent(location: CGPoint(x: 100, y: 10)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 100, y: 10)), s)
        #expect(s.document.colorSamplers.isEmpty)
        #expect(s.history.entries.count == 1)

        // Place new sampler and drag it off canvas before release -> 0 history steps.
        drag(tool, s, from: CGPoint(x: 10.2, y: 10.8), to: CGPoint(x: -20, y: 10))
        #expect(s.document.colorSamplers.isEmpty)
        #expect(s.history.entries.count == 1)

        // Place up to ColorSampler.limit (10) samplers; 11th must be refused with status message.
        for i in 0..<ColorSampler.limit {
            let p = CGPoint(x: Double(i * 9) + 2.3, y: 20.7)
            tool.mouseDown(ToolEvent(location: p), s)
            tool.mouseUp(ToolEvent(location: p), s)
            #expect(s.document.colorSamplers.count == i + 1)
            #expect(s.document.colorSamplers.last?.location == CGPoint(x: Double(i * 9 + 2) + 0.5, y: 20.5))
        }
        #expect(s.history.current.name == "Color Sampler")
        let countBeforeLimit = s.history.entries.count
        s.statusMessage = nil
        tool.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 60)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 60)), s)
        #expect(s.document.colorSamplers.count == ColorSampler.limit)
        #expect(s.history.entries.count == countBeforeLimit)
        #expect(s.statusMessage?.contains("10") == true)

        // Click existing sampler #1 without moving -> 0 history steps.
        let first = s.document.colorSamplers[0]
        tool.mouseDown(ToolEvent(location: first.location), s)
        tool.mouseUp(ToolEvent(location: first.location), s)
        #expect(s.history.entries.count == countBeforeLimit)

        // Drag existing sampler #1 off canvas and BACK onto canvas -> returns to slot 0!
        tool.mouseDown(ToolEvent(location: first.location), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: -10, y: -10)), s)
        #expect(s.document.colorSamplers.count == ColorSampler.limit - 1)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 50.1, y: 60.9)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 50.1, y: 60.9)), s)
        #expect(s.document.colorSamplers.count == ColorSampler.limit)
        #expect(s.document.colorSamplers[0].id == first.id)
        #expect(s.document.colorSamplers[0].location == CGPoint(x: 50.5, y: 60.5))
        #expect(s.history.current.name == "Move Color Sampler")

        // Option-click deletes sampler #1.
        tool.mouseDown(ToolEvent(location: CGPoint(x: 50.5, y: 60.5), modifiers: .option), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 50.5, y: 60.5), modifiers: .option), s)
        #expect(s.document.colorSamplers.count == ColorSampler.limit - 1)
        #expect(s.history.current.name == "Delete Color Sampler")
        s.undo()
        #expect(s.document.colorSamplers.count == ColorSampler.limit)
        #expect(s.document.colorSamplers[0].id == first.id)
    }

    @Test func colorSamplerMidDragInterleavingsAcrossCommandsAndTwoSessions() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 80, height: 60), app: app)
        let other = try makeSession(size: IntSize(width: 80, height: 60), app: app)
        s.setActiveTool(.colorSampler)
        let tool = s.activeTool

        // Start dragging a new sampler, then Undo mid-drag -> cancels live drag without undoing prior step.
        tool.mouseDown(ToolEvent(location: CGPoint(x: 15, y: 15)), s)
        #expect(tool.hasPendingState)
        #expect(s.document.colorSamplers.count == 1)
        s.undo()
        #expect(!tool.hasPendingState)
        #expect(s.document.colorSamplers.isEmpty)
        #expect(s.history.entries.count == 1)

        // Start dragging a new sampler, then newLayer() mid-drag -> commits sampler, then adds layer.
        tool.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        s.newLayer()
        #expect(!tool.hasPendingState)
        #expect(s.document.colorSamplers.count == 1)
        #expect(s.history.entries.count == 3) // Open, Color Sampler, New Layer

        // Start moving existing sampler, then switch tool in OTHER session -> ends pending edit in s!
        let existing = s.document.colorSamplers[0]
        tool.mouseDown(ToolEvent(location: existing.location), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 30)), s)
        #expect(tool.hasPendingState)
        other.setActiveTool(.move)
        #expect(!tool.hasPendingState)
        #expect(s.committedDocument.colorSamplers[0].location == CGPoint(x: 40.5, y: 30.5))

        // Start moving sampler, then clearColorSamplers() mid-drag -> commits move then clears.
        s.setActiveTool(.colorSampler)
        tool.mouseDown(ToolEvent(location: CGPoint(x: 40.5, y: 30.5)), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        s.clearColorSamplers()
        #expect(!tool.hasPendingState)
        #expect(s.document.colorSamplers.isEmpty)
        s.undo()
        #expect(s.document.colorSamplers.first?.location == CGPoint(x: 10.5, y: 10.5))
    }

    @Test func colorSamplerReadingsPreserve32BitPrecisionAndWorkInEveryMode() throws {
        // 32-bit RGB: write a Float32 value that rounds differently in Float16 (0.5003 -> Float16 0.5005)
        // and an HDR value > 1.0 (2.1234 -> Float16 2.1230).
        let s32 = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 16, height: 16))
        let id = try #require(s32.document.activeLayerID)
        s32.perform("Fill 32F") { d in
            let rect = IntRect(size: d.size)
            d.updateLayer(id) { layer in
                layer.withPixels { raster in
                    raster.surface.fill(premultiplied: SIMD4<Float>(0.5003, 0.3333, 2.1234, 1.0), in: rect)
                }
            }
        }
        let sampler = ColorSampler(at: CGPoint(x: 8.5, y: 8.5))
        s32.document.colorSamplers = [sampler]
        let readings = SamplerReading.read(s32.document, samplers: [sampler], size: 1)
        let r = try #require(readings[sampler.id])
        let rVal = try #require(Double(r.channels.first(where: { $0.label == "R" })?.value ?? ""))
        let bVal = try #require(Double(r.channels.first(where: { $0.label == "B" })?.value ?? ""))
        #expect(abs(rVal - 0.5003) < 0.0001, "32-bit sampler R rounded through Float16: got \(rVal) expected 0.5003")
        #expect(abs(bVal - 2.1234) < 0.0002, "32-bit HDR sampler B rounded through Float16: got \(bVal) expected 2.1234")

        // CMYK 8-bit and 16-bit: read exact native ink plates (including distinct recipes).
        for depth in [BitDepth.eight, .sixteen] {
            let sc = try makeSession(mode: .cmyk, depth: depth, size: IntSize(width: 16, height: 16))
            let format = try #require(sc.document.inkFormat)
            let lid = try #require(sc.document.activeLayerID)
            let maxV = format.maximum
            let sampleInk = CMYKSample(ink: SIMD4(maxV / 2, maxV / 4, 0, maxV / 5), alpha: maxV)
            sc.perform("Fill Ink") { d in
                let bounds = d.bounds
                d.updateLayer(lid) { l in l.withInks { $0.fill(bounds, with: sampleInk) } }
            }
            let cs = ColorSampler(at: CGPoint(x: 4.5, y: 4.5))
            let cr = try #require(SamplerReading.read(sc.document, samplers: [cs], size: 3)[cs.id])
            #expect(cr.channels.map(\.label) == ["C", "M", "Y", "K"])
            #expect(cr.channels[0].value == "50%")
            #expect(cr.channels[1].value == "25%")
            #expect(cr.channels[2].value == "0%")
            #expect(cr.channels[3].value == "20%")
        }

        // Grayscale, Bitmap, Lab readings all produce expected channel labels.
        for (mode, depth, expectedLabels) in [
            (ColorMode.grayscale, BitDepth.eight, ["K"]),
            (ColorMode.bitmap, BitDepth.one, ["K"]),
            (ColorMode.lab, BitDepth.eight, ["L", "a", "b"]),
        ] {
            let sm = try makeSession(mode: mode, depth: depth, size: IntSize(width: 16, height: 16))
            let cs = ColorSampler(at: CGPoint(x: 4.5, y: 4.5))
            let mr = try #require(SamplerReading.read(sm.document, samplers: [cs], size: 1)[cs.id])
            #expect(mr.channels.map(\.label) == expectedLabels, "\(mode) labels: \(mr.channels)")
        }
    }

    // MARK: - Ruler & Straighten Layer

    @Test func rulerMeasuresNeverCreatesHistoryAndStraightenRotatesTheRightWay() throws {
        let app = AppModel()
        // Draw a bar tilted +15° CCW on screen (y-down: from (20, 56) up-right to (100, 35)).
        let s = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 120, height: 100), app: app)
        s.newLayer()
        let layerID = try #require(s.document.activeLayerID)
        let angleRad = 15.0 * Double.pi / 180.0
        let cx = 60.0, cy = 50.0
        s.perform("Draw Tilted Bar") { d in
            let size = d.size
            d.updateLayer(layerID) { layer in
                layer.withPixels { raster in
                    var buf = PixelBuffer(width: size.width, height: size.height)
                    // Draw a 60x6 black bar tilted +15° CCW (rising to the right: y = cy - t*sin(a), x = cx + t*cos(a)).
                    for t in stride(from: -30.0, through: 30.0, by: 0.5) {
                        for w in stride(from: -3.0, through: 3.0, by: 0.5) {
                            let x = Int((cx + t * cos(angleRad) + w * sin(angleRad)).rounded())
                            let y = Int((cy - t * sin(angleRad) + w * cos(angleRad)).rounded())
                            if buf.bounds.contains(IntPoint(x: x, y: y)) {
                                buf.setPixel(x, y, SIMD4(0, 0, 0, 1))
                            }
                        }
                    }
                    raster.write(buf, atDocument: .zero)
                }
            }
        }
        let historyBeforeRuler = s.history.entries.count
        s.markSavedAtCurrentState()
        #expect(!s.isDirty)

        // Measure along the tilted bar with Ruler tool.
        s.setActiveTool(.ruler)
        let ruler = try #require(s.rulerTool)
        let p0 = CGPoint(x: cx - 25 * cos(angleRad), y: cy + 25 * sin(angleRad))
        let p1 = CGPoint(x: cx + 25 * cos(angleRad), y: cy - 25 * sin(angleRad))
        drag(ruler, s, from: p0, to: p1)

        // Ruler never makes a history step, pending state, or dirty state.
        #expect(s.history.entries.count == historyBeforeRuler)
        #expect(!ruler.hasPendingState)
        #expect(!s.isDirty)
        let line = try #require(ruler.line)
        #expect(abs(line.angle - 15.0) < 0.5, "angle \(line.angle)")
        #expect(abs((line.straighteningRotation ?? 0) - 15.0) < 0.5)

        // Straighten Layer: the bar MUST now be horizontal (dark at (35, 50) and (85, 50), clear at original tilted ends)!
        s.straightenActiveLayer()
        #expect(s.history.current.name == "Straighten Layer")
        #expect(ruler.line == nil, "Straighten Layer clears the ruler")

        let raster = try #require(s.document.layer(layerID)?.raster)
        let leftHorizontal = raster.pixel(atDocument: IntPoint(x: 35, y: 50))
        let rightHorizontal = raster.pixel(atDocument: IntPoint(x: 85, y: 50))
        let oldTiltedRight = raster.pixel(atDocument: IntPoint(x: Int(p1.x.rounded()), y: Int(p1.y.rounded())))
        #expect(leftHorizontal.w > 0.8, "left horizontal endpoint should be opaque after straightening: \(leftHorizontal)")
        #expect(rightHorizontal.w > 0.8, "right horizontal endpoint should be opaque after straightening: \(rightHorizontal)")
        #expect(oldTiltedRight.w < 0.2, "old tilted endpoint should be cleared (rotated level, not twice as tilted): \(oldTiltedRight)")

        // Undo restores the tilted bar.
        s.undo()
        let restored = try #require(s.document.layer(layerID)?.raster)
        #expect(restored.pixel(atDocument: IntPoint(x: Int(p1.x.rounded()), y: Int(p1.y.rounded()))).w > 0.8)
    }

    @Test func straightenLayerGatesLocksModesAndPreserves32BitPrecision() throws {
        // CMYK refuses Straighten Layer at both availability and dispatch, without clearing ruler.
        let sc = try makeSession(mode: .cmyk, depth: .eight)
        sc.setActiveTool(.ruler)
        let cmykRuler = try #require(sc.rulerTool)
        drag(cmykRuler, sc, from: CGPoint(x: 10, y: 30), to: CGPoint(x: 50, y: 20))
        #expect(cmykRuler.line != nil)
        #expect(sc.straightenLayerUnavailableReason != nil)
        let cmykHist = sc.history.entries.count
        sc.straightenActiveLayer()
        #expect(sc.history.entries.count == cmykHist)
        #expect(cmykRuler.line != nil, "refused Straighten Layer should not clear the ruler")

        // Locked pixel/position layers and maskless adjustment/solidColor layers refuse Straighten Layer.
        let s = try makeSession(mode: .rgb, depth: .eight)
        s.setActiveTool(.ruler)
        let ruler = try #require(s.rulerTool)
        drag(ruler, s, from: CGPoint(x: 10, y: 30), to: CGPoint(x: 50, y: 20))

        // Background layer is position-locked by default -> must refuse.
        let histBefore = s.history.entries.count
        s.straightenActiveLayer()
        #expect(s.history.entries.count == histBefore)
        #expect(s.statusMessage?.contains("locked") == true)

        // Adjustment layer with mask deleted -> must refuse.
        s.addAdjustmentLayer(.invert)
        let adjID = try #require(s.document.activeLayerID)
        s.deleteMask(adjID)
        let histAdj = s.history.entries.count
        s.straightenActiveLayer()
        #expect(s.history.entries.count == histAdj)

        // Group containing a locked child -> should not rotate a locked child!
        s.newLayer()
        let lockedChild = try #require(s.document.activeLayerID)
        s.fillSelection(with: RGBA(r: 1, g: 0, b: 0))
        s.setLocks(lockedChild, [.pixels, .position])
        s.groupSelectedLayers()
        let beforeChild = try #require(s.document.layer(lockedChild)?.raster?.pixel(atDocument: IntPoint(x: 2, y: 2)))
        s.straightenActiveLayer()
        let afterChild = try #require(s.document.layer(lockedChild)?.raster?.pixel(atDocument: IntPoint(x: 2, y: 2)))
        #expect(afterChild == beforeChild, "Straighten Layer on a group rotated a locked child layer")

        // 32-bit RGB Straighten Layer should preserve Float32 precision (not round through Float16).
        let s32 = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 64, height: 64))
        s32.newLayer()
        let l32 = try #require(s32.document.activeLayerID)
        s32.perform("Fill 32F") { d in
            d.updateLayer(l32) { layer in
                layer.withPixels { raster in
                    raster.surface.fill(premultiplied: SIMD4<Float>(0.5003, 0.2501, 2.0005, 1.0),
                                        in: IntRect(x: 16, y: 16, width: 32, height: 32))
                }
            }
        }
        s32.setActiveTool(.ruler)
        let r32 = try #require(s32.rulerTool)
        drag(r32, s32, from: CGPoint(x: 16, y: 34), to: CGPoint(x: 48, y: 30))
        s32.straightenActiveLayer()
        let center32 = try #require(s32.document.layer(l32)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32)))
        #expect(abs(center32.x - 0.5003) < 0.000001)
        #expect(abs(center32.z - 2.0005) < 0.000002)
        #expect(s32.history.current.name == "Straighten Layer")
        s32.undo()
        #expect(s32.document.layer(l32)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32))
                == SIMD4<Float>(0.5003, 0.2501, 2.0005, 1))
        s32.redo()
        #expect(s32.document.layer(l32)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32)) == center32)
    }

    // MARK: - Slice, Slice Select & Export Slices

    @Test func sliceCreationSelectionResizeNudgeDeleteAndGeometryMapping() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 100, height: 80), app: app)
        s.setActiveTool(.slice)
        let sliceTool = s.activeTool

        // Normal drag, clipped to canvas.
        drag(sliceTool, s, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 120, y: 40))
        #expect(s.document.slices.count == 1)
        #expect(s.document.slices[0].rect == IntRect(x: 10, y: 10, width: 90, height: 30))
        #expect(s.history.current.name == "Slice Tool")
        #expect(s.selectedSlice?.id == s.document.slices[0].id)

        // Fixed size mode places with a single click.
        app.toolOptions.annotation.sliceStyle = .fixedSize
        app.toolOptions.annotation.sliceFixedWidth = 20
        app.toolOptions.annotation.sliceFixedHeight = 15
        sliceTool.mouseDown(ToolEvent(location: CGPoint(x: 5, y: 5)), s)
        sliceTool.mouseUp(ToolEvent(location: CGPoint(x: 5, y: 5)), s)
        #expect(s.document.slices.count == 2)
        #expect(s.document.slices[1].rect == IntRect(x: 5, y: 5, width: 20, height: 15))
        app.toolOptions.annotation.sliceStyle = .normal

        // Slice numbering: top-to-bottom, left-to-right.
        let numbers = Slice.numbers(s.document.slices)
        #expect(numbers[s.document.slices[1].id] == 1)
        #expect(numbers[s.document.slices[0].id] == 2)

        // Slice Select: click empty area to deselect first, then click topmost overlapping slice at (15, 15) -> selects slice[1] without adding history.
        s.setActiveTool(.sliceSelect)
        let selectTool = try #require(s.sliceSelectTool)
        selectTool.select(nil, s)
        let histBeforeSelect = s.history.entries.count
        selectTool.mouseDown(ToolEvent(location: CGPoint(x: 15, y: 15)), s)
        selectTool.mouseUp(ToolEvent(location: CGPoint(x: 15, y: 15)), s)
        #expect(s.selectedSlice?.id == s.document.slices[1].id)
        #expect(s.history.entries.count == histBeforeSelect)

        // Arrow key nudge + Shift arrow nudge, clamped to canvas.
        #expect(selectTool.keyDown(.right, modifiers: .shift, s))
        #expect(s.document.slices[1].rect == IntRect(x: 15, y: 5, width: 20, height: 15))
        #expect(s.history.current.name == "Move Slice")

        // Resize by dragging bottom-right handle (35, 20) -> (45, 30).
        drag(selectTool, s, from: CGPoint(x: 35, y: 20), to: CGPoint(x: 45, y: 30))
        #expect(s.document.slices[1].rect == IntRect(x: 15, y: 5, width: 30, height: 25))
        #expect(s.history.current.name == "Resize Slice")

        // Inside-out resize (drag top-left past bottom-right) keeps valid positive rect.
        drag(selectTool, s, from: CGPoint(x: 15, y: 5), to: CGPoint(x: 60, y: 40))
        #expect(s.document.slices[1].rect == IntRect(x: 45, y: 30, width: 15, height: 10))
        s.undo()
        #expect(s.document.slices[1].rect == IntRect(x: 15, y: 5, width: 30, height: 25))

        // Shift-drag move locks to dominant axis.
        drag(selectTool, s, from: CGPoint(x: 30, y: 17), to: CGPoint(x: 40, y: 20), mods: .shift)
        #expect(s.document.slices[1].rect == IntRect(x: 25, y: 5, width: 30, height: 25))
        s.undo()

        // Double-click requests name edit without adding history; renameSlice/setSliceRect work and undo.
        let editReqBefore = selectTool.selection.nameEditRequest
        let histBeforeDbl = s.history.entries.count
        selectTool.mouseDown(ToolEvent(location: CGPoint(x: 30, y: 17), clickCount: 2), s)
        selectTool.mouseUp(ToolEvent(location: CGPoint(x: 30, y: 17), clickCount: 2), s)
        #expect(selectTool.selection.nameEditRequest == editReqBefore + 1)
        #expect(s.history.entries.count == histBeforeDbl)
        s.renameSlice(s.document.slices[1].id, to: "banner")
        #expect(s.document.slices[1].name == "banner")
        s.renameSlice(s.document.slices[1].id, to: "   ")
        #expect(s.document.slices[1].name == nil)

        // Flip horizontal & rotate 90 CW map slices & samplers accurately, undo restores.
        s.document.colorSamplers = [ColorSampler(at: CGPoint(x: 10.5, y: 20.5))]
        s.flipCanvas(horizontal: true)
        #expect(s.document.slices[1].rect == IntRect(x: 55, y: 5, width: 30, height: 25))
        #expect(s.document.colorSamplers[0].location == CGPoint(x: 89.5, y: 20.5))
        s.undo()
        #expect(s.document.slices[1].rect == IntRect(x: 15, y: 5, width: 30, height: 25))

        s.rotateCanvas(.clockwise90)
        #expect(s.document.size == IntSize(width: 80, height: 100))
        #expect(s.document.slices[1].rect == IntRect(x: 50, y: 15, width: 25, height: 30))
        s.undo()
        #expect(s.document.slices[1].rect == IntRect(x: 15, y: 5, width: 30, height: 25))

        // Delete key removes selected slice in one history step.
        #expect(selectTool.keyDown(.delete, modifiers: [], s))
        #expect(s.document.slices.count == 1)
        #expect(s.history.current.name == "Delete Slice")
        #expect(s.selectedSlice == nil)
    }

    @Test func sliceSelectZeroDistanceClickNearHandleDoesNotResizeOrCommit() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 100, height: 80), app: app)
        s.perform("Add Slice") { d in
            d.slices = [Slice(rect: IntRect(x: 10, y: 10, width: 20, height: 15))]
        }
        s.setActiveTool(.sliceSelect)
        let selectTool = try #require(s.sliceSelectTool)
        selectTool.select(s.document.slices[0].id, s)

        // Click at (20, 20) — inside the slice, 5pt from bottom-edge handle (20, 25), within 7pt hitSlop —
        // and release at the EXACT same point (zero drag). Must NOT resize or record a history step!
        let histBefore = s.history.entries.count
        let rectBefore = s.document.slices[0].rect
        selectTool.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        selectTool.mouseUp(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        #expect(s.document.slices[0].rect == rectBefore,
                "Zero-distance click near handle resized slice from \(rectBefore) to \(s.document.slices[0].rect)")
        #expect(s.history.entries.count == histBefore,
                "Zero-distance click near handle recorded unexpected history step '\(s.history.current.name)'")
    }

    @Test func sliceToolModifiersAndMidDragInterleavings() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 100, height: 80), app: app)
        let other = try makeSession(size: IntSize(width: 100, height: 80), app: app)
        s.setActiveTool(.slice)
        let sliceTool = s.activeTool

        // Shift makes square; Option draws from center.
        drag(sliceTool, s, from: CGPoint(x: 40, y: 40), to: CGPoint(x: 55, y: 45), mods: [.shift, .option])
        #expect(s.document.slices.count == 1)
        #expect(s.document.slices[0].rect == IntRect(x: 25, y: 25, width: 30, height: 30))

        // Mid-drag Undo cancels live slice without undoing the previous slice.
        sliceTool.mouseDown(ToolEvent(location: CGPoint(x: 2, y: 2)), s)
        sliceTool.mouseDragged(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        #expect(sliceTool.hasPendingState)
        #expect(s.document.slices.count == 2)
        s.undo()
        #expect(!sliceTool.hasPendingState)
        #expect(s.document.slices.count == 1)

        // Mid-drag tool switch in OTHER window commits pending slice.
        sliceTool.mouseDown(ToolEvent(location: CGPoint(x: 2, y: 2)), s)
        sliceTool.mouseDragged(ToolEvent(location: CGPoint(x: 12, y: 12)), s)
        other.setActiveTool(.move)
        #expect(!sliceTool.hasPendingState)
        #expect(s.committedDocument.slices.count == 2)
    }

    @Test func rulerShiftConstraintHandlesEscapeAndVerticalStraighten() throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 100, height: 100), app: app)
        s.setActiveTool(.ruler)
        let ruler = try #require(s.rulerTool)

        // Shift constrains to nearest 45° ray.
        drag(ruler, s, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 50, y: 47), mods: .shift)
        let constrained = try #require(ruler.line)
        #expect(abs(abs(constrained.angle) - 45.0) < 0.5, "Shift should snap to 45°, got \(constrained.angle)")

        // Escape mid-drag restores previous line.
        ruler.mouseDown(ToolEvent(location: CGPoint(x: 80, y: 80)), s)
        ruler.mouseDragged(ToolEvent(location: CGPoint(x: 90, y: 80)), s)
        #expect(ruler.keyDown(.escape, modifiers: [], s))
        #expect(ruler.line == constrained)

        // Click without drag clears the line.
        ruler.mouseDown(ToolEvent(location: CGPoint(x: 80, y: 80)), s)
        ruler.mouseUp(ToolEvent(location: CGPoint(x: 80, y: 80)), s)
        #expect(ruler.line == nil)

        // Straighten Layer on a near-vertical line (80° -> rotates -10° to 90° vertical) and Bitmap mode!
        let sb = try makeSession(mode: .bitmap, depth: .one, size: IntSize(width: 40, height: 40), app: app)
        sb.newLayer()
        let bid = try #require(sb.document.activeLayerID)
        sb.perform("Fill") { d in
            d.updateLayer(bid) { l in l.withPixels { $0.surface.fill(premultiplied: SIMD4(0, 0, 0, 1), in: IntRect(x: 10, y: 10, width: 20, height: 20)) } }
        }
        sb.setActiveTool(.ruler)
        let rb = try #require(sb.rulerTool)
        drag(rb, sb, from: CGPoint(x: 20, y: 30), to: CGPoint(x: 23, y: 10))
        let rot = try #require(rb.line?.straighteningRotation)
        #expect(rot < 0 && abs(rot) < 15, "near-vertical line leaning right should straighten CCW (negative degrees): \(rot)")
        sb.straightenActiveLayer()
        #expect(sb.history.current.name == "Straighten Layer")
        let bp = try #require(sb.document.layer(bid)?.raster?.pixel(atDocument: IntPoint(x: 20, y: 20)))
        let bColor = RGBA(premultiplied: bp)
        #expect(bColor.r < 0.01 || bColor.r > 0.99, "Bitmap mode must stay bilevel after Straighten Layer")
    }

    @Test func sliceExportAvoidsDuplicateFilenameOverwriteAndChecksPixelsAndCMYKGate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-adv-slices-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Three distinct colored slices whose names provoke a collision in SliceExport.destinations:
        // #1 "icon", #2 "icon-03", #3 "icon" -> #3's fallback "doc-icon-03" MUST NOT collide with #2!
        let s = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 60, height: 20))
        let lid = try #require(s.document.activeLayerID)
        s.perform("Paint Three Regions") { d in
            d.updateLayer(lid) { layer in
                layer.withPixels { raster in
                    raster.surface.fill(premultiplied: RGBA(r: 1, g: 0, b: 0).premultiplied, in: IntRect(x: 0, y: 0, width: 20, height: 20))
                    raster.surface.fill(premultiplied: RGBA(r: 0, g: 1, b: 0).premultiplied, in: IntRect(x: 20, y: 0, width: 20, height: 20))
                    raster.surface.fill(premultiplied: RGBA(r: 0, g: 0, b: 1).premultiplied, in: IntRect(x: 40, y: 0, width: 20, height: 20))
                }
            }
            d.slices = [
                Slice(rect: IntRect(x: 0, y: 0, width: 20, height: 20), name: "icon"),
                Slice(rect: IntRect(x: 20, y: 0, width: 20, height: 20), name: "icon-03"),
                Slice(rect: IntRect(x: 40, y: 0, width: 20, height: 20), name: "icon"),
            ]
        }

        let dests = SliceExport.destinations(s.document.slices, baseName: "doc", format: .png, in: dir)
        let uniquePaths = Set(dests.map { $0.url.lastPathComponent.lowercased() })
        let written = try SliceExport.write(s.document, baseName: "doc", format: .png, to: dir)
        #expect(written.count == 3)
        #expect(uniquePaths.count == 3,
                "SliceExport.destinations produced colliding filenames: \(dests.map(\.url.lastPathComponent))")
        #expect(Set(written).count == 3, "SliceExport.write overwrote an earlier slice file")

        // Verify exported pixel dimensions and colors for a clean non-colliding export.
        let cleanDir = dir.appendingPathComponent("clean")
        try FileManager.default.createDirectory(at: cleanDir, withIntermediateDirectories: true)
        var cleanDoc = s.document
        cleanDoc.slices = [
            Slice(rect: IntRect(x: 0, y: 0, width: 20, height: 20), name: "red"),
            Slice(rect: IntRect(x: 20, y: 0, width: 20, height: 20), name: "green"),
        ]
        let pngs = try SliceExport.write(cleanDoc, baseName: "art", format: .png, to: cleanDir)
        #expect(pngs.count == 2)
        let redDoc = try DocumentIO.read(from: pngs[0])
        let greenDoc = try DocumentIO.read(from: pngs[1])
        #expect(redDoc.size == IntSize(width: 20, height: 20))
        #expect(greenDoc.size == IntSize(width: 20, height: 20))
        let redPx = try #require(redDoc.layers.first?.raster?.pixel(atDocument: IntPoint(x: 10, y: 10)))
        let greenPx = try #require(greenDoc.layers.first?.raster?.pixel(atDocument: IntPoint(x: 10, y: 10)))
        #expect(redPx.x > 0.9 && redPx.y < 0.1)
        #expect(greenPx.y > 0.9 && greenPx.x < 0.1)

        // CMYK Export Slices must be refused both by unavailableReason and by SliceExport.write.
        let sc = try makeSession(mode: .cmyk, depth: .eight, size: IntSize(width: 32, height: 32))
        sc.document.slices = [Slice(rect: IntRect(x: 0, y: 0, width: 16, height: 16))]
        #expect(SliceExport.unavailableReason(colorMode: .cmyk, slices: sc.document.slices) != nil)
        #expect(throws: IOError.self) {
            try SliceExport.write(sc.document, baseName: "cmyk", format: .png, to: cleanDir)
        }
    }

    @Test func annotationsWorkOn1x1AndOddDocumentsAndEveryMode() throws {
        for size in [IntSize(width: 1, height: 1), IntSize(width: 17, height: 23)] {
            for (mode, depth) in [
                (ColorMode.rgb, BitDepth.eight), (ColorMode.rgb, BitDepth.thirtyTwo),
                (ColorMode.grayscale, BitDepth.eight), (ColorMode.lab, BitDepth.eight),
                (ColorMode.bitmap, BitDepth.one), (ColorMode.cmyk, BitDepth.eight),
            ] {
                let s = try makeSession(mode: mode, depth: depth, size: size)
                s.setActiveTool(.colorSampler)
                s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 0.2, y: 0.2)), s)
                s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 0.2, y: 0.2)), s)
                #expect(s.document.colorSamplers.count == 1)

                s.setActiveTool(.slice)
                drag(s.activeTool, s, from: .zero, to: CGPoint(x: Double(size.width), y: Double(size.height)))
                #expect(s.document.slices.count == 1)
                #expect(s.document.slices[0].rect == IntRect(size: size))

                s.setActiveTool(.ruler)
                drag(s.activeTool, s, from: .zero, to: CGPoint(x: 10, y: 5))
                #expect(s.rulerTool?.line != nil)
            }
        }
    }
}
