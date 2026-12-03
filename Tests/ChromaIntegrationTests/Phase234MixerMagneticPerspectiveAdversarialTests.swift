import ChromaCore
import ChromaIO
import ChromaRender
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for Mixer Brush, Magnetic Lasso and Perspective Crop:
/// positive output & 8/16/32-bit precision, all modes/depths, hostile targets, and worker/command interleavings.
@MainActor
@Suite(.serialized) struct Phase234MixerMagneticPerspectiveAdversarialTests {
    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                             size: IntSize = IntSize(width: 64, height: 64),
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

    private func strokeAndWait(_ tool: any Tool, _ s: EditorSession, from a: CGPoint, to b: CGPoint,
                               mods: ToolModifiers = []) async {
        tool.mouseDown(ToolEvent(location: a, modifiers: mods, timestamp: 0), s)
        if a != b {
            tool.mouseDragged(ToolEvent(location: b, modifiers: mods, timestamp: 0.02), s)
        }
        tool.mouseUp(ToolEvent(location: b, modifiers: mods, timestamp: 0.04), s)
        await waitUntil { !tool.hasPendingState }
    }

    // MARK: - Mixer Brush

    @Test func mixerBrush8_16_32BitDryWetCleanLoadPresetsAndSampleAllLayers() async throws {
        // Verify MixerBrushPreset round-trip.
        var opts = MixerBrushOptions()
        for preset in MixerBrushPreset.allCases where preset != .custom {
            opts.preset = preset
            #expect(opts.preset == preset)
        }

        let hdrRed = SIMD4<Float>(2.5003, 0.2507, 0.1253, 1.0)
        let preciseBlue = SIMD4<Float>(0.1003, 0.2007, 0.8003, 1.0)
        for depth in [BitDepth.eight, .sixteen, .thirtyTwo] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: depth, size: IntSize(width: 64, height: 64), app: app)
            let id = try #require(s.document.activeLayerID)
            let leftColor = depth == .thirtyTwo ? hdrRed : SIMD4<Float>(0.9, 0.1, 0.1, 1.0)
            let rightColor = depth == .thirtyTwo ? preciseBlue : SIMD4<Float>(0.1, 0.2, 0.9, 1.0)
            fillLayer(s, id, color: leftColor, rect: IntRect(x: 0, y: 0, width: 32, height: 64))
            fillLayer(s, id, color: rightColor, rect: IntRect(x: 32, y: 0, width: 32, height: 64))

            s.setActiveTool(.mixerBrush)
            app.toolOptions.paint.mixerBrush.brush.diameter = 12
            app.toolOptions.paint.mixerBrush.brush.hardness = 1
            app.toolOptions.paint.mixerBrush.brush.flow = 1
            app.toolOptions.paint.mixerBrush.brush.opacity = 1
            app.toolOptions.paint.mixerBrush.wet = 0
            app.toolOptions.paint.mixerBrush.load = 1
            app.toolOptions.paint.mixerBrush.mix = 0
            app.toolOptions.paint.mixerBrush.loadAfterStroke = false
            app.toolOptions.paint.mixerBrush.cleanAfterStroke = false
            app.toolOptions.paint.mixerBrush.sampleAllLayers = false

            let tool = s.activeTool
            // Option-click on left half to load HDR red (no history step).
            let hBeforeLoad = s.history.entries.count
            await strokeAndWait(tool, s, from: CGPoint(x: 16, y: 32), to: CGPoint(x: 16, y: 32), mods: .option)
            #expect(s.history.entries.count == hBeforeLoad, "Option-click load should not record history")

