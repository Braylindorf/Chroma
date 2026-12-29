import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Testing

@MainActor
@Suite struct PaintFamilyWorkflowTests {
    private static let size = IntSize(width: 64, height: 48)
    private static let red = RGBA(r: 0.91, g: 0.18, b: 0.16)
    private static let gray = RGBA(r: 0.4, g: 0.4, b: 0.4)
    private static let blue = RGBA(r: 0.12, g: 0.3, b: 0.87)

    private func session(_ format: PixelFormat, _ tool: ToolID, base: RGBA? = nil,
                         fills: [(IntRect, RGBA)] = [], locked: Bool = false, mask: Bool = false) -> EditorSession {
        var layer = Layer.pixels("Target", format: format)
        layer.withPixels { raster in
            if let base { raster.surface.fill(premultiplied: base.premultiplied, in: IntRect(size: Self.size)) }
            for (rect, color) in fills { raster.surface.fill(premultiplied: color.premultiplied, in: rect) }
        }
        if locked { layer.locks.insert(.transparency) }
        if mask { layer.mask = LayerMask(size: Self.size) }
        let doc = Document(size: Self.size, pixelFormat: format, layers: [layer])
        let session = EditorSession(document: doc, name: "Paint workflow", app: AppModel())
        if mask { session.paintTarget = .mask }
        session.setActiveTool(tool)
        return session
    }

