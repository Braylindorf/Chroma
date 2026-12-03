import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import PrismColorCore
import Testing

@MainActor @Suite struct Exact16EditingTests {
    private let changed = IntPoint(x: 20, y: 20)
    private let hidden = IntPoint(x: 21, y: 20)
    private let low = IntPoint(x: 22, y: 20)
    private let far = IntPoint(x: 300, y: 20)
    private let baseline = SIMD4<UInt16>(65111, 4117, 32725, 16003)
    private let hiddenWords = SIMD4<UInt16>(61807, 13, 29, 0)
    private let lowWords = SIMD4<UInt16>(40017, 65531, 33701, 1)

    @Test(arguments: [ToolID.brush, .pencil, .eraser])
    func accumulatedPaintUsesOriginalWords(_ id: ToolID) throws {
        let session = makeSession()
        let before = try raster(session)
        let selection = Selection(rect: IntRect(origin: changed, size: .init(width: 1, height: 1)), canvas: session.document.size)
        session.setSelection(selection, name: "One Pixel")
        session.setActiveTool(id)
        let pigment = RGBA(r: 0.73, g: 0.16, b: 0.71, a: 0.81)
        session.app.foregroundColor = pigment
        let settings = solidBrush()
        session.options.paint.brush = settings
        session.options.paint.pencil = settings
        session.options.paint.eraser = settings
        let tool = session.activeTool
        let event = ToolEvent(location: changed.cgPoint + CGPoint(x: 0.5, y: 0.5), timestamp: 0)
        tool.mouseDown(event, session)
        for i in 1...56 {
            let point = CGPoint(x: i.isMultiple(of: 2) ? 20.5 : 27.5, y: 20.5)
            tool.mouseDragged(ToolEvent(location: point, timestamp: Double(i) / 120), session)
        }
        tool.mouseUp(event, session)
        try #require(tool.hasPendingState, "Large documents use the real deferred brush worker")
        if id == .brush {
            // An undo arriving immediately after mouse-up drains the worker and leaves the stroke in redo.
            session.undo()
            #expect(try raster(session).exact16Pixel(at: changed) == baseline)
            session.redo()
        } else {
            session.endPendingToolEdits()
        }
        let after = try raster(session)
        let expected = id == .eraser
            ? SIMD4(baseline.x, baseline.y, baseline.z, 8002)
            : sourceOver(pigment, baseline, opacity: 0.5)
        #expect(after.exact16Pixel(at: changed) == expected)
        #expect(session.history.entries.count == 3)
        assertPreserved(before, after)
        session.undo()
        #expect(try raster(session).exact16Pixel(at: changed) == baseline)
        session.redo()
        #expect(try raster(session).exact16Pixel(at: changed) == expected)
    }

    @Test func releasedBrushFinishesBeforeCommandAndNativeSave() async throws {
        let session = makeSession(defaultFormat: .rgba16u)
        session.setActiveTool(.brush)
        session.options.paint.brush = solidBrush()
        session.app.foregroundColor = .white
        let first = ToolEvent(location: changed.cgPoint + CGPoint(x: 0.5, y: 0.5))
        session.activeTool.mouseDown(first, session)
        session.activeTool.mouseUp(first, session)
        try #require(session.activeTool.hasPendingState)
        session.newLayer()
        #expect(session.history.entries.count == 3)
        let painted = sourceOver(.white, baseline, opacity: 0.5)
        #expect(session.document.layers[0].raster?.exact16Pixel(at: changed) == painted)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        session.activeTool.mouseDown(first, session)
        session.activeTool.mouseUp(first, session)
        try #require(session.activeTool.hasPendingState)
        let saved = await withCheckedContinuation { continuation in
            DocumentActions.write(session, to: url, format: .chroma) { continuation.resume(returning: $0) }
        }
        try #require(saved)
        let reopened = try DocumentIO.read(from: url)
        #expect(reopened.layers[0].raster?.exact16Pixel(at: changed) == painted)
        #expect(reopened.activeLayer?.raster?.exact16Pixel(at: changed) == SIMD4(65535, 65535, 65535, 32768))
    }

