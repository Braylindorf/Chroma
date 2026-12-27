import ChromaCore
import ChromaIO
import ChromaRender
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Independent adversarial tests for the six phase-1 paint/retouch tools:
/// Healing Brush, Red Eye, Pattern Stamp, Color Replacement, Background Eraser and Magic Eraser.
/// Tests 8/16/32-bit pixel exactness (no Float16 rounding at 32-bit), all color modes & depths,
/// hostile targets (locks, hidden, non-pixel, masks, offset layers, selections, 1x1/odd sizes, extreme brushes),
/// and worker interleavings (released work landing before commands/saves/tool switches/paintTarget switches;
/// undo/redo cancelling unfinished work and keeping redo).
@MainActor
@Suite(.serialized) struct Phase1PaintAdversarialTests {
    static let sixPaintTools: [ToolID] = [
        .healingBrush, .redEye, .patternStamp, .colorReplacement, .backgroundEraser, .magicEraser,
    ]

    private func makeSession(mode: ColorMode = .rgb, depth: BitDepth = .eight,
                             size: IntSize = IntSize(width: 64, height: 64),
                             background: BackgroundContents = .white,
                             app: AppModel = AppModel()) throws -> EditorSession {
        app.openWindow = nil
        if mode == .cmyk {
            return try app.createInkDocument(NewDocumentSpec(name: "CMYK", size: size, background: background,
                                                             colorMode: .cmyk, bitDepth: depth),
                                             profile: .generic())
        }
        return app.createDocument(NewDocumentSpec(name: "Doc", size: size, background: background,
                                                  colorMode: mode, bitDepth: depth))
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        _ = await eventually(within: 90, condition)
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

    private func paintAndWait(_ tool: any Tool, _ s: EditorSession, from a: CGPoint, to b: CGPoint,
                              mods: ToolModifiers = []) async {
        tool.mouseDown(ToolEvent(location: a, modifiers: mods, timestamp: 0), s)
        if a != b {
            tool.mouseDragged(ToolEvent(location: b, modifiers: mods, timestamp: 0.02), s)
        }
        tool.mouseUp(ToolEvent(location: b, modifiers: mods, timestamp: 0.04), s)
        await waitUntil { !tool.hasPendingState }
    }

    @Test(arguments: [ToolID.patternStamp, .mixerBrush], [false, true])
    func disclosureSavesReleasedStrokesButDropsTheHeldStroke(tool: ToolID, expand: Bool) throws {
        let layer = Layer.pixels("Paint", format: .rgba8)
        let group = Layer.group("Folder")
        var doc = Document(size: IntSize(width: 64, height: 64), layers: [layer, group])
        doc.setActiveLayer(layer.id)
        let s = EditorSession(document: doc, name: "Paint", app: AppModel())
        s.setActiveTool(tool)
        if expand { s.setGroupExpanded(group.id, false) }
        s.options.paint.patternStamp = BrushSettings(diameter: 10, hardness: 1)
        s.options.paint.patternStampAligned = false
        s.options.paint.mixerBrush.brush = BrushSettings(diameter: 10, hardness: 1)
        let first = ToolEvent(location: CGPoint(x: 12, y: 12))
        let second = ToolEvent(location: CGPoint(x: 32, y: 12))
        let held = ToolEvent(location: CGPoint(x: 52, y: 12))
        for event in [first, second] {
            s.activeTool.mouseDown(event, s)
            s.activeTool.mouseUp(event, s)
        }
        s.activeTool.mouseDown(held, s)
        try #require(s.activeTool.hasPendingState)
        s.setGroupExpanded(group.id, expand)
        #expect(!s.activeTool.hasPendingState)
        s.activeTool.mouseUp(held, s)
        s.endPendingToolEdits()
        try #require(s.history.entries.count == 3)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentIO.writeNative(s.document, to: url)
        let reopened = try DocumentIO.read(from: url)
        let raster = try #require(reopened.activeLayer?.raster)
        #expect(raster.pixel(atDocument: first.pixel).w > 0)
        #expect(raster.pixel(atDocument: second.pixel).w > 0)
        #expect(raster.pixel(atDocument: held.pixel).w == 0)
        s.undo()
        let previous = try #require(s.document.activeLayer?.raster)
        #expect(previous.pixel(atDocument: first.pixel).w > 0 && previous.pixel(atDocument: second.pixel).w == 0)
        s.undo()
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: first.pixel).w == 0)
    }

    @Test(arguments: [false, true])
    func disclosureKeepsReleasedAreaRetouch(mask: Bool) throws {
        let size = IntSize(width: 64, height: 64)
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 64, height: 64, fill: .white), format: .rgba8)
        if mask { layer.mask = LayerMask(size: size, fill: 255) }
        let group = Layer.group("Folder")
        var doc = Document(size: size, layers: [layer, group])
        doc.setActiveLayer(layer.id)
        let s = EditorSession(document: doc, name: "Erase", app: AppModel())
        s.setActiveTool(.magicEraser)
        if mask { s.paintTarget = .mask }
        s.options.paint.magicEraserOpacity = 1
        let event = ToolEvent(location: CGPoint(x: 12, y: 12))
        s.activeTool.mouseDown(event, s)
        s.activeTool.mouseUp(event, s)
        try #require(s.activeTool.hasPendingState)
        s.setGroupExpanded(group.id, false)
        #expect(!s.activeTool.hasPendingState && s.history.entries.count == 2)
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: event.pixel).w == (mask ? 1 : 0))
        if mask { #expect(s.document.activeLayer?.mask?.value(atDocument: event.pixel) == 0) }
        s.undo()
        #expect(s.document.activeLayer?.raster?.pixel(atDocument: event.pixel).w == 1)
        if mask { #expect(s.document.activeLayer?.mask?.value(atDocument: event.pixel) == 255) }
    }

    // MARK: - Positive pixel exactness at 8, 16 and 32-bit (no Float16 rounding at 32-bit!)

    @Test func healingBrush8_16_32BitPrecisionAlignedAndSampleAllLayers() async throws {
        // Without Option-click source, Healing Brush refuses with message and 0 history steps.
        let app0 = AppModel()
        let s0 = try makeSession(app: app0)
        s0.setActiveTool(.healingBrush)
        let hb0 = s0.activeTool
        let h0 = s0.history.entries.count
        await paintAndWait(hb0, s0, from: CGPoint(x: 30, y: 30), to: CGPoint(x: 30, y: 30))
        #expect(s0.history.entries.count == h0)
        #expect(s0.statusMessage?.contains("Option-click") == true)

        // 8-bit, 16-bit and 32-bit exactness (Replace & Normal, active layer & Sample All Layers).
        let preciseDonor = SIMD4<Float>(0.5003, 0.3333, 2.1234, 1.0)
        let preciseDest = SIMD4<Float>(0.1003, 0.2007, 0.3009, 1.0)
        for depth in [BitDepth.eight, .sixteen, .thirtyTwo] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: depth, size: IntSize(width: 64, height: 64), app: app)
            let id = try #require(s.document.activeLayerID)
            fillLayer(s, id, color: depth == .thirtyTwo ? preciseDest : SIMD4(0.1, 0.2, 0.3, 1.0))
            fillLayer(s, id, color: depth == .thirtyTwo ? preciseDonor : SIMD4(0.5, 0.33, 0.8, 1.0),
                      rect: IntRect(x: 0, y: 0, width: 24, height: 24))

            s.setActiveTool(.healingBrush)
            app.toolOptions.paint.healingBrush.diameter = 10
            app.toolOptions.paint.healingBrush.hardness = 1
            app.toolOptions.paint.healingBrushMode = .replace
            app.toolOptions.paint.healingBrushAligned = true
            app.toolOptions.paint.healingBrushSampleAllLayers = false
            let tool = s.activeTool

            // Option-click source at (12, 12), paint at (44, 44).
            tool.mouseDown(ToolEvent(location: CGPoint(x: 12, y: 12), modifiers: .option), s)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 12, y: 12), modifiers: .option), s)
            await paintAndWait(tool, s, from: CGPoint(x: 44, y: 44), to: CGPoint(x: 44, y: 44))
            #expect(s.history.current.name == "Healing Brush Tool")

            let p = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 44, y: 44)))
            if depth == .thirtyTwo {
                #expect(abs(p.x - preciseDonor.x) < 1e-5, "32-bit Healing Brush Replace rounded R: \(p.x)")
                #expect(abs(p.z - preciseDonor.z) < 1e-4, "32-bit Healing Brush Replace rounded/clamped HDR B: \(p.z)")
            } else {
                #expect(abs(p.x - 0.5) < 0.02)
                #expect(abs(p.z - 0.8) < 0.02)
            }

            // Sample All Layers on a transparent upper layer at 32-bit must also preserve Float32!
            if depth == .thirtyTwo {
                s.newLayer()
                let upper = try #require(s.document.activeLayerID)
                app.toolOptions.paint.healingBrushSampleAllLayers = true
                app.toolOptions.paint.healingBrushMode = .replace
                tool.mouseDown(ToolEvent(location: CGPoint(x: 12, y: 12), modifiers: .option), s)
                tool.mouseUp(ToolEvent(location: CGPoint(x: 12, y: 12), modifiers: .option), s)
                await paintAndWait(tool, s, from: CGPoint(x: 44, y: 12), to: CGPoint(x: 44, y: 12))
                let mergedPx = try #require(s.document.layer(upper)?.raster?.pixel(atDocument: IntPoint(x: 44, y: 12)))
                #expect(abs(mergedPx.x - preciseDonor.x) < 1e-4, "32-bit Healing Brush Sample All Layers rounded R: \(mergedPx.x)")
                #expect(abs(mergedPx.z - preciseDonor.z) < 1e-3, "32-bit Healing Brush Sample All Layers lost HDR B: \(mergedPx.z)")
            }
        }
    }

    @Test func redEye8_16_32BitDarkensPupilPreservesCatchlightAndIgnoresNonRed() async throws {
        for depth in [BitDepth.eight, .sixteen, .thirtyTwo] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: depth, size: IntSize(width: 64, height: 64), app: app)
            let id = try #require(s.document.activeLayerID)
            let skin = depth == .thirtyTwo ? SIMD4<Float>(0.5003, 0.4507, 0.4009, 1.0) : SIMD4<Float>(0.5, 0.45, 0.4, 1.0)
            let pupilRed = depth == .thirtyTwo ? SIMD4<Float>(1.4003, 0.1007, 0.1007, 1.0) : SIMD4<Float>(0.9, 0.1, 0.1, 1.0)
            fillLayer(s, id, color: skin)
            fillLayer(s, id, color: pupilRed, rect: IntRect(x: 26, y: 26, width: 12, height: 12))
            // Neutral white catchlight inside the pupil.
            fillLayer(s, id, color: SIMD4(1, 1, 1, 1), rect: IntRect(x: 31, y: 31, width: 2, height: 2))

            s.setActiveTool(.redEye)
            let tool = s.activeTool

            // Click on non-red area -> no history step, status message.
            let histBefore = s.history.entries.count
            s.statusMessage = nil
            await paintAndWait(tool, s, from: CGPoint(x: 5, y: 5), to: CGPoint(x: 5, y: 5))
            #expect(s.history.entries.count == histBefore)
            #expect(s.statusMessage?.contains("No red pupil") == true)

            // Drag box around the pupil.
            await paintAndWait(tool, s, from: CGPoint(x: 22, y: 22), to: CGPoint(x: 42, y: 42))
            #expect(s.history.current.name == "Red Eye Tool")
            let raster = try #require(s.document.layer(id)?.raster)
            let fixedPupil = raster.pixel(atDocument: IntPoint(x: 28, y: 28))
            let catchlight = raster.pixel(atDocument: IntPoint(x: 31, y: 31))
            let untouchedSkin = raster.pixel(atDocument: IntPoint(x: 5, y: 5))
            #expect(fixedPupil.x < 0.4, "red pupil should be darkened & desaturated: \(fixedPupil)")
            #expect(abs(fixedPupil.x - fixedPupil.y) < 0.05, "red pupil should be neutral: \(fixedPupil)")
            #expect(catchlight.x > 0.98 && catchlight.y > 0.98 && catchlight.z > 0.98, "catchlight damaged: \(catchlight)")
            if depth == .thirtyTwo {
                #expect(untouchedSkin == skin, "32-bit untouched skin altered: \(untouchedSkin)")
            }
        }
    }

    @Test func patternStamp8_16_32BitAlignedUnalignedAnd32BitBackdropPrecision() async throws {
        // Use the built-in Checkerboard (16x16, dark 196 / light 244) without mutating shared UserDefaults.
        let pattern = try #require(PatternPresetStore.shared.selectedPattern)
        for depth in [BitDepth.eight, .sixteen, .thirtyTwo] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: depth, size: IntSize(width: 64, height: 64), app: app)
            let id = try #require(s.document.activeLayerID)
            let backdrop = depth == .thirtyTwo ? SIMD4<Float>(0.5003, 0.2507, 2.0005, 1.0) : SIMD4<Float>(0.2, 0.2, 0.2, 1.0)
            fillLayer(s, id, color: backdrop)

            s.setActiveTool(.patternStamp)
            app.toolOptions.paint.patternStamp.diameter = 12
            app.toolOptions.paint.patternStamp.hardness = 1
            app.toolOptions.paint.patternStamp.opacity = 0.5
            app.toolOptions.paint.patternStampAligned = true
            let tool = s.activeTool

            await paintAndWait(tool, s, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 20, y: 20))
            #expect(s.history.current.name == "Pattern Stamp Tool")
            let p = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 20, y: 20)))
            let pat = pattern.premultipliedPixel(atX: 20, y: 20)
            let expected = pat * 0.5 + backdrop * 0.5
            if depth == .thirtyTwo {
                #expect(abs(p.x - expected.x) < 1e-5, "32-bit Pattern Stamp rounded R: got \(p.x) expected \(expected.x)")
                #expect(abs(p.z - expected.z) < 1e-4, "32-bit Pattern Stamp lost HDR B: got \(p.z) expected \(expected.z)")
            } else {
                #expect(abs(p.x - expected.x) < 0.02)
            }
        }
    }

    @Test func colorReplacement8_16_32BitRecolorsMatchedLeavesOtherColorsAndPreservesAlpha() async throws {
        for depth in [BitDepth.eight, .sixteen, .thirtyTwo] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: depth, size: IntSize(width: 64, height: 64), app: app)
            let id = try #require(s.document.activeLayerID)
            // Left half: semi-transparent red; right half: opaque blue.
            let redTarget = depth == .thirtyTwo ? SIMD4<Float>(0.8003 * 0.6, 0.1007 * 0.6, 0.1007 * 0.6, 0.6)
                : SIMD4<Float>(0.8 * 0.6, 0.1 * 0.6, 0.1 * 0.6, 0.6)
            let blueUnmatched = depth == .thirtyTwo ? SIMD4<Float>(0.1003, 0.2007, 0.9003, 1.0)
                : SIMD4<Float>(0.1, 0.2, 0.9, 1.0)
            fillLayer(s, id, color: redTarget, rect: IntRect(x: 0, y: 0, width: 32, height: 64))
            fillLayer(s, id, color: blueUnmatched, rect: IntRect(x: 32, y: 0, width: 32, height: 64))

            app.foregroundColor = RGBA(r: 0, g: 1, b: 0)
            s.setActiveTool(.colorReplacement)
            app.toolOptions.paint.colorReplacement.brush.diameter = 24
            app.toolOptions.paint.colorReplacement.brush.hardness = 1
            app.toolOptions.paint.colorReplacement.sampling = .once
            app.toolOptions.paint.colorReplacement.tolerance = 20
            app.toolOptions.paint.colorReplacementMode = .hue
            let tool = s.activeTool

            // Click on red near boundary (28, 32): should shift red -> green while preserving alpha 0.6 and leaving blue untouched!
            await paintAndWait(tool, s, from: CGPoint(x: 28, y: 32), to: CGPoint(x: 28, y: 32))
            #expect(s.history.current.name == "Color Replacement Tool")
            let raster = try #require(s.document.layer(id)?.raster)
            let replaced = raster.pixel(atDocument: IntPoint(x: 28, y: 32))
            let untouchedBlue = raster.pixel(atDocument: IntPoint(x: 35, y: 32))
            #expect(replaced.y > replaced.x, "red should have shifted toward green: \(replaced)")
            #expect(abs(replaced.w - 0.6) < 0.02, "alpha must be preserved: \(replaced.w)")
            if depth == .thirtyTwo {
                #expect(untouchedBlue == blueUnmatched, "32-bit unmatched blue changed: \(untouchedBlue)")
            } else {
                #expect(untouchedBlue.z > 0.8 && untouchedBlue.y < 0.3)
            }
        }
    }

    @Test func backgroundEraserAndMagicEraser8_16_32BitExactnessProtectForegroundAndSampleAllLayers() async throws {
        // Background Eraser: erases red, protects blue foreground, 32-bit partial opacity preserves Float32!
        let appBE = AppModel()
        let sBE = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 64, height: 64), app: appBE)
        let idBE = try #require(sBE.document.activeLayerID)
        let exactRed = SIMD4<Float>(0.5003, 0.1007, 0.1007, 1.0)
        let exactBlue = SIMD4<Float>(0.1003, 0.2007, 0.9003, 1.0)
        fillLayer(sBE, idBE, color: exactRed, rect: IntRect(x: 0, y: 0, width: 32, height: 64))
        fillLayer(sBE, idBE, color: exactBlue, rect: IntRect(x: 32, y: 0, width: 32, height: 64))

        appBE.foregroundColor = RGBA(r: 0.1, g: 0.2, b: 0.9)
        sBE.setActiveTool(.backgroundEraser)
        appBE.toolOptions.paint.backgroundEraser.brush.diameter = 20
        appBE.toolOptions.paint.backgroundEraser.brush.hardness = 1
        appBE.toolOptions.paint.backgroundEraser.brush.opacity = 0.5
        appBE.toolOptions.paint.backgroundEraser.tolerance = 25
        appBE.toolOptions.paint.backgroundEraser.limits = .discontiguous
        appBE.toolOptions.paint.backgroundEraserProtectForeground = true
        await paintAndWait(sBE.activeTool, sBE, from: CGPoint(x: 28, y: 32), to: CGPoint(x: 28, y: 32))
        let rBE = try #require(sBE.document.layer(idBE)?.raster)
        let halfRed = rBE.pixel(atDocument: IntPoint(x: 28, y: 32))
        let keptBlue = rBE.pixel(atDocument: IntPoint(x: 34, y: 32))
        #expect(abs(halfRed.x - exactRed.x * 0.5) < 1e-5, "32-bit Background Eraser rounded R: \(halfRed.x)")
        #expect(abs(halfRed.w - 0.5) < 1e-5)
        #expect(keptBlue == exactBlue, "Protect Foreground failed to protect blue pixel: \(keptBlue)")

        // Magic Eraser at 32-bit: active layer partial opacity AND Sample All Layers exactness!
        let appME = AppModel()
        let sME = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 64, height: 64), app: appME)
        let idME = try #require(sME.document.activeLayerID)
        // Left half: 0.5003, right half: 0.5000 (difference 0.0003 < Float16 ULP 0.000488!).
        let left32 = SIMD4<Float>(0.5003, 0.2507, 0.1253, 1.0)
        let right32 = SIMD4<Float>(0.5000, 0.2507, 0.1253, 1.0)
        fillLayer(sME, idME, color: left32, rect: IntRect(x: 0, y: 0, width: 32, height: 64))
        fillLayer(sME, idME, color: right32, rect: IntRect(x: 32, y: 0, width: 32, height: 64))

        sME.setActiveTool(.magicEraser)
        appME.toolOptions.paint.magicEraserTolerance = 0
        appME.toolOptions.paint.magicEraserAntiAlias = false
        appME.toolOptions.paint.magicEraserContiguous = true
        appME.toolOptions.paint.magicEraserOpacity = 0.5
        appME.toolOptions.paint.magicEraserSampleAllLayers = false
        await paintAndWait(sME.activeTool, sME, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10))
        let rME = try #require(sME.document.layer(idME)?.raster)
        let erasedLeft = rME.pixel(atDocument: IntPoint(x: 10, y: 10))
        let untouchedRight = rME.pixel(atDocument: IntPoint(x: 40, y: 10))
        #expect(abs(erasedLeft.x - left32.x * 0.5) < 1e-5, "32-bit Magic Eraser rounded R: \(erasedLeft.x)")
        #expect(untouchedRight == right32, "32-bit Magic Eraser with tolerance 0 crossed a sub-Float16 boundary!")
    }

    // MARK: - Hostile targets: locks, hidden, non-pixel, masks, selections, offset, 1x1, extreme brushes

    @Test func hostileTargetsLocksHiddenNonPixelMasksSelectionsAndEdgeCases() async throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 48, height: 48), app: app)
        // Set Healing Brush source first so Healing Brush passes the source check when testing target gates.
        s.setActiveTool(.healingBrush)
        s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 4, y: 4), modifiers: .option), s)
        s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 4, y: 4), modifiers: .option), s)

        // Create non-pixel layers: group, adjustment, solidColor, text, shape.
        s.newGroup()
        let groupID = try #require(s.document.activeLayerID)
        s.addAdjustmentLayer(.invert)
        let adjID = try #require(s.document.activeLayerID)
        s.addSolidColorLayer(RGBA(r: 1, g: 0, b: 0))
        let solidID = try #require(s.document.activeLayerID)
        s.newLayer()
        let pixelID = try #require(s.document.activeLayerID)
        fillLayer(s, pixelID, color: SIMD4(0.9, 0.1, 0.1, 1.0))

        // 1. Non-pixel targets (group, adjustment, solidColor) refuse all 6 tools on .pixels target.
        for targetID in [groupID, adjID, solidID] {
            s.selectLayer(targetID)
            s.paintTarget = .pixels
            for toolID in Self.sixPaintTools {
                s.setActiveTool(toolID)
                let h = s.history.entries.count
                await paintAndWait(s.activeTool, s, from: CGPoint(x: 24, y: 24), to: CGPoint(x: 24, y: 24))
                #expect(s.history.entries.count == h, "\(toolID) edited non-pixel layer \(targetID)")
            }
        }

        // 2. Pixel lock refuses all 6 tools; hidden layer refuses all 6 tools.
        s.selectLayer(pixelID)
        s.setLocks(pixelID, [.pixels])
        for toolID in Self.sixPaintTools {
            s.setActiveTool(toolID)
            let h = s.history.entries.count
            await paintAndWait(s.activeTool, s, from: CGPoint(x: 24, y: 24), to: CGPoint(x: 24, y: 24))
            #expect(s.history.entries.count == h, "\(toolID) bypassed pixel lock")
        }
        s.setLocks(pixelID, [])
        s.setVisibility(pixelID, false)
        for toolID in Self.sixPaintTools {
            s.setActiveTool(toolID)
            let h = s.history.entries.count
            await paintAndWait(s.activeTool, s, from: CGPoint(x: 24, y: 24), to: CGPoint(x: 24, y: 24))
            #expect(s.history.entries.count == h, "\(toolID) painted on hidden layer")
        }
        s.setVisibility(pixelID, true)

        // 3. Transparency lock refuses Background Eraser & Magic Eraser.
        s.setLocks(pixelID, [.transparency])
        for toolID in [ToolID.backgroundEraser, .magicEraser] {
            s.setActiveTool(toolID)
            let h = s.history.entries.count
            s.statusMessage = nil
            await paintAndWait(s.activeTool, s, from: CGPoint(x: 24, y: 24), to: CGPoint(x: 24, y: 24))
            #expect(s.history.entries.count == h, "\(toolID) bypassed transparency lock")
            #expect(s.statusMessage?.contains("transparency") == true)
        }
        s.setLocks(pixelID, [])

        // 4. Layer mask as paint target: Red Eye & Color Replacement refuse; Background Eraser, Magic Eraser,
        //    Pattern Stamp and Healing Brush edit the mask without touching layer pixels!
        s.addMask(pixelID, .revealAll)
        s.paintTarget = .mask
        for refused in [ToolID.redEye, .colorReplacement] {
            s.setActiveTool(refused)
            let h = s.history.entries.count
            s.statusMessage = nil
            await paintAndWait(s.activeTool, s, from: CGPoint(x: 24, y: 24), to: CGPoint(x: 24, y: 24))
            #expect(s.history.entries.count == h, "\(refused) should refuse mask target")
            #expect(s.statusMessage?.contains("pixel target") == true)
        }
        let revBeforeBE = s.document.layer(pixelID)?.mask?.revision
        s.setActiveTool(.backgroundEraser)
        app.toolOptions.paint.backgroundEraser.brush.diameter = 10
        app.toolOptions.paint.backgroundEraser.brush.opacity = 1
        await paintAndWait(s.activeTool, s, from: CGPoint(x: 24, y: 24), to: CGPoint(x: 24, y: 24))
        #expect(s.document.layer(pixelID)?.mask?.value(atDocument: IntPoint(x: 24, y: 24)) == 0,
                "Background Eraser should paint black into mask")
        #expect(s.document.layer(pixelID)?.mask?.revision != revBeforeBE)
        #expect(s.document.layer(pixelID)?.raster?.pixel(atDocument: IntPoint(x: 24, y: 24)).w == 1,
                "mask erase must leave layer pixels untouched")

        // Magic Eraser on mask darkens the rest of the white mask.
        s.setActiveTool(.magicEraser)
        app.toolOptions.paint.magicEraserOpacity = 1
        await paintAndWait(s.activeTool, s, from: CGPoint(x: 2, y: 2), to: CGPoint(x: 2, y: 2))
        #expect(s.document.layer(pixelID)?.mask?.value(atDocument: IntPoint(x: 2, y: 2)) == 0)

        // 5. Selection excluding click -> no changes, no history steps.
        s.paintTarget = .pixels
        s.setSelection(SelectionOps.rectangle(CGRect(x: 0, y: 0, width: 6, height: 6), canvas: s.document.size),
                       name: "Corner Selection")
        for toolID in Self.sixPaintTools {
            s.setActiveTool(toolID)
            let h = s.history.entries.count
            await paintAndWait(s.activeTool, s, from: CGPoint(x: 36, y: 36), to: CGPoint(x: 36, y: 36))
            #expect(s.history.entries.count == h, "\(toolID) edited outside selection")
        }

        // 6. Clicks completely outside canvas (beyond max brush radius) -> no crash, no history steps.
        s.deselect()
        for toolID in Self.sixPaintTools {
            s.setActiveTool(toolID)
            let h = s.history.entries.count
            await paintAndWait(s.activeTool, s, from: CGPoint(x: -100, y: -100), to: CGPoint(x: -90, y: -90))
            #expect(s.history.entries.count == h, "\(toolID) edited outside canvas")
        }

        // 7. Empty pixel layer + zero-size & huge (5000px) brush diameters do not crash.
        s.newLayer()
        for d in [0.0, 5000.0] {
            for toolID in [ToolID.healingBrush, .patternStamp, .colorReplacement, .backgroundEraser] {
                s.setActiveTool(toolID)
                let kp = try #require(EditorSession.brushKeyPath(for: toolID))
                app.toolOptions[keyPath: kp].diameter = d
                await paintAndWait(s.activeTool, s, from: CGPoint(x: 20, y: 20), to: CGPoint(x: 20, y: 20))
            }
        }
    }

    @Test func offsetLayersPatternAlignedModesColorReplacementSamplingAndMagicEraserMerged() async throws {
        let app = AppModel()
        let s = try makeSession(mode: .rgb, depth: .thirtyTwo, size: IntSize(width: 64, height: 64), app: app)
        // Create an offset layer at (16, 16) with a distinct red square in document coords [16..48, 16..48].
        s.newLayer()
        let offsetID = try #require(s.document.activeLayerID)
        let exactRed = SIMD4<Float>(0.7003, 0.1007, 0.1007, 1.0)
        s.perform("Offset Layer") { d in
            d.updateLayer(offsetID) { layer in
                layer.withPixels { raster in
                    raster.offset = IntPoint(x: 16, y: 16)
                    raster.surface.fill(premultiplied: exactRed, in: IntRect(x: 0, y: 0, width: 32, height: 32))
                }
            }
        }

        // Magic Eraser on offset layer with Sample All Layers = true at 32-bit!
        s.setActiveTool(.magicEraser)
        app.toolOptions.paint.magicEraserTolerance = 10
        app.toolOptions.paint.magicEraserContiguous = true
        app.toolOptions.paint.magicEraserSampleAllLayers = true
        app.toolOptions.paint.magicEraserOpacity = 0.5
        await paintAndWait(s.activeTool, s, from: CGPoint(x: 24, y: 24), to: CGPoint(x: 24, y: 24))
        let erasedOffset = try #require(s.document.layer(offsetID)?.raster?.pixel(atDocument: IntPoint(x: 24, y: 24)))
        #expect(abs(erasedOffset.x - exactRed.x * 0.5) < 1e-4, "32-bit Magic Eraser Sample All Layers on offset layer: \(erasedOffset)")
        #expect(abs(erasedOffset.w - 0.5) < 1e-4)

        // Pattern Stamp Aligned ON vs OFF phase check on a fresh layer.
        let s2 = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 64, height: 64), app: app)
        let id2 = try #require(s2.document.activeLayerID)
        let pattern = try #require(PatternPresetStore.shared.selectedPattern)
        s2.setActiveTool(.patternStamp)
        app.toolOptions.paint.patternStamp.diameter = 10
        app.toolOptions.paint.patternStamp.hardness = 1
        app.toolOptions.paint.patternStamp.opacity = 1
        app.toolOptions.paint.patternStampAligned = false
        // Stamp starting at (12, 12): with Aligned OFF, pixel (12, 12) samples pattern (0, 0), NOT (12, 12)!
        await paintAndWait(s2.activeTool, s2, from: CGPoint(x: 12, y: 12), to: CGPoint(x: 12, y: 12))
        let stamped = try #require(s2.document.layer(id2)?.raster?.pixel(atDocument: IntPoint(x: 12, y: 12)))
        let pat00 = pattern.premultipliedPixel(atX: 0, y: 0)
        #expect(abs(stamped.x - pat00.x) < 0.02, "Unaligned Pattern Stamp at stroke start should sample pattern(0,0): got \(stamped) vs \(pat00)")

        // Magic Eraser contiguous vs non-contiguous across a dividing barrier.
        let s3 = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 60, height: 20), app: app)
        let id3 = try #require(s3.document.activeLayerID)
        fillLayer(s3, id3, color: SIMD4(0, 0, 1, 1), rect: IntRect(x: 0, y: 0, width: 20, height: 20))
        fillLayer(s3, id3, color: SIMD4(0, 1, 0, 1), rect: IntRect(x: 20, y: 0, width: 20, height: 20))
        fillLayer(s3, id3, color: SIMD4(0, 0, 1, 1), rect: IntRect(x: 40, y: 0, width: 20, height: 20))

        s3.setActiveTool(.magicEraser)
        app.toolOptions.paint.magicEraserOpacity = 1
        app.toolOptions.paint.magicEraserTolerance = 10
        app.toolOptions.paint.magicEraserSampleAllLayers = false
        app.toolOptions.paint.magicEraserContiguous = true
        await paintAndWait(s3.activeTool, s3, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10))
        #expect(s3.document.layer(id3)?.raster?.pixel(atDocument: IntPoint(x: 10, y: 10)).w == 0)
        #expect(s3.document.layer(id3)?.raster?.pixel(atDocument: IntPoint(x: 50, y: 10)).w == 1, "contiguous must stop at green barrier")

        s3.undo()
        app.toolOptions.paint.magicEraserContiguous = false
        await paintAndWait(s3.activeTool, s3, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10))
        #expect(s3.document.layer(id3)?.raster?.pixel(atDocument: IntPoint(x: 10, y: 10)).w == 0)
        #expect(s3.document.layer(id3)?.raster?.pixel(atDocument: IntPoint(x: 50, y: 10)).w == 0, "non-contiguous must erase both blue islands")
        #expect(s3.document.layer(id3)?.raster?.pixel(atDocument: IntPoint(x: 30, y: 10)).w == 1, "green barrier untouched")
    }

    @Test func grayscaleAndBitmapModesConstrainPaintOutputsAndWorkOn1x1AndOddSizes() async throws {
        for (mode, depth) in [(ColorMode.grayscale, BitDepth.eight), (.bitmap, .one), (.lab, .eight)] {
            for size in [IntSize(width: 1, height: 1), IntSize(width: 17, height: 23)] {
                let app = AppModel()
                let s = try makeSession(mode: mode, depth: depth, size: size, app: app)
                let id = try #require(s.document.activeLayerID)
                s.setActiveTool(.patternStamp)
                app.toolOptions.paint.patternStamp.diameter = 10
                app.toolOptions.paint.patternStamp.hardness = 1
                await paintAndWait(s.activeTool, s, from: .zero, to: .zero)
                let p = try #require(s.document.layer(id)?.raster?.pixel(atDocument: .zero))
                if mode == .grayscale || mode == .bitmap {
                    #expect(abs(p.x - p.y) < 0.01 && abs(p.y - p.z) < 0.01, "\(mode) must keep equal RGB channels: \(p)")
                }
                if mode == .bitmap {
                    let sRGB = RGBA(premultiplied: p)
                    #expect(sRGB.r < 0.01 || sRGB.r > 0.99, "Bitmap must threshold to black or white: \(sRGB)")
                }
            }
        }
    }

    // MARK: - Worker interleavings (released work MUST land before commands; undo/redo cancel & preserve redo)

    @Test func releasedBrushRetouchStrokesLandBeforeCommandsAndToolSwitches() async throws {
        // Test the 4 BrushTool `cancelsBusyStroke` tools: Pattern Stamp, Healing Brush, Color Replacement, Background Eraser.
        // Use a 256x256 canvas + 120px brush so the worker is definitely still busy right after mouseUp!
        for toolID in [ToolID.patternStamp, .healingBrush, .colorReplacement, .backgroundEraser] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 256, height: 256), app: app)
            let id = try #require(s.document.activeLayerID)
            fillLayer(s, id, color: SIMD4(0.9, 0.1, 0.1, 1.0))
            if toolID == .healingBrush {
                fillLayer(s, id, color: SIMD4(0.1, 0.8, 0.2, 1.0), rect: IntRect(x: 0, y: 0, width: 120, height: 120))
            }
            app.foregroundColor = RGBA(r: 0, g: 0, b: 1)

            s.setActiveTool(toolID)
            let kp = try #require(EditorSession.brushKeyPath(for: toolID))
            app.toolOptions[keyPath: kp].diameter = 120
            app.toolOptions[keyPath: kp].hardness = 1
            app.toolOptions[keyPath: kp].opacity = 1
            if toolID == .healingBrush {
                app.toolOptions.paint.healingBrushMode = .replace
                s.activeTool.mouseDown(ToolEvent(location: CGPoint(x: 60, y: 60), modifiers: .option), s)
                s.activeTool.mouseUp(ToolEvent(location: CGPoint(x: 60, y: 60), modifiers: .option), s)
            }

            let historyBefore = s.history.entries.count
            let beforePixel = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 180, y: 180)))
            let tool = s.activeTool

            // Release the stroke (`mouseUp`) and IMMEDIATELY run a command (`newLayer()`) on the very next line!
            tool.mouseDown(ToolEvent(location: CGPoint(x: 180, y: 180), timestamp: 0), s)
            tool.mouseDragged(ToolEvent(location: CGPoint(x: 200, y: 180), timestamp: 0.01), s)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 200, y: 180), timestamp: 0.02), s)
            s.newLayer()

            let afterPixel = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 180, y: 180)))
            #expect(!tool.hasPendingState)
            #expect(s.history.entries.count == historyBefore + 2,
                    "Released \(toolID) stroke was DROPPED by newLayer() instead of finishing before the command (history count \(s.history.entries.count) vs \(historyBefore + 2))")
            #expect(afterPixel != beforePixel,
                    "Released \(toolID) stroke pixels were discarded when newLayer() ran immediately after mouseUp")
        }
    }

    @Test func releasedAreaRetouchClicksLandBeforeCommandsAndSwitchTool() async throws {
        for toolID in [ToolID.magicEraser, .redEye] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 256, height: 256), app: app)
            let id = try #require(s.document.activeLayerID)
            fillLayer(s, id, color: SIMD4(0.9, 0.1, 0.1, 1.0))

            s.setActiveTool(toolID)
            let tool = s.activeTool
            let historyBefore = s.history.entries.count
            tool.mouseDown(ToolEvent(location: CGPoint(x: 128, y: 128)), s)
            tool.mouseUp(ToolEvent(location: CGPoint(x: 128, y: 128)), s)
            // Immediately switch tool!
            s.setActiveTool(.move)
            #expect(!tool.hasPendingState)
            #expect(s.history.entries.count == historyBefore + 1,
                    "Released \(toolID) action was dropped by setActiveTool")
            let p = try #require(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 128, y: 128)))
            if toolID == .magicEraser {
                #expect(p.w == 0)
            } else {
                #expect(p.x < 0.5)
            }
        }
    }

    @Test func switchingPaintTargetToMaskRightAfterReleasedPixelStrokeDoesNotDropStroke() async throws {
        let app = AppModel()
        let s = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 256, height: 256), app: app)
        let id = try #require(s.document.activeLayerID)
        fillLayer(s, id, color: SIMD4(0.9, 0.1, 0.1, 1.0))
        s.addMask(id, .revealAll)

        // Release a Magic Eraser click on .pixels, then immediately switch paintTarget to .mask!
        s.setActiveTool(.magicEraser)
        let tool = s.activeTool
        let histBefore = s.history.entries.count
        tool.mouseDown(ToolEvent(location: CGPoint(x: 128, y: 128)), s)
        tool.mouseUp(ToolEvent(location: CGPoint(x: 128, y: 128)), s)
        s.paintTarget = .mask
        await waitUntil { !tool.hasPendingState }
        #expect(s.history.entries.count == histBefore + 1,
                "Switching paintTarget to .mask in RGB silently discarded a released Magic Eraser click")
        #expect(s.document.layer(id)?.raster?.pixel(atDocument: IntPoint(x: 128, y: 128)).w == 0)
    }

    @Test func undoAndRedoDuringUnfinishedPaintCancelWorkAndPreserveRedo() async throws {
        for toolID in [ToolID.magicEraser, .patternStamp] {
            let app = AppModel()
            let s = try makeSession(mode: .rgb, depth: .eight, size: IntSize(width: 300, height: 300), app: app)
            let id = try #require(s.document.activeLayerID)
            fillLayer(s, id, color: SIMD4(0.8, 0.2, 0.2, 1.0))
            // Create a redoable step.
            s.newLayer()
            let redoLayerID = try #require(s.document.activeLayerID)
            s.undo()
            #expect(s.history.canRedo)
            #expect(s.document.layer(redoLayerID) == nil)

            s.setActiveTool(toolID)
            if toolID == .patternStamp {
                app.toolOptions.paint.patternStamp.diameter = 200
            }
            let tool = s.activeTool
            tool.mouseDown(ToolEvent(location: CGPoint(x: 150, y: 150), timestamp: 0), s)
            if toolID == .patternStamp {
                tool.mouseDragged(ToolEvent(location: CGPoint(x: 200, y: 150), timestamp: 0.01), s)
            }
            tool.mouseUp(ToolEvent(location: CGPoint(x: 200, y: 150), timestamp: 0.02), s)
            // Immediately invoke redo while worker is still running -> should cancel unfinished paint and restore redoLayerID!
            if tool.hasPendingState {
                s.redo()
                #expect(!tool.hasPendingState)
                #expect(s.document.layer(redoLayerID) != nil,
                        "\(toolID): redo failed to keep its redo step when invoked while worker was running")
            }
        }
    }

    @Test func midGestureDeleteLayerAndEscapeNeverCrashOrCorrupt() async throws {
        let app = AppModel()
        let s = try makeSession(size: IntSize(width: 80, height: 80), app: app)
        s.newLayer()
        let layerID = try #require(s.document.activeLayerID)
        fillLayer(s, layerID, color: SIMD4(0.9, 0.1, 0.1, 1.0))

        // Mid-drag Red Eye box: Escape cancels cleanly.
        s.setActiveTool(.redEye)
        let redEye = s.activeTool
        redEye.mouseDown(ToolEvent(location: CGPoint(x: 10, y: 10)), s)
        redEye.mouseDragged(ToolEvent(location: CGPoint(x: 50, y: 50)), s)
        #expect(redEye.hasPendingState)
        #expect(redEye.keyDown(.escape, modifiers: [], s))
        #expect(!redEye.hasPendingState)

        // Mid-drag Pattern Stamp stroke: deleting active layer mid-gesture drops cleanly and does not resurrect layer.
        s.setActiveTool(.patternStamp)
        let stamp = s.activeTool
        stamp.mouseDown(ToolEvent(location: CGPoint(x: 20, y: 20)), s)
        stamp.mouseDragged(ToolEvent(location: CGPoint(x: 40, y: 20)), s)
        #expect(stamp.hasPendingState)
        s.deleteSelectedLayers()
        #expect(!stamp.hasPendingState)
        #expect(s.document.layer(layerID) == nil)
    }
}