    private func event(_ x: Int, _ y: Int, modifiers: ToolModifiers = []) -> ToolEvent {
        ToolEvent(location: CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5), modifiers: modifiers)
    }

    private func stroke(_ session: EditorSession, from: ToolEvent, to: ToolEvent? = nil) {
        let tool = session.activeTool
        tool.mouseDown(from, session)
        if let to { tool.mouseDragged(to, session) }
        tool.mouseUp(to ?? from, session)
        tool.commitPending(session)
    }

    private func pixel(_ session: EditorSession, _ x: Int, _ y: Int) -> SIMD4<Float> {
        session.document.activeLayer?.raster?.pixel(atDocument: IntPoint(x: x, y: y)) ?? .zero
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func healingTransfersTextureWhileMatchingDestinationTone(_ format: PixelFormat) {
        let donorArea = IntRect(x: 26, y: 6, width: 19, height: 19)
        let donorDetail = IntRect(x: 34, y: 14, width: 3, height: 3)
        let donor = RGBA(r: 0.7, g: 0.65, b: 0.58)
        let detail = RGBA(r: 0.8, g: 0.75, b: 0.68)
        let s = session(format, .healingBrush, base: Self.gray, fills: [(donorArea, donor), (donorDetail, detail)])
        s.options.paint.healingBrush = BrushSettings(diameter: 10, hardness: 1)
        stroke(s, from: event(12, 14))
        #expect(s.statusMessage == "Option-click to define a source point.")
        #expect(s.history.entries.count == 1)
        stroke(s, from: event(35, 15, modifiers: .option))
        #expect(s.history.entries.count == 1)
        stroke(s, from: event(12, 14))
        let center = pixel(s, 12, 14)
        #expect(abs(center.x - 0.5) < 0.012)
        #expect(abs(center.x - center.z) < 0.012)
        #expect(abs(pixel(s, 14, 14).x - 0.4) < 0.012)
        #expect(s.history.entries.count == 2)
        s.undo()
        #expect(abs(pixel(s, 12, 14).x - 0.4) < 0.005)
        s.redo()
        #expect(pixel(s, 12, 14) == center)
    }

    @Test func healingFromMergedLayersRetainsFloat32Texture() {
        let value: Float = 0.345_678_9
        let color = RGBA(r: value, g: 0.2, b: 0.3)
        let rect = IntRect(x: 25, y: 10, width: 15, height: 15)
        let s = session(.rgba32f, .healingBrush)
        let target = s.document.activeLayerID
        var donor = Layer.pixels("Donor", format: .rgba32f)
        donor.withPixels { $0.surface.fill(premultiplied: color.premultiplied, in: rect) }
        s.perform("Place Donor") { doc in
            doc.layers.insert(donor, at: 0)
            doc.setActiveLayer(target)
        }
        s.options.paint.healingBrush = BrushSettings(diameter: 5, hardness: 1)
        s.options.paint.healingBrushMode = .replace
        s.options.paint.healingBrushSampleAllLayers = true
        stroke(s, from: event(32, 16, modifiers: .option))
        stroke(s, from: event(10, 16))
        #expect(abs(pixel(s, 10, 16).x - value) < 0.000_001)
        #expect(pixel(s, 10, 16).w == 1)
        #expect(s.history.current.name == "Healing Brush Tool")
    }

    @Test func mergedHealingMatchesVisibleToneOnAnEmptyLayer() {
        let s = session(.rgba8, .healingBrush)
        let target = s.document.activeLayerID
        var backdrop = Layer.pixels("Backdrop", format: .rgba8)
        let donor = IntRect(x: 26, y: 6, width: 19, height: 19)
        let detail = IntRect(x: 34, y: 14, width: 3, height: 3)
        backdrop.withPixels { raster in
            raster.surface.fill(premultiplied: Self.gray.premultiplied, in: IntRect(size: Self.size))
            raster.surface.fill(premultiplied: RGBA(r: 0.7, g: 0.65, b: 0.58).premultiplied, in: donor)
            raster.surface.fill(premultiplied: RGBA(r: 0.8, g: 0.75, b: 0.68).premultiplied, in: detail)
        }
        s.perform("Place Backdrop") { doc in
            doc.layers.insert(backdrop, at: 0)
            doc.setActiveLayer(target)
        }
        s.options.paint.healingBrush = BrushSettings(diameter: 10, hardness: 1)
        s.options.paint.healingBrushSampleAllLayers = true
        stroke(s, from: event(35, 15, modifiers: .option))
        stroke(s, from: event(12, 14))
        let result = pixel(s, 12, 14)
        #expect(abs(result.x - 0.5) < 0.012 && abs(result.x - result.z) < 0.012)
        #expect(result.w == 1)
        let original = s.document.layer(backdrop.id)?.raster?.pixel(atDocument: IntPoint(x: 12, y: 14))
        #expect(abs((original?.x ?? 0) - 0.4) < 0.005)
        s.undo()
        #expect(pixel(s, 12, 14) == .zero)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func redEyePreservesCatchlightsAndLimitsTheCorrection(_ format: PixelFormat) {
        let pupil = IntRect(x: 13, y: 12, width: 9, height: 8)
        let catchlight = IntRect(x: 19, y: 14, width: 1, height: 1)
        let otherRed = IntRect(x: 24, y: 11, width: 4, height: 4)
        let s = session(format, .redEye, base: Self.gray, fills: [(pupil, Self.red), (catchlight, .white), (otherRed, Self.red)])
        s.options.paint.redEyeDarkenAmount = 0.8
        stroke(s, from: event(10, 9), to: event(30, 23))
        let changed = pixel(s, 17, 16)
        #expect(changed.x < 0.1)
        #expect(abs(changed.x - changed.z) < 0.005)
        #expect(pixel(s, 19, 14) == RGBA.white.premultiplied)
        #expect(pixel(s, 25, 12).x > 0.85)
        #expect(s.history.entries.count == 2)
        stroke(s, from: event(63, 47))
        #expect(s.history.entries.count == 2)
        stroke(s, from: event(25, 12))
        #expect(pixel(s, 25, 12).x < 0.1)
        #expect(s.history.entries.count == 3)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func patternStampUsesCanvasOrStrokeOriginAndClipsToSelection(_ format: PixelFormat) throws {
        let s = session(format, .patternStamp)
        let preset = try #require(s.paintPattern)
        let inside = IntRect(x: 10, y: 10, width: 30, height: 30)
        s.setSelection(Selection(rect: inside, canvas: Self.size), name: "Select")
        s.options.paint.patternStamp = BrushSettings(diameter: 12, hardness: 1)
        stroke(s, from: event(11, 11))
        #expect(abs(pixel(s, 11, 11).x - preset.premultipliedPixel(atX: 11, y: 11).x) < 0.005)
        #expect(pixel(s, 9, 11) == .zero)
        s.options.paint.patternStampAligned = false
        stroke(s, from: event(29, 29))
        #expect(abs(pixel(s, 29, 29).x - preset.premultipliedPixel(atX: 0, y: 0).x) < 0.005)
        #expect(s.history.entries.count == 4)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func colorReplacementPreservesLuminosityAndAlpha(_ format: PixelFormat) {
        let original = RGBA(r: 0.7, g: 0.22, b: 0.4, a: 0.55)
        let other = IntRect(x: 15, y: 10, width: 3, height: 10)
        let s = session(format, .colorReplacement, base: original, fills: [(other, Self.blue)])
        let before = pixel(s, 12, 14)
        let adjacent = pixel(s, 15, 14)
        s.foregroundColor = RGBA(r: 0.12, g: 0.81, b: 0.23)
        s.options.paint.colorReplacement.brush = BrushSettings(diameter: 12, hardness: 1)
        s.options.paint.colorReplacement.tolerance = 5
        stroke(s, from: event(12, 14))
        let changed = pixel(s, 12, 14)
        #expect(changed.y > changed.x)
        #expect(abs(changed.w - before.w) < 0.0001)
        #expect(abs(RGBA(premultiplied: changed).luma - RGBA(premultiplied: before).luma) < 0.006)
        #expect(pixel(s, 15, 14) == adjacent)
        #expect(s.history.entries.count == 2)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func backgroundEraserProtectsForegroundAndRefusesTransparencyLock(_ format: PixelFormat) {
        let barrier = IntRect(x: 15, y: 8, width: 2, height: 14)
        let s = session(format, .backgroundEraser, base: Self.blue, fills: [(barrier, Self.red)])
        s.options.paint.backgroundEraser.brush = BrushSettings(diameter: 14, hardness: 1)
        s.options.paint.backgroundEraser.sampling = .backgroundSwatch
        s.backgroundColor = Self.blue
        s.foregroundColor = Self.blue
        s.options.paint.backgroundEraserProtectForeground = true
        stroke(s, from: event(12, 14))
        #expect(s.history.entries.count == 1)
        s.options.paint.backgroundEraserProtectForeground = false
        stroke(s, from: event(12, 14))
        #expect(pixel(s, 12, 14).w == 0)
        #expect(pixel(s, 15, 14).w == 1)
        #expect(pixel(s, 17, 14).w == 1)
        #expect(s.history.entries.count == 2)

        let locked = session(format, .backgroundEraser, base: Self.blue, locked: true)
        stroke(locked, from: event(12, 14))
        #expect(locked.statusMessage == "Unlock layer transparency to erase.")
        #expect(pixel(locked, 12, 14).w == 1)
        #expect(locked.history.entries.count == 1)
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16f, .rgba32f])
    func magicEraserRespectsConnectivityOpacityAndSelection(_ format: PixelFormat) throws {
        let divider = IntRect(x: 30, y: 0, width: 2, height: 48)
        let s = session(format, .magicEraser, base: Self.red, fills: [(divider, Self.blue)])
        let before = pixel(s, 12, 14)
        s.options.paint.magicEraserTolerance = 0
        s.options.paint.magicEraserOpacity = 0.5
        stroke(s, from: event(12, 14))
        #expect(abs(pixel(s, 12, 14).w - 0.5) < 0.005)
        #expect(pixel(s, 35, 14) == before)
        s.undo()
        #expect(pixel(s, 12, 14) == before)

        s.options.paint.magicEraserOpacity = 1
        s.options.paint.magicEraserContiguous = false
        let selected = IntRect(x: 0, y: 0, width: 64, height: 30)
        s.setSelection(Selection(rect: selected, canvas: Self.size), name: "Select")
        stroke(s, from: event(12, 14))
        #expect(pixel(s, 35, 14) == .zero)
        #expect(pixel(s, 35, 32) == before)
        #expect(pixel(s, 31, 14).w == 1)
        #expect(s.history.current.name == "Magic Eraser Tool")
    }

    /// A Magic Eraser click whose worker is still running is a finished action: a command or a tool switch
    /// waits for it instead of discarding it. Undo cancels it, keeping the redo stack.
    @Test func releasedMagicEraserClickFinishesBeforeCommands() throws {
        let size = IntSize(width: 800, height: 600)
        var layer = Layer.pixels("Target", format: .rgba8)
        layer.withPixels { $0.surface.fill(premultiplied: Self.red.premultiplied, in: IntRect(size: size)) }
        let doc = Document(size: size, pixelFormat: .rgba8, layers: [layer])
        let s = EditorSession(document: doc, name: "Magic Eraser drain", app: AppModel())
        s.setActiveTool(.magicEraser)
        let tool = s.activeTool
        func click() {
            tool.mouseDown(event(100, 100), s)
            tool.mouseUp(event(100, 100), s)
        }

        // A command right after the click: the erase lands as its own step first.
        click()
        s.setSelection(Selection(rect: IntRect(x: 0, y: 0, width: 10, height: 10), canvas: size), name: "Select")
        #expect(!tool.hasPendingState)
        #expect(pixel(s, 400, 300).w == 0, "the erase was kept")
        #expect(s.history.entries.map(\.name).suffix(2) == ["Magic Eraser Tool", "Select"])

        // Undo right after a click consumes that click only.
        s.undo()
        s.undo()
        #expect(pixel(s, 400, 300).w == 1)
        let steps = s.history.currentIndex
        click()
        s.undo()
        #expect(!tool.hasPendingState)
        #expect(s.history.currentIndex <= steps)
        #expect(pixel(s, 400, 300).w == 1)

        // Switching tools right after the click keeps it too.
        click()
        s.setActiveTool(.brush)
        #expect(!tool.hasPendingState)
        #expect(pixel(s, 400, 300).w == 0)
        #expect(s.history.current.name == "Magic Eraser Tool")
    }

    @Test func magicEraserSamplesMergedColorAtFloat32Precision() {
        let plate = RGBA(r: 0.4, g: 0.2, b: 0.3, a: 0.5)
        let s = session(.rgba32f, .magicEraser, base: plate)
        let target = s.document.activeLayerID
        var backdrop = Layer.pixels("Backdrop", format: .rgba32f)
        backdrop.withPixels { raster in
            let left = IntRect(x: 0, y: 0, width: 32, height: 48)
            let right = left.offsetBy(dx: 32, dy: 0)
            raster.surface.fill(premultiplied: RGBA(r: 0.4, g: 0.2, b: 0.3).premultiplied, in: left)
            raster.surface.fill(premultiplied: RGBA(r: 0.400_02, g: 0.2, b: 0.3).premultiplied, in: right)
        }
        s.perform("Place Backdrop") { doc in
            doc.layers.insert(backdrop, at: 0)
            doc.setActiveLayer(target)
        }
        s.options.paint.magicEraserSampleAllLayers = true
        s.options.paint.magicEraserContiguous = false
        s.options.paint.magicEraserAntiAlias = false
        s.options.paint.magicEraserTolerance = 0
        stroke(s, from: event(12, 14))
        #expect(pixel(s, 12, 14) == .zero)
        #expect(pixel(s, 35, 14) == plate.premultiplied)
        #expect(s.history.current.name == "Magic Eraser Tool")
    }

    @Test(arguments: [ColorMode.grayscale, .lab, .bitmap])
    func patternAndEraserUseTheSameCommitPathInOtherModes(_ mode: ColorMode) async throws {
        for depth in mode.supportedDepths {
            let s = session(.rgba8, .patternStamp)
            s.convertMode(to: mode, depth: depth)
            try await waitForDocumentConversion(s)
            s.options.paint.patternStamp = BrushSettings(diameter: 5, hardness: 1)
            stroke(s, from: event(11, 11))
            let stamp = pixel(s, 11, 11)
            #expect(stamp.w > 0)
            if mode == .grayscale || mode == .bitmap { #expect(stamp.x == stamp.y && stamp.y == stamp.z) }
            if mode == .bitmap { #expect(stamp.x == 0 || stamp.x == stamp.w) }
            #expect(s.history.current.name == "Pattern Stamp Tool")

            s.selectTool(.magicEraser)
            stroke(s, from: event(11, 11))
            #expect(pixel(s, 11, 11) == .zero)
            #expect(s.history.current.name == "Magic Eraser Tool")
            s.undo()
            #expect(pixel(s, 11, 11) == stamp)
        }
    }

    @Test func maskErasureChangesMaskOnly() {
        for id in [ToolID.backgroundEraser, .magicEraser] {
            let s = session(.rgba8, id, base: Self.red, mask: true)
            let before = pixel(s, 12, 14)
            stroke(s, from: event(12, 14))
            #expect(s.document.activeLayer?.mask?.value(atDocument: IntPoint(x: 12, y: 14)) == 0)
            #expect(pixel(s, 12, 14) == before)
            #expect(s.history.entries.count == 2)
        }
    }

    @Test func rapidGesturesKeepSeparateUndoSteps() {
        let stamp = session(.rgba8, .patternStamp)
        stamp.options.paint.patternStamp.diameter = 9
        let eraser = session(.rgba8, .magicEraser, base: Self.red,
                             fills: [(IntRect(x: 32, y: 0, width: 32, height: 48), Self.blue)])
        let eye = session(.rgba8, .redEye, base: Self.gray, fills: [
            (IntRect(x: 10, y: 10, width: 6, height: 8), Self.red),
            (IntRect(x: 38, y: 10, width: 6, height: 8), Self.red),
        ])
        for s in [stamp, eraser, eye] {
            let tool = s.activeTool
            let left = event(12, 14)
            let right = event(40, 14)
            tool.mouseDown(left, s)
            tool.mouseUp(left, s)
            tool.mouseDown(right, s)
            tool.mouseUp(right, s)
            tool.commitPending(s)
            #expect(!tool.hasPendingState)
            #expect(s.history.entries.count == 3)
            s.undo()
            switch s.activeToolID {
            case .patternStamp: #expect(pixel(s, 12, 14).w > 0 && pixel(s, 40, 14).w == 0)
            case .magicEraser: #expect(pixel(s, 12, 14).w == 0 && pixel(s, 40, 14).w == 1)
            case .redEye: #expect(pixel(s, 12, 14).x < 0.3 && pixel(s, 40, 14).x > 0.85)
            default: Issue.record("Unexpected paint tool")
            }
        }
    }

    @Test func pendingWorkCannotOverwriteModeChangeOrUndo() {
        let s = session(.rgba8, .healingBrush, base: Self.gray)
        s.options.paint.healingBrush = BrushSettings(diameter: 500, hardness: 1)
        s.options.paint.healingBrushSampleAllLayers = true
        stroke(s, from: event(18, 16, modifiers: .option))
        let tool = s.activeTool
        tool.mouseDown(event(12, 14), s)
        #expect(tool.hasPendingState)
        s.convertMode(to: .grayscale, depth: .thirtyTwo)
        tool.mouseUp(event(12, 14), s)
        tool.commitPending(s)
        #expect(!tool.hasPendingState)
        #expect(s.document.colorMode == .grayscale)
        #expect(s.document.bitDepth == .thirtyTwo)
        #expect(s.history.entries.count == 2)
        s.undo()
        #expect(s.document.colorMode == .rgb)
        #expect(s.document.bitDepth == .eight)
    }

    @Test func colorOnlyToolsAreGatedAtDispatchAndEngine() async throws {
        for id in [ToolID.redEye, .colorReplacement] {
            for mode in [ColorMode.grayscale, .bitmap] {
                let s = session(.rgba8, .brush, base: Self.red)
                s.convertMode(to: mode, depth: mode.defaultDepth)
                try await waitForDocumentConversion(s)
                let reason = id.unavailableReason(mode: mode, depth: mode.defaultDepth)
                s.setActiveTool(id)
                #expect(s.activeToolID == .brush)
                #expect(s.statusMessage == reason)
                let direct = ToolFactory.make(id)
                direct.mouseDown(event(12, 14), s)
                direct.mouseUp(event(12, 14), s)
                #expect(s.statusMessage == reason)
                #expect(!direct.hasPendingState)
                #expect(s.history.entries.count == 2)
            }
        }
    }
}