    @Test func cancellingWorkerRestoresTheOriginalTile() async throws {
        let session = makeSession()
        session.setActiveTool(.brush)
        session.options.paint.brush = solidBrush()
        let before = try raster(session)
        let e = ToolEvent(location: CGPoint(x: 20.5, y: 20.5))
        session.activeTool.mouseDown(e, session)
        let deadline = ContinuousClock.now + .seconds(60)
        while try raster(session).exact16Pixel(at: changed) == baseline, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(try raster(session).exact16Pixel(at: changed) != baseline)
        try #require(session.activeTool.hasPendingState)
        session.activeTool.cancelPending(session)
        let after = try raster(session)
        #expect(after.exact16Pixel(at: changed) == baseline)
        assertPreserved(before, after)
        assertShared(before, after, coord: TileCoord(x: 0, y: 0))
        #expect(session.history.entries.count == 1)
    }

    @Test func commandsWriteExactColorAndOnlyIntendedAlpha() throws {
        let session = makeSession()
        let before = try raster(session)
        let area = IntRect(origin: changed, size: .init(width: 1, height: 1))
        session.setSelection(Selection(rect: area, canvas: session.document.size), name: "One Pixel")
        let color = RGBA(r: 0.11, g: 0.55, b: 0.775, a: 0.7)
        session.fillSelection(with: color, opacity: 0.4)
        var after = try raster(session)
        #expect(after.exact16Pixel(at: changed) == sourceOver(color, baseline, opacity: 0.4))
        assertPreserved(before, after)
        session.undo()
        session.strokeSelection(width: 1, color: color, location: .inside, blendMode: .normal, opacity: 0.4)
        after = try raster(session)
        #expect(after.exact16Pixel(at: changed) == sourceOver(color, baseline, opacity: 0.4))
        assertPreserved(before, after)

        session.undo()
        session.clearSelectedPixels()
        after = try raster(session)
        #expect(after.exact16Pixel(at: changed) == SIMD4(baseline.x, baseline.y, baseline.z, 0))
        assertPreserved(before, after)

        session.undo()
        let id = try #require(session.document.activeLayerID)
        session.addMask(id, .revealAll)
        session.perform("Partial mask") { doc in
            let index = changed.y * doc.size.width + changed.x
            doc.updateLayer(id) {
                $0.mask?.wordBuffer?.data[index] = 128 * 257
                $0.mask?.touch()
            }
        }
        session.applyMask(id)
        after = try raster(session)
        #expect(after.exact16Pixel(at: changed) == SIMD4(baseline.x, baseline.y, baseline.z, 8033))
        assertPreserved(before, after)
        #expect(session.document.activeLayer?.mask == nil)

        session.undo()
        session.undo()
        session.undo()
        session.perform("Lock transparency") { doc in doc.updateLayer(id) { $0.locks.insert(.transparency) } }
        session.fillSelection(with: color, opacity: 0.4)
        let strength = Double(color.a) * Double(Float(0.4))
        let expected = SIMD4(
            code(Double(color.r) * strength + Double(baseline.x) / 65535 * (1 - strength)),
            code(Double(color.g) * strength + Double(baseline.y) / 65535 * (1 - strength)),
            code(Double(color.b) * strength + Double(baseline.z) / 65535 * (1 - strength)), baseline.w)
        after = try raster(session)
        #expect(after.exact16Pixel(at: changed) == expected)
        assertPreserved(before, after)
    }

    @Test func equalEncodedCandidatesKeepTileIdentity() throws {
        let session = makeSession()
        let before = try raster(session)
        let area = IntRect(origin: changed, size: .init(width: 1, height: 1))
        session.setSelection(Selection(rect: area, canvas: session.document.size), name: "One Pixel")
        let color = RGBA(SIMD4<Float>(baseline) / 65535)
        session.fillSelection(with: color, preserveTransparency: true)
        let after = try raster(session)
        #expect(after.exact16Pixel(at: changed) == baseline)
        assertShared(before, after, coord: TileCoord(x: 0, y: 0))
        assertPreserved(before, after)
    }

