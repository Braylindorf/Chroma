import AppKit
import ChromaCore
import ChromaIO
import ChromaTools
@testable import ChromaUI
import Testing

@MainActor @Suite struct Exact16GeometryTests {
    private let origin = IntPoint(x: -2, y: -1)
    private let a = IntPoint(x: 8, y: 10)
    private let b = IntPoint(x: 9, y: 10)
    private let c = IntPoint(x: 10, y: 10)
    private let far = IntPoint(x: 301, y: 50)
    private let hidden = SIMD4<UInt16>(64533, 257, 531, 0)
    private let low = SIMD4<UInt16>(33, 11223, 64015, 2)
    private let opaque = SIMD4<UInt16>(11771, 32222, 65433, .max)

    @Test func cropFlipsAndQuarterTurnsCopyWholePixels() throws {
        let session = makeSession()
        let starting = session.document
        let raster = try #require(starting.activeLayer?.raster)
        let width = starting.size.width, height = starting.size.height
        let operations: [(Document, (IntPoint) -> IntPoint)] = [
            (ImageOps.flipCanvas(starting, horizontal: true), { IntPoint(x: width - 1 - $0.x, y: $0.y) }),
            (ImageOps.flipCanvas(starting, horizontal: false), { IntPoint(x: $0.x, y: height - 1 - $0.y) }),
            (ImageOps.rotateCanvas(starting, .clockwise90), { IntPoint(x: height - 1 - $0.y, y: $0.x) }),
            (ImageOps.rotateCanvas(starting, .counterClockwise90), { IntPoint(x: $0.y, y: width - 1 - $0.x) }),
            (ImageOps.rotateCanvas(starting, .half), { IntPoint(x: width - 1 - $0.x, y: height - 1 - $0.y) })
        ]
        for (mapped, transform) in operations {
            let result = try #require(mapped.activeLayer?.raster)
            #expect(result.surface.format == .rgba16u)
            for point in [origin, a, b, c, far, IntPoint(x: 530, y: 19)] {
                #expect(result.exact16Pixel(at: transform(point)) == raster.exact16Pixel(at: point))
            }
        }
        let rect = IntRect(x: 9, y: 2, width: 506, height: 272)
        let cropped = ImageOps.crop(starting, to: rect)
        let after = try #require(cropped.activeLayer?.raster)
        #expect(after.exact16Pixel(at: a - rect.origin) == .zero)
        #expect(after.exact16Pixel(at: b - rect.origin) == low)
        #expect(after.exact16Pixel(at: c - rect.origin) == opaque)
        #expect(after.exact16Pixel(at: far - rect.origin) == low)
        #expect(after.exact16Pixel(at: origin - rect.origin) == .zero)
        assertShared(raster, after, at: TileCoord(x: 1, y: 0))
        let framed = ImageOps.crop(starting, to: rect, deletePixels: false)
        let kept = try #require(framed.activeLayer?.raster)
        #expect(kept.exact16Pixel(at: origin - rect.origin) == hidden)
        #expect(kept.planeBounds() == raster.planeBounds()?.offset(by: .zero - rect.origin))
        assertShared(raster, kept, at: TileCoord(x: 0, y: 0))

        session.flipActiveLayer(horizontal: true)
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: IntPoint(x: width - 1 - a.x, y: a.y)) == hidden)
        session.undo()
        session.rotateCanvas(.clockwise90)
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: IntPoint(x: height - 1 - a.y, y: a.x)) == hidden)
        session.undo()
        session.setSelection(Selection(rect: rect, canvas: starting.size), name: "Crop Area")
        session.cropToSelection()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: b - rect.origin) == low)
    }

    @Test(arguments: [PixelFormat.rgba16u, .rgba16f])
    func canvasSizeKeepsWordsOutsideTheExtension(format: PixelFormat) throws {
        let session = makeSession(format: format)
        let originalSize = session.document.size
        let id = try #require(session.document.activeLayerID)
        let extensionPixel = IntPoint(x: originalSize.width, y: 19)
        session.performImmediately("Prepare background") { doc in
            doc.updateLayer(id) { layer in
                layer.locks.insert(.position)
                layer.withPixels {
                    $0.editExact16(in: IntRect(origin: extensionPixel, size: IntSize(width: 1, height: 1))) { _, _ in low }
                }
                var mask = LayerMask(size: .zero, origin: origin)
                mask.setWordBuffer(GrayMask16(size: IntSize(width: 1, height: 1), data: [47183]))
                layer.mask = mask
            }
        }
        let before = try #require(session.document.activeLayer?.raster)
        let originalMask = try #require(session.document.activeLayer?.mask)
        let color = RGBA(r: 0.78901, g: 0.16129, b: 0.34493, a: 0.57431)
        let size = IntSize(width: originalSize.width + 4, height: originalSize.height)
        let shift = IntPoint(x: 2, y: 0)
        #expect(session.inkReason(.canvasSize) == nil)
        session.resizeCanvas(to: size, anchor: .center, fill: color)
        #expect(session.document.size == size)
        let edited = try #require(session.document.activeLayer?.raster)
        #expect(edited.surface.format == .rgba16u)
        for (point, value) in [(a, hidden), (b, low), (c, opaque), (far, low)] {
            #expect(edited.exact16Pixel(at: point + shift) == value)
        }
        assertShared(before, edited, at: TileCoord(x: 1, y: 0))
        let above = Double(low.w) / 65535
        let below = Double(color.a) * (1 - above)
        let coverage = above + below
        let expected = SIMD4(
            (Double(low.x) / 65535 * above + Double(color.r) * below) / coverage,
            (Double(low.y) / 65535 * above + Double(color.g) * below) / coverage,
            (Double(low.z) / 65535 * above + Double(color.b) * below) / coverage,
            coverage)
        let actual = try #require(edited.exact16Pixel(at: extensionPixel + shift))
        for channel in 0..<4 {
            #expect(abs(Int(actual[channel]) - Int((expected[channel] * 65535).rounded())) <= 1)
        }
        let movedMask = try #require(session.document.activeLayer?.mask)
        #expect(movedMask.code(atDocument: origin + shift) == 47183)
        #expect(movedMask.identity == originalMask.identity)
        session.undo()
        #expect(session.document.size == originalSize)
        let restored = try #require(session.document.activeLayer?.raster)
        assertShared(before, restored, at: TileCoord(x: 2, y: 0))
        #expect(restored.exact16Pixel(at: extensionPixel) == low)
    }

    @Test func selectionMoveReplacesTransparentPixelsAndRestoresIdentity() throws {
        let session = makeSession()
        session.setSelection(Selection(rect: IntRect(x: 8, y: 10, width: 2, height: 1), canvas: session.document.size),
                             name: "Select Two")
        let initial = try #require(session.document.activeLayer?.raster)
        let entry = session.history.current.id
        session.setActiveTool(.move)
        session.options.selection.autoSelectLayer = false
        let move = session.activeTool
        let from = ToolEvent(location: a.cgPoint, modifiers: [.control])
        let to = ToolEvent(location: b.cgPoint, modifiers: [.control])
        move.mouseDown(from, session)
        move.mouseDragged(to, session)
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: b) == hidden)
        move.cancelPending(session)
        let restored = try #require(session.document.activeLayer?.raster)
        assertShared(initial, restored, at: TileCoord(x: 0, y: 0))
        #expect(restored.exact16Pixel(at: a) == hidden)

        move.mouseDown(from, session)
        move.mouseDragged(to, session)
        move.mouseUp(from, session)
        let identity = try #require(session.document.activeLayer?.raster)
        assertShared(initial, identity, at: TileCoord(x: 0, y: 0))
        #expect(session.history.current.id == entry)

        move.mouseDown(from, session)
        move.mouseUp(to, session)
        let moved = try #require(session.document.activeLayer?.raster)
        #expect(moved.exact16Pixel(at: a) == .zero)
        #expect(moved.exact16Pixel(at: b) == hidden)
        #expect(moved.exact16Pixel(at: c) == low)
        #expect(moved.exact16Pixel(at: origin) == hidden)
        assertShared(initial, moved, at: TileCoord(x: 1, y: 0))
        session.undo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: c) == opaque)
        session.redo()
        #expect(session.document.activeLayer?.raster?.exact16Pixel(at: c) == low)
    }

    @Test func featheredMoveRecombinesOpaqueCoverageAndRestoresTheBaseline() throws {
        let session = makeSession()
        let trailing = IntPoint(x: c.x + 1, y: c.y)
        let id = try #require(session.document.activeLayerID)
        session.perform("Prepare coverage") { document in
            document.updateLayer(id) {
                $0.withPixels { raster in
                    raster.editExact16(in: IntRect(origin: b, size: IntSize(width: 2, height: 1))) { _, _ in opaque }
                }
            }
        }
        var mask = GrayBuffer(size: session.document.size)
        mask[b.x, b.y] = 128
        mask[c.x, c.y] = 128
        session.setSelection(Selection(mask: mask), name: "Feathered edge")
        session.setActiveTool(.move)
        session.options.selection.autoSelectLayer = false
        let tool = session.activeTool
        let base = try #require(session.document.activeLayer?.raster)
        let from = ToolEvent(location: b.cgPoint, modifiers: [.control])
        let to = ToolEvent(location: c.cgPoint, modifiers: [.control])
        let history = session.history.current.id
        tool.mouseDown(from, session)
        tool.mouseDragged(to, session)
        let preview = try #require(session.document.activeLayer?.raster)
        #expect(preview.exact16Pixel(at: c) == opaque)
        #expect(preview.exact16Pixel(at: trailing) == SIMD4(opaque.x, opaque.y, opaque.z, 32896))
        tool.cancelPending(session)
        let cancelled = try #require(session.document.activeLayer?.raster)
        assertShared(base, cancelled, at: TileCoord(x: 0, y: 0))

        tool.mouseDown(from, session)
        tool.mouseDragged(to, session)
        tool.mouseUp(from, session)
        #expect(session.history.current.id == history)
        let unchanged = try #require(session.document.activeLayer?.raster)
        assertShared(base, unchanged, at: TileCoord(x: 0, y: 0))

        tool.mouseDown(from, session)
        tool.mouseUp(to, session)
        let moved = try #require(session.document.activeLayer?.raster)
        #expect(moved.exact16Pixel(at: b) == opaque)
        #expect(moved.exact16Pixel(at: c) == opaque)
        #expect(moved.exact16Pixel(at: trailing) == SIMD4(opaque.x, opaque.y, opaque.z, 32896))
        #expect(moved.exact16Pixel(at: a) == hidden)
        assertShared(base, moved, at: TileCoord(x: 1, y: 0))
        session.undo()
        let undone = try #require(session.document.activeLayer?.raster)
        assertShared(base, undone, at: TileCoord(x: 0, y: 0))
    }

    @Test func layerViaAndClipboardRespectHardSelectionAndDestination() async throws {
        let source = makeSession()
        let original = try #require(source.document.activeLayer?.raster)
        let area = IntRect(x: 8, y: 10, width: 2, height: 1)
        let id = try #require(source.document.activeLayerID)
        source.layerVia(cut: false)
        let complete = try #require(source.document.activeLayer?.raster)
        #expect(complete.exact16Pixel(at: origin) == hidden)
        assertShared(original, complete, at: TileCoord(x: 1, y: 0))
        source.undo()
        source.setSelection(Selection(rect: area, canvas: source.document.size), name: "Select Two")
        source.layerVia(cut: false)
        let copied = try #require(source.document.activeLayer?.raster)
        #expect(copied.exact16Pixel(at: a) == hidden)
        #expect(copied.exact16Pixel(at: b) == low)
        #expect(copied.exact16Pixel(at: c) == .zero)
        assertShared(original, try #require(source.document.layer(id)?.raster), at: TileCoord(x: 0, y: 0))
        source.undo()
        source.layerVia(cut: true)
        let cut = try #require(source.document.activeLayer?.raster)
        let remaining = try #require(source.document.layer(id)?.raster)
        #expect(cut.exact16Pixel(at: a) == hidden && cut.exact16Pixel(at: b) == low)
        #expect(remaining.exact16Pixel(at: a) == .zero && remaining.exact16Pixel(at: b) == .zero)
        #expect(remaining.exact16Pixel(at: c) == opaque && remaining.exact16Pixel(at: origin) == hidden)
        assertShared(original, remaining, at: TileCoord(x: 1, y: 0))
        source.undo()

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        try #require(board.availableType(from: [EditorSession.exact16ClipboardType]) != nil)
        let exact = makeSession(format: .rgba16u)
        exact.viewport.center = b.cgPoint
        await exact.paste(from: board)?.value
        #expect(exact.document.activeLayer?.raster?.exact16Pixel(at: a) == hidden)
        #expect(exact.document.activeLayer?.raster?.exact16Pixel(at: b) == low)
        let half = makeSession()
        let before = half.history.current.id
        await half.paste(from: board)?.value
        #expect(half.history.current.id != before)
        #expect(half.document.activeLayer?.raster?.surface.format == .rgba16f)
        #expect(half.statusMessage?.contains("half-float") == true)
        let otherProfile = makeSession(format: .rgba16u, profile: .adobeRGB)
        otherProfile.viewport.center = b.cgPoint
        let otherEntry = otherProfile.history.current.id
        await otherProfile.paste(from: board)?.value
        #expect(otherProfile.history.current.id != otherEntry)
        let converted = try #require(otherProfile.document.activeLayer?.raster?.exact16Pixel(at: a))
        #expect(converted.w == 0 && converted != .zero && converted != hidden)
        source.cut(to: board)
        #expect(source.document.activeLayer?.raster?.exact16Pixel(at: a) == .zero)
        assertShared(original, try #require(source.document.activeLayer?.raster), at: TileCoord(x: 1, y: 0))
        source.undo()
    }

    @Test(arguments: [false, true])
    func featheredClipboardAndLayerViaWeightOnlyAlpha(cut: Bool) throws {
        let session = makeSession()
        let original = try #require(session.document.activeLayer?.raster)
        let id = try #require(session.document.activeLayerID)
        var selection = GrayBuffer(size: session.document.size)
        selection[a.x, a.y] = 225
        selection[b.x, b.y] = 47
        selection[c.x, c.y] = 138
        session.setSelection(Selection(mask: selection), name: "Feathered Edge")
        #expect(session.availability.copyPixels == nil)
        #expect(session.availability.cutPixels == nil)

        func expected(_ pixel: SIMD4<UInt16>, weight: UInt8) -> SIMD4<UInt16> {
            SIMD4(pixel.x, pixel.y, pixel.z, UInt16((Double(pixel.w) * Double(weight) / 255).rounded()))
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        if cut { session.cut(to: board) } else { session.copy(to: board) }
        let png = try #require(board.data(forType: .png))
        let decoded = try #require(try DocumentIO.decodeExact16Clipboard(png))
        let clipboard = try #require(decoded.activeLayer?.raster)
        func checkSource() throws {
            let remaining = try #require(session.document.layer(id)?.raster)
            for (point, pixel) in [(a, hidden), (b, low), (c, opaque)] {
                let weight = selection[point.x, point.y]
                #expect(remaining.exact16Pixel(at: point) == (cut ? expected(pixel, weight: 255 - weight) : pixel))
            }
            #expect(remaining.exact16Pixel(at: origin) == hidden)
            assertShared(original, remaining, at: TileCoord(x: 1, y: 0))
        }
        try checkSource()
        if cut {
            session.undo()
            assertShared(original, try #require(session.document.activeLayer?.raster), at: TileCoord(x: 0, y: 0))
            session.redo()
            try checkSource()
            session.undo()
        }

        session.layerVia(cut: cut)
        let result = try #require(session.document.activeLayer?.raster)
        for (point, pixel) in [(a, hidden), (b, low), (c, opaque)] {
            let wanted = expected(pixel, weight: selection[point.x, point.y])
            #expect(clipboard.exact16Pixel(at: point - a) == wanted)
            #expect(result.exact16Pixel(at: point) == wanted)
        }
        #expect(result.exact16Pixel(at: far) == .zero)
        try checkSource()
        session.undo()
        assertShared(original, try #require(session.document.activeLayer?.raster), at: TileCoord(x: 0, y: 0))
        session.redo()
        let restored = try #require(session.document.activeLayer?.raster)
        assertShared(result, restored, at: TileCoord(x: 0, y: 0))
        try checkSource()
    }

    @Test func placementSharesTheSourceStorage() async throws {
        let document = makeSession(format: .rgba16u).document
        let original = try #require(document.activeLayer?.raster)
        let exact = makeSession(format: .rgba16u)
        let center = CGPoint(x: 200, y: 190)
        await exact.placeImage(document, named: "Placed", centeredAt: center)?.value
        let placed = try #require(exact.document.activeLayer?.raster)
        let delta = IntPoint(x: 200 - document.size.width / 2, y: 190 - document.size.height / 2)
        #expect(placed.exact16Pixel(at: a + delta) == hidden)
        #expect(placed.exact16Pixel(at: origin + delta) == hidden)
        assertShared(original, placed, at: TileCoord(x: 0, y: 0))
        let half = makeSession()
        await half.placeImage(document, named: "Placed", centeredAt: center)?.value
        #expect(half.document.activeLayer?.raster?.surface.format == .rgba16f)
        #expect(half.document.activeLayer?.raster?.pixel(atDocument: a + delta) == .zero)
        let other = makeSession(format: .rgba16u, profile: .adobeRGB)
        await other.placeImage(document, named: "Placed", centeredAt: center)?.value
        #expect(other.document.activeLayer?.raster?.exact16Pixel(at: a + delta)?.w == 0)
        let regular = Document(size: document.size, pixelFormat: .rgba16f)
        await exact.placeImage(regular, named: "Placed", centeredAt: center)?.value
        #expect(exact.document.activeLayer?.raster?.surface.format == .rgba16u)
    }

    private func makeSession(format: PixelFormat = .rgba16f, profile: WorkingColorProfile = .sRGB) -> EditorSession {
        let size = IntSize(width: 530, height: 300)
        var raster = RasterContent(format: .rgba16u, at: origin)
        raster.declaredExtent = IntRect(size: IntSize(width: 534, height: 300))
        for (point, words) in [(origin, hidden), (a, hidden), (b, low), (c, opaque),
                               (far, low), (IntPoint(x: 530, y: 19), opaque)] {
            raster.editExact16(in: IntRect(origin: point, size: .init(width: 1, height: 1))) { _, _ in words }
        }
        let layer = Layer(name: "Source", content: .pixels(raster))
        let doc = Document(size: size, workingProfile: profile, pixelFormat: format, layers: [layer])
        return EditorSession(document: doc, name: "Geometry", app: AppModel())
    }

    private func assertShared(_ before: RasterContent, _ after: RasterContent, at coord: TileCoord) {
        #expect(after.surface.tiles[coord]?.version == before.surface.tiles[coord]?.version)
        #expect(after.surface.tiles[coord]?.storage === before.surface.tiles[coord]?.storage)
    }
}