            // Dry stamp onto right half deposits the loaded pigment (preserving Float32 HDR at 32-bit!).
            await strokeAndWait(tool, s, from: CGPoint(x: 48, y: 32), to: CGPoint(x: 48, y: 32))
            #expect(s.history.current.name == "Mixer Brush Tool")
            let stamped = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 48, y: 32)))
            if depth == .thirtyTwo {
                #expect(abs(stamped.x - hdrRed.x) < 1e-4, "32-bit Mixer Brush Option-load lost HDR/Float32 R: \(stamped)")
                #expect(abs(stamped.y - hdrRed.y) < 1e-4, "32-bit Mixer Brush Option-load lost Float32 G: \(stamped)")
            } else {
                #expect(stamped.x > 0.8 && stamped.z < 0.25, "Dry stamp should deposit loaded red: \(stamped)")
            }

            // Clean brush via menu helper empties pigment; dry stroke deposits nothing!
            PaintTools.setMixerBrushLoad(in: s, clean: true)
            let hClean = s.history.entries.count
            await strokeAndWait(tool, s, from: CGPoint(x: 48, y: 10), to: CGPoint(x: 48, y: 10))
            #expect(s.history.entries.count == hClean, "Clean dry Mixer Brush should not modify pixels")

            // Clean brush with wet=1, mix=1 drags from left red into right blue -> picks up red and smears!
            app.toolOptions.paint.mixerBrush.wet = 1
            app.toolOptions.paint.mixerBrush.load = 0
            app.toolOptions.paint.mixerBrush.mix = 1
            app.toolOptions.paint.mixerBrush.cleanAfterStroke = true
            await strokeAndWait(tool, s, from: CGPoint(x: 24, y: 50), to: CGPoint(x: 42, y: 50))
            let smeared = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 40, y: 50)))
            #expect(smeared.x > rightColor.x + 0.15, "Wet clean Mixer Brush should pull red across boundary: \(smeared)")

            // Sample All Layers on a transparent upper layer picks up lower layer's color (and HDR at 32-bit).
            s.newLayer()
            let upperID = try #require(s.document.activeLayerID)
            app.toolOptions.paint.mixerBrush.sampleAllLayers = true
            app.toolOptions.paint.mixerBrush.wet = 0
            app.toolOptions.paint.mixerBrush.load = 1
            app.toolOptions.paint.mixerBrush.mix = 0
            app.toolOptions.paint.mixerBrush.loadAfterStroke = false
            await strokeAndWait(tool, s, from: CGPoint(x: 16, y: 16), to: CGPoint(x: 16, y: 16), mods: .option)
            await strokeAndWait(tool, s, from: CGPoint(x: 48, y: 16), to: CGPoint(x: 48, y: 16))
            let upperPx = try #require(s.document.layer(upperID)?.raster?.pixel(atDocument: IntPoint(x: 48, y: 16)))
            if depth == .thirtyTwo {
                #expect(abs(upperPx.x - hdrRed.x) < 1e-3, "32-bit Mixer Brush Sample All Layers lost HDR R: \(upperPx)")
            } else {
                #expect(upperPx.x > 0.8 && upperPx.w > 0.9)
            }
        }
    }

    @Test func mixerBrushInterleavingsQueuedStrokesTwoSessionsQuickOpacityAndHostileTargets() async throws {
        let app = AppModel()
        let s1 = try makeSession(size: IntSize(width: 64, height: 64), app: app)
        let s2 = try makeSession(size: IntSize(width: 64, height: 64), app: app)
        let id1 = try #require(s1.document.activeLayerID)
        let id2 = try #require(s2.document.activeLayerID)
        fillLayer(s1, id1, color: SIMD4(1, 0, 0, 1))
        fillLayer(s2, id2, color: SIMD4(0, 0, 1, 1))

        s1.setActiveTool(.mixerBrush)
        app.foregroundColor = RGBA(r: 0, g: 1, b: 0)
        app.toolOptions.paint.mixerBrush.brush.diameter = 10
        app.toolOptions.paint.mixerBrush.brush.hardness = 1
        app.toolOptions.paint.mixerBrush.wet = 0
        app.toolOptions.paint.mixerBrush.load = 1
        app.toolOptions.paint.mixerBrush.mix = 0
        app.toolOptions.paint.mixerBrush.loadAfterStroke = false
        app.toolOptions.paint.mixerBrush.cleanAfterStroke = false

        // Option-load red in s1; s2 must keep its own independent foreground load (green), not s1's red!
        await strokeAndWait(s1.activeTool, s1, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10), mods: .option)
        await strokeAndWait(s2.activeTool, s2, from: CGPoint(x: 32, y: 32), to: CGPoint(x: 32, y: 32))
        let s2Px = try #require(s2.document.layer(id2)?.raster?.pixel(atDocument: IntPoint(x: 32, y: 32)))
        #expect(s2Px.y > 0.8 && s2Px.x < 0.2, "Session 2 Mixer Brush load leaked from Session 1: \(s2Px)")

        // A stroke over matching pixels still reloads or cleans the brush.
        let noOpHistory = s1.history.entries.count
        app.toolOptions.paint.mixerBrush.loadAfterStroke = true
        await strokeAndWait(s1.activeTool, s1, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10))
        let loaded = PaintTools.mixerBrushLoad(in: s1)?.color(foreground: app.foregroundColor)
        #expect((loaded?.g ?? 0) > 0.8, "Expected foreground green reload after stroke, got \(String(describing: loaded))")
        #expect(s1.history.entries.count == noOpHistory)
        app.toolOptions.paint.mixerBrush.loadAfterStroke = false
        await strokeAndWait(s1.activeTool, s1, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10), mods: .option)
        app.toolOptions.paint.mixerBrush.cleanAfterStroke = true
        await strokeAndWait(s1.activeTool, s1, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10))
        #expect(PaintTools.mixerBrushLoad(in: s1)?.color(foreground: app.foregroundColor).a == 0)
        #expect(s1.history.entries.count == noOpHistory)
        app.toolOptions.paint.mixerBrush.loadAfterStroke = true
        app.toolOptions.paint.mixerBrush.cleanAfterStroke = false

        // Now explicitly reload foreground green, then queue TWO released strokes + immediate command (`newLayer`)!
        PaintTools.setMixerBrushLoad(in: s1, clean: false)
        let m1 = s1.activeTool
        let hBefore = s1.history.entries.count
        m1.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s1)
        m1.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 20)), s1)
        m1.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 20)), s1)
        m1.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 45)), s1)
        m1.mouseUp(ToolEvent(location: CGPoint(x: 20, y: 45)), s1)
        s1.newLayer()
        #expect(!m1.hasPendingState)
        #expect(s1.history.entries.count == hBefore + 3, "Both released Mixer Brush strokes + New Layer must commit in order")

        // Undo preserves redo when cancelling an in-progress Mixer Brush stroke under pointer.
        s1.undo() // undo New Layer -> redo stack now has "New Layer"
        #expect(s1.history.canRedo)
        m1.mouseDown(ToolEvent(location: CGPoint(x: 30, y: 30)), s1)
        m1.mouseDragged(ToolEvent(location: CGPoint(x: 35, y: 30)), s1)
        #expect(m1.hasPendingState)
        s1.redo()
        #expect(!m1.hasPendingState)
        #expect(s1.history.current.name == "New Layer")

        // Mixer Brush digit shortcuts adjust Flow.
        s1.options.paint.mixerBrush.brush.opacity = 1
        s1.options.paint.mixerBrush.brush.flow = 1
        s1.setQuickOpacity(0.5)
        #expect(abs(s1.options.paint.mixerBrush.brush.flow - 0.5) < 0.01)
        #expect(s1.options.paint.mixerBrush.brush.opacity == 1.0)
        #expect(s1.statusMessage == "Flow 50%")
        s1.options.paint.mixerBrush.brush.flow = 1

        // Option-click outside canvas shows message & doesn't mutate history.
        s1.statusMessage = nil
        let hOut = s1.history.entries.count
        m1.mouseDown(ToolEvent(location: CGPoint(x: -10, y: -10), modifiers: .option), s1)
        m1.mouseUp(ToolEvent(location: CGPoint(x: -10, y: -10), modifiers: .option), s1)
        #expect(s1.history.entries.count == hOut)
        #expect(s1.statusMessage != nil)

        // Hostile targets: locked pixels, transparency lock, mask target, and Option-click outside selection.
        s1.setLocks(s1.document.activeLayerID!, .pixels)
        let hLocked = s1.history.entries.count
        await strokeAndWait(m1, s1, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 20, y: 10))
        #expect(s1.history.entries.count == hLocked)

        // Transparency lock keeps alpha == 0 pixels transparent on the new empty layer.
        s1.setLocks(s1.document.activeLayerID!, .transparency)
        await strokeAndWait(m1, s1, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 30, y: 30))
        let clearLocked = try #require(s1.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 30, y: 30)))
        #expect(clearLocked.w == 0, "Transparency lock must prevent Mixer Brush painting onto alpha=0 pixels")

        s1.setLocks(s1.document.activeLayerID!, [])
        s1.addMask(s1.document.activeLayerID!, .revealAll)
        s1.paintTarget = .mask
        app.foregroundColor = RGBA(r: 0, g: 0, b: 0)
        app.toolOptions.paint.mixerBrush.loadAfterStroke = true
        await strokeAndWait(m1, s1, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 30, y: 30))
        let maskVal = try #require(s1.document.activeLayer?.mask?.value(atDocument: IntPoint(x: 30, y: 30)))
        #expect(maskVal < 200, "Mixer Brush should paint into a layer mask when paintTarget == .mask (got \(maskVal))")

        // Option-click load while a selection EXCLUDES the clicked pixel must still sample that pixel!
        let s3 = try makeSession(size: IntSize(width: 64, height: 64), app: app)
        let id3 = try #require(s3.document.activeLayerID)
        fillLayer(s3, id3, color: SIMD4(1, 0, 0, 1), rect: IntRect(x: 0, y: 0, width: 32, height: 64))
        fillLayer(s3, id3, color: SIMD4(0, 0, 1, 1), rect: IntRect(x: 32, y: 0, width: 32, height: 64))
        s3.setSelection(Selection(rect: IntRect(x: 32, y: 0, width: 32, height: 64), canvas: s3.document.size), name: "RightOnly")
        s3.setActiveTool(.mixerBrush)
        app.toolOptions.paint.mixerBrush.wet = 0
        app.toolOptions.paint.mixerBrush.load = 1
        app.toolOptions.paint.mixerBrush.mix = 0
        app.toolOptions.paint.mixerBrush.loadAfterStroke = false
        app.toolOptions.paint.mixerBrush.cleanAfterStroke = false
        app.foregroundColor = RGBA(r: 0, g: 1, b: 0)
        let m3 = s3.activeTool
        await strokeAndWait(m3, s3, from: CGPoint(x: 16, y: 32), to: CGPoint(x: 16, y: 32), mods: .option)
        await strokeAndWait(m3, s3, from: CGPoint(x: 48, y: 32), to: CGPoint(x: 48, y: 32))
        let p3 = try #require(s3.document.layer(id3)?.raster?.pixel(atDocument: IntPoint(x: 48, y: 32)))
        #expect(p3.x > 0.8 && p3.y < 0.2, "Option-click load outside selection should load red (got \(p3))")
    }

    // MARK: - Magnetic Lasso

    @Test func magneticLassoTracesEdgeSupportsModesOptionFreehandDeleteAndCMYK() async throws {
        for (mode, depth) in [(ColorMode.rgb, BitDepth.eight), (.rgb, .thirtyTwo), (.cmyk, .eight), (.cmyk, .sixteen), (.bitmap, .one)] {
            let app = AppModel()
            let s = try makeSession(mode: mode, depth: depth, size: IntSize(width: 80, height: 80), background: .white, app: app)
            // Create a crisp vertical edge at x = 40 (left black, right white).
            if mode == .cmyk {
                let id = try #require(s.document.activeLayerID)
                let format = try #require(s.document.inkFormat)
                s.perform("Black Left") { d in
                    d.updateLayer(id) { l in
                        l.withInks { r in
                            r.edit(IntRect(x: 0, y: 0, width: 40, height: 80)) { _, _ in CMYKSample.black(format) }
                        }
                    }
                }
            } else {
                fillLayer(s, try #require(s.document.activeLayerID), color: SIMD4(0, 0, 0, 1),
                          rect: IntRect(x: 0, y: 0, width: 40, height: 80))
            }

            s.setActiveTool(.magneticLasso)
            app.toolOptions.selection.mode = .replace
            app.toolOptions.selection.magneticWidth = 12
            app.toolOptions.selection.magneticContrast = 0.1
            app.toolOptions.selection.magneticFrequency = 57
            let lasso = s.activeTool

            // Click outside canvas does nothing.
            lasso.mouseDown(ToolEvent(location: CGPoint(x: -5, y: 10)), s)
            #expect(!lasso.hasPendingState)

            // Start on the edge (40, 10), move down slightly offset (43, 65) to let edge tracer snap to x=40, then close.
            lasso.mouseDown(ToolEvent(location: CGPoint(x: 40, y: 10)), s)
            lasso.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 10)), s)
            #expect(lasso.hasPendingState)
            lasso.mouseMoved(ToolEvent(location: CGPoint(x: 43, y: 65)), s)
            try? await Task.sleep(for: .milliseconds(80))
            lasso.mouseDown(ToolEvent(location: CGPoint(x: 43, y: 65)), s)
            lasso.mouseUp(ToolEvent(location: CGPoint(x: 43, y: 65)), s)
            lasso.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 65), modifiers: .option), s)
            lasso.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 65), modifiers: .option), s)
            lasso.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 40), modifiers: .option), s)
            lasso.mouseDragged(ToolEvent(location: CGPoint(x: 10, y: 20), modifiers: .option), s)
            lasso.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 10), modifiers: .option), s)
            #expect(lasso.keyDown(.return, modifiers: [], s))
            await waitUntil { !lasso.hasPendingState }

            let sel = try #require(s.document.selection, "Magnetic Lasso must create selection in \(mode)/\(depth)")
            #expect(sel.mask[25, 35] == 255, "Interior should be selected in \(mode)/\(depth)")
            #expect(sel.mask[60, 35] == 0, "Exterior should be unselected in \(mode)/\(depth)")
            #expect(s.history.current.name == "Magnetic Lasso")
        }
    }

    /// The pointer ends 6 px right of a vertical edge, where a straight line would leave a wedge of the far side selected.
    @Test(arguments: [(ColorMode.rgb, BitDepth.eight), (.rgb, .sixteen), (.grayscale, .sixteen), (.lab, .eight), (.lab, .sixteen)])
    func magneticLassoFollowsTheEdge(mode: ColorMode, depth: BitDepth) async throws {
        let app = AppModel()
        let s = try makeSession(mode: mode, depth: depth, size: IntSize(width: 80, height: 80), background: .white, app: app)
        fillLayer(s, try #require(s.document.activeLayerID), color: SIMD4(0, 0, 0, 1), rect: IntRect(x: 0, y: 0, width: 40, height: 80))
        s.setActiveTool(.magneticLasso)
        app.toolOptions.selection.mode = .replace
        app.toolOptions.selection.magneticWidth = 12
        app.toolOptions.selection.magneticContrast = 0.1
        let lasso = s.activeTool
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 40, y: 10)), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 10)), s)
        lasso.mouseMoved(ToolEvent(location: CGPoint(x: 46, y: 65)), s)
        func tracesEdge() -> Bool {
            lasso.overlay(s).contains {
                guard case .path(let path, .accent) = $0 else { return false }
                return Self.x(of: path, atY: 50) < 41.5
            }
        }
        await waitUntil(tracesEdge, timeout: .seconds(20))
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 46, y: 65)), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 46, y: 65)), s)
        for corner in [CGPoint(x: 10, y: 65), CGPoint(x: 10, y: 10)] {
            lasso.mouseDown(ToolEvent(location: corner, modifiers: .option), s)
            lasso.mouseUp(ToolEvent(location: corner, modifiers: .option), s)
        }
        #expect(lasso.keyDown(.return, modifiers: [], s))
        await waitUntil { !lasso.hasPendingState }
        let selection = try #require(s.document.selection, "\(s.statusMessage ?? "")")
        #expect(selection.mask[25, 50] == 255 && selection.mask[38, 50] == 255)
        #expect(selection.mask[42, 50] == 0, "the outline cut straight across")
    }

    private static func x(of path: CGPath, atY y: CGFloat) -> CGFloat {
        var points: [CGPoint] = []
        path.applyWithBlock { if $0.pointee.type != .closeSubpath { points.append($0.pointee.points[0]) } }
        return points.min { abs($0.y - y) < abs($1.y - y) }?.x ?? .infinity
    }

    @Test func magneticLassoDeleteAllAnchorsModesAndCommandUndoInterleavings() async throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 64, height: 64), app: app)
        s.setActiveTool(.magneticLasso)
        let lasso = s.activeTool

        // Add 2 anchors then Delete both -> hasPendingState returns to false!
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 40, y: 10)), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 40, y: 10)), s)
        #expect(lasso.keyDown(.delete, modifiers: [], s))
        #expect(lasso.hasPendingState)
        #expect(lasso.keyDown(.delete, modifiers: [], s))
        #expect(!lasso.hasPendingState)

        // Subtract mode (Option on first click) carves a hole out of an existing selection!
        s.selectAll()
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20), modifiers: .option), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 20, y: 20), modifiers: .option), s)
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 44, y: 20), modifiers: .option), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 44, y: 20), modifiers: .option), s)
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 44, y: 44), modifiers: .option), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 44, y: 44), modifiers: .option), s)
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 44), modifiers: .option), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 20, y: 44), modifiers: .option), s)
        #expect(lasso.keyDown(.return, modifiers: [], s))
        await waitUntil { !lasso.hasPendingState }
        #expect(s.document.selection?.mask[32, 32] == 0, "Subtract mode must carve out center")
        #expect(s.document.selection?.mask[5, 5] == 255, "Subtract mode must keep outside selected")
        s.deselect()

        // Open unclosed Magnetic Lasso + command (`newLayer`) -> discards open lasso without committing a selection.
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 10)), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 10)), s)
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 50)), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 50)), s)
        s.newLayer()
        #expect(!lasso.hasPendingState)
        #expect(s.document.selection == nil)

        // Undo while open cancels lasso without undoing New Layer; Redo preserves redo!
        s.undo() // undo New Layer -> canRedo == true
        #expect(s.history.canRedo)
        lasso.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        lasso.mouseUp(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        s.redo()
        #expect(!lasso.hasPendingState)
        #expect(s.history.current.name == "New Layer")

        // Released large feathered Magnetic Lasso (runs on SelectionEditQueue worker) + immediate command -> lands before command!
        let large = try makeSession(size: IntSize(width: 300, height: 300), app: app)
        large.setActiveTool(.magneticLasso)
        app.toolOptions.selection.feather = 20
        let lTool = large.activeTool
        lTool.mouseDown(ToolEvent(location: CGPoint(x: 50, y: 50)), large)
        lTool.mouseUp(ToolEvent(location: CGPoint(x: 50, y: 50)), large)
        lTool.mouseDown(ToolEvent(location: CGPoint(x: 200, y: 50), modifiers: .option), large)
        lTool.mouseUp(ToolEvent(location: CGPoint(x: 200, y: 50), modifiers: .option), large)
        lTool.mouseDown(ToolEvent(location: CGPoint(x: 200, y: 200), modifiers: .option), large)
        lTool.mouseUp(ToolEvent(location: CGPoint(x: 200, y: 200), modifiers: .option), large)
        #expect(lTool.keyDown(.return, modifiers: [], large))
        let hBefore = large.history.entries.count
        large.newLayer()
        #expect(!lTool.hasPendingState)
        #expect(large.document.selection != nil, "Released Magnetic Lasso selection must land before command")
        #expect(large.history.entries.count == hBefore + 2)
    }

    // MARK: - Perspective Crop

    @Test func perspectiveCropFourCornersTrapezoidNonConvexRejectionAndAllAnnotations() async throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 100, height: 100), app: app)
        let bgID = try #require(s.document.activeLayerID)
        fillLayer(s, bgID, color: SIMD4(1, 0, 0, 1), rect: IntRect(x: 0, y: 0, width: 50, height: 100))
        fillLayer(s, bgID, color: SIMD4(0, 0, 1, 1), rect: IntRect(x: 50, y: 0, width: 50, height: 100))
        s.addMask(bgID, .revealAll)
        s.addGuide(.vertical, at: 50)
        s.perform("Add Annotations") { d in
            d.colorSamplers = [ColorSampler(at: CGPoint(x: 50.5, y: 50.5)), ColorSampler(at: CGPoint(x: 2.5, y: 2.5))]
            d.slices = [Slice(rect: IntRect(x: 20, y: 20, width: 60, height: 60), name: "Mid")]
            d.editPath(VectorPath(name: "WP", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 30, y: 30)), PathAnchor(CGPoint(x: 70, y: 70))], isClosed: false)]))
            d.selection = Selection(rect: IntRect(x: 20, y: 20, width: 60, height: 60), canvas: d.size)
        }
        s.addAdjustmentLayer(.invert)

        s.setActiveTool(.perspectiveCrop)
        app.toolOptions.selection.perspectiveWidth = 40
        app.toolOptions.selection.perspectiveHeight = 40
        app.toolOptions.selection.perspectiveResolution = 144
        let tool = s.activeTool

        let corners = [CGPoint(x: 25, y: 15), CGPoint(x: 75, y: 15), CGPoint(x: 90, y: 85), CGPoint(x: 10, y: 85)]
        for c in corners {
            tool.mouseDown(ToolEvent(location: c), s)
            tool.mouseUp(ToolEvent(location: c), s)
        }
        #expect(tool.hasPendingState)

        // Try dragging top-left corner across the bottom-right corner (non-convex/bowtie) -> must stay convex!
        tool.mouseDown(ToolEvent(location: corners[0]), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 95, y: 95)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 95, y: 95)), s)

        #expect(tool.keyDown(.return, modifiers: [], s))
        await waitUntil { !tool.hasPendingState }
        #expect(s.document.size == IntSize(width: 40, height: 40))
        #expect(s.document.resolution == 144)
        #expect(s.history.current.name == "Perspective Crop")

        let r = try #require(s.document.layer(bgID)?.raster)
        #expect(r.pixel(atDocument: IntPoint(x: 5, y: 20)).x > 0.8)
        #expect(r.pixel(atDocument: IntPoint(x: 35, y: 20)).z > 0.8)
        #expect(s.document.layers.contains { $0.kind == .adjustment })
        #expect(s.document.colorSamplers.count == 1)
        #expect(s.document.slices.count == 1)
        #expect(IntRect(size: IntSize(width: 40, height: 40)).contains(s.document.slices[0].rect))
        #expect(s.document.workPath == nil && s.document.paths.isEmpty)
        #expect(s.statusMessage?.contains("Cleared paths") == true)
    }

    @Test func perspectiveCropLargeAsyncWorkerReleaseCommandAndUndoInterleavings() async throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 300, height: 300), app: app)
        s.setActiveTool(.perspectiveCrop)
        app.toolOptions.selection.perspectiveWidth = 100
        app.toolOptions.selection.perspectiveHeight = 100
        app.toolOptions.selection.perspectiveResolution = 0
        let tool = s.activeTool

        // 1. Unsubmitted frame + command (`newLayer`) -> frame discarded, document size unchanged.
        tool.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 220, y: 220)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 220, y: 220)), s)
        #expect(tool.hasPendingState)
        s.newLayer()
        #expect(!tool.hasPendingState)
        #expect(s.document.size == IntSize(width: 300, height: 300))

        // 2. Submitted frame (Return) + immediate command -> released crop MUST finish and commit before command!
        tool.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 220, y: 220)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 220, y: 220)), s)
        #expect(tool.keyDown(.return, modifiers: [], s))
        s.newLayer()
        #expect(!tool.hasPendingState)
        #expect(s.document.size == IntSize(width: 100, height: 100))
        #expect(s.history.current.name == "New Layer")

        // 3. Undo to restore 300x300 (creating redo stack), submit another crop, immediately call redo -> cancels crop & redoes!
        s.undo() // undo New Layer
        s.undo() // undo Perspective Crop -> back to 300x300, redo is Perspective Crop
        #expect(s.document.size == IntSize(width: 300, height: 300))
        app.toolOptions.selection.perspectiveWidth = 50
        app.toolOptions.selection.perspectiveHeight = 50
        tool.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 200, y: 200)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 200, y: 200)), s)
        #expect(tool.keyDown(.return, modifiers: [], s))
        s.redo()
        #expect(!tool.hasPendingState)
        #expect(s.document.size == IntSize(width: 100, height: 100))
    }

    @Test func perspectiveCropCounterClockwiseInvalidDimensionsAndTiny1x1() async throws {
        // 1. Placing 4 corners counter-clockwise produces a valid crop without hanging.
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 64, height: 64), app: app)
        s.setActiveTool(.perspectiveCrop)
        app.toolOptions.selection.perspectiveWidth = 0
        app.toolOptions.selection.perspectiveHeight = 0
        let tool = s.activeTool
        for c in [CGPoint(x: 10, y: 10), CGPoint(x: 10, y: 50), CGPoint(x: 50, y: 50), CGPoint(x: 50, y: 10)] {
            tool.mouseDown(ToolEvent(location: c), s)
            tool.mouseUp(ToolEvent(location: c), s)
        }
        #expect(tool.keyDown(.return, modifiers: [], s))
        await waitUntil { !tool.hasPendingState }
        #expect(s.document.size == IntSize(width: 40, height: 40))

        // 2. Invalid negative / NaN / oversized width or height refuses cleanly with a message.
        app.toolOptions.selection.perspectiveWidth = -10
        app.toolOptions.selection.perspectiveHeight = .nan
        tool.mouseDown(ToolEvent(location: CGPoint(x: 5, y: 5)), s)
        tool.mouseDragged(ToolEvent(location: CGPoint(x: 30, y: 30)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 30, y: 30)), s)
        s.statusMessage = nil
        #expect(tool.keyDown(.return, modifiers: [], s))
        #expect(s.statusMessage != nil)
        #expect(s.document.size == IntSize(width: 40, height: 40))
        #expect(tool.keyDown(.escape, modifiers: [], s))
        #expect(!tool.hasPendingState)

        // 3. 1x1 document (at zoom 10 so drag exceeds 3 pt threshold).
        let tiny = try makeSession(size: IntSize(width: 1, height: 1), app: app)
        tiny.viewport.zoom = 10
        app.toolOptions.selection.perspectiveWidth = 0
        app.toolOptions.selection.perspectiveHeight = 0
        tiny.setActiveTool(.perspectiveCrop)
        let tTool = tiny.activeTool
        tTool.mouseDown(ToolEvent(location: CGPoint(x: 0, y: 0)), tiny)
        tTool.mouseDragged(ToolEvent(location: CGPoint(x: 1, y: 1)), tiny)
        tTool.mouseUp(ToolEvent(location: CGPoint(x: 1, y: 1)), tiny)
        #expect(tTool.keyDown(.return, modifiers: [], tiny))
        #expect(!tTool.hasPendingState)
        #expect(tiny.document.size == IntSize(width: 1, height: 1))
    }
}