    @Test func grayPaintReadoutAndMetadataAssignment() throws {
        let profile = WorkingColorProfile.genericGray()
        let session = makeSession(gray: profile)
        let original = try raster(session)
        let selection = Selection(rect: IntRect(origin: changed, size: .init(width: 1, height: 1)), canvas: session.document.size)
        session.setSelection(selection, name: "One Pixel")
        session.options.paint.brush = solidBrush(opacity: 1)
        session.app.foregroundColor = RGBA(r: 0.93, g: 0.08, b: 0.47)
        let conversion = try ICCConversion(from: WorkingColorProfile.sRGB.icc, to: profile.icc, intent: .relativeColorimetric)
        let gray = code(conversion.convert(SIMD4(0.93, 0.08, 0.47, 0)).x)
        session.setActiveTool(.brush)
        let event = ToolEvent(location: changed.cgPoint + CGPoint(x: 0.5, y: 0.5))
        session.activeTool.mouseDown(event, session)
        session.activeTool.mouseUp(event, session)
        session.endPendingToolEdits()
        #expect(try raster(session).exact16Pixel(at: changed) == SIMD4(gray, gray, gray, .max))
        session.fillSelection(with: RGBA(white: Float(64513) / 65535))
        let neutral = try raster(session)
        #expect(neutral.exact16Pixel(at: changed) == SIMD4(64513, 64513, 64513, .max))
        assertShared(original, neutral, coord: TileCoord(x: 1, y: 0))

        let rgb = makeSession()
        rgb.options.paint.eyedropperSampleAllLayers = false
        rgb.setActiveTool(.eyedropper)
        let sample = ToolEvent(location: hidden.cgPoint + CGPoint(x: 0.5, y: 0.5))
        rgb.activeTool.mouseDown(sample, rgb)
        rgb.activeTool.mouseUp(sample, rgb)
        #expect(rgb.foregroundColor.simd == SIMD4<Float>(hiddenWords) / 65535)
        let marker = ColorSampler(at: sample.location)
        let reading = SamplerReading.read(rgb.document, samplers: [marker], size: 1)[marker.id]
        #expect(reading?.channels.map(\.value) == ["61807", "13", "29", "0"])

        let beforeAssign = try raster(rgb)
        rgb.assignRGBProfile(.adobeRGB)
        let assigned = try raster(rgb)
        #expect(rgb.document.colorProfile.bytes == WorkingColorProfile.adobeRGB.bytes)
        assertShared(beforeAssign, assigned, coord: TileCoord(x: 0, y: 0))
        assertShared(beforeAssign, assigned, coord: TileCoord(x: 1, y: 0))
        #expect(rgb.profileCommandReason(.convert) == nil)
    }

    private func makeSession(gray: WorkingColorProfile? = nil, defaultFormat: PixelFormat = .rgba16f) -> EditorSession {
        let size = IntSize(width: 1500, height: 800)
        var raster = RasterContent(format: .rgba16u)
        raster.editExact16(in: IntRect(x: 20, y: 20, width: 3, height: 1)) { point, _ in
            let word = point == changed ? baseline : point == hidden ? hiddenWords : lowWords
            return gray == nil ? word : SIMD4(word.x, word.x, word.x, word.w)
        }
        raster.editExact16(in: IntRect(origin: far, size: .init(width: 1, height: 1))) { _, _ in lowWords }
        let layer = Layer(name: "Exact", content: .pixels(raster))
        var document = Document(size: size, workingProfile: gray ?? .sRGB, pixelFormat: defaultFormat, layers: [layer])
        if gray != nil { document.colorMode = .grayscale }
        return EditorSession(document: document, name: "Exact", app: AppModel())
    }

    private func raster(_ session: EditorSession) throws -> RasterContent { try #require(session.document.activeLayer?.raster) }

    private func solidBrush(opacity: Double = 0.5) -> BrushSettings {
        var settings = BrushSettings()
        settings.diameter = 16
        settings.hardness = 1
        settings.flow = 1
        settings.opacity = opacity
        settings.pressureControlsOpacity = false
        settings.pressureControlsSize = false
        return settings
    }

    private func assertPreserved(_ before: RasterContent, _ after: RasterContent) {
        #expect(after.exact16Pixel(at: hidden) == hiddenWords)
        #expect(after.exact16Pixel(at: low) == lowWords)
        assertShared(before, after, coord: TileCoord(x: 1, y: 0))
    }

    private func assertShared(_ before: RasterContent, _ after: RasterContent, coord: TileCoord) {
        #expect(after.surface.tiles[coord]?.version == before.surface.tiles[coord]?.version)
        #expect(after.surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
    }

    private func sourceOver(_ source: RGBA, _ destination: SIMD4<UInt16>, opacity: Float) -> SIMD4<UInt16> {
        let foreground = Double(source.a) * Double(opacity)
        let background = Double(destination.w) / 65535 * (1 - foreground)
        let total = foreground + background
        return SIMD4(
            code((Double(source.r) * foreground + Double(destination.x) / 65535 * background) / total),
            code((Double(source.g) * foreground + Double(destination.y) / 65535 * background) / total),
            code((Double(source.b) * foreground + Double(destination.z) / 65535 * background) / total),
            code(total))
    }

    private func code(_ unit: Double) -> UInt16 { UInt16((min(max(unit, 0), 1) * 65535).rounded()) }
}
