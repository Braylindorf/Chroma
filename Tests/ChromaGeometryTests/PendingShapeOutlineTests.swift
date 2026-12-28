import AppKit
@testable import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaTools
@testable import ChromaUI
import CoreGraphics
import Foundation
import Testing

/// Releasing an edited outline of a large curved shape while the worker still draws it. Nothing gives the main queue a
/// turn between the drag and the release, so the pixels can't have arrived by then.
@MainActor @Suite(.serialized) struct PendingShapeOutlineTests {
    private static let corner = CGPoint(x: 560, y: 420), end = CGPoint(x: 500.5, y: 380.25)
    private static func curve() -> Subpath {
        Subpath(anchors: [
            PathAnchor(CGPoint(x: 40, y: 40), in: CGPoint(x: 10, y: 120), out: CGPoint(x: 180, y: 8)),
            PathAnchor(CGPoint(x: 560, y: 40)),
            PathAnchor(corner),
            PathAnchor(CGPoint(x: 40, y: 420), in: CGPoint(x: 200, y: 460), out: CGPoint(x: 10, y: 300))
        ], isClosed: true)
    }

    private func fixture(_ format: PixelFormat = .rgba8, tool: ToolID = .directSelection, _ outline: Subpath = curve(),
                         style: (inout ShapeContent) -> Void = { _ in }) throws -> PenShapeFixture {
        var document = ChromaCore.Document(size: IntSize(width: 640, height: 480), pixelFormat: format, background: .clear)
        var shape = ShapeContent(kind: .cubicPath(try #require(CubicOutline(subpaths: [outline]))), rect: .zero, fill: RGBA(r: 0, g: 0.4, b: 1))
        style(&shape)
        let drawn = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: format)
        let layer = Layer(name: "Curve", content: .shape(shape, rendered: drawn))
        document.layers.append(layer)
        document.setActiveLayer(layer.id)
        let f = try PenShapeFixture(document)
        f.session.viewport = Viewport(zoom: 1, center: CGPoint(x: 320, y: 240))
        f.session.perform("Opacity") { $0.layers[0].opacity = 0.5 }
        f.session.setActiveTool(tool)
        return f
    }

    private func versions(_ f: PenShapeFixture) -> [TileCoord: UInt64]? { f.raster?.surface.tiles.mapValues(\.version) }

    /// Every byte of the layer is what a release that drew the shape itself would have left.
    private func checkBytes(_ f: PenShapeFixture, _ when: String = "", raster saved: RasterContent? = nil) throws {
        let shape = try #require(f.shape), raster = try #require(saved ?? f.raster), document = f.session.document
        var original = shape
        original.kind = .cubicPath(try #require(CubicOutline(subpaths: [PenShapeFixture.outline(f.session.history.entries[0].document.activeLayer)?.first ?? Self.curve()])))
        let baseline = ShapeRenderer.render(original, colorSpace: document.colorSpace, format: document.pixelFormat)
        let reference = ShapeRenderer.render(shape, colorSpace: document.colorSpace, format: document.pixelFormat, retaining: baseline)
        #expect(raster.offset == reference.offset && raster.surface.format == reference.surface.format, "\(when)")
        #expect(raster.surface.tiles.keys == reference.surface.tiles.keys, "\(when)")
        for (key, tile) in reference.surface.tiles {
            let same = raster.surface.tiles[key]?.withUnsafeBytes { drawn in tile.withUnsafeBytes { $0.elementsEqual(drawn) } }
            #expect(same == true, "\(when): tile \(key)")
        }
    }

    @Test(arguments: [PixelFormat.rgba8, .rgba16u, .rgba16f, .rgba32f])
    func theReleaseLeavesTheDrawingToTheWorker(_ format: PixelFormat) async throws {
        let f = try fixture(format), s = f.session, before = versions(f)
        f.down(Self.corner.x, Self.corner.y)
        f.drag(530, 400)
        f.up(Self.end.x, Self.end.y)
        try #require(f.tool.hasPendingState, "the event drew and committed the shape")
        #expect(versions(f) == before && f.outline == [Self.curve()] && f.step == 1)
        #expect(f.tool.overlay(s).contains { if case .pathGeometry(let path, _) = $0 { path.subpaths[0].anchors[2].point == Self.end } else { false } })
        // The pointer goes on moving, and the mouse-up doesn't count twice.
        f.move(300, 200)
        f.drag(100, 100)
        f.up(100, 100)
        #expect(await eventually { !f.tool.hasPendingState })
        var expected = Self.curve()
        expected.anchors[2] = PathAnchor(Self.end)
        #expect(f.outline == [expected])
        #expect(s.history.entries.map(\.name) == ["Open", "Opacity", "Direct Selection"])
        #expect(f.tool.overlay(s).contains { if case .pathGeometry(_, let marks) = $0 { marks == [PathAnchorIndex(subpath: 0, anchor: 2)] } else { false } })
        try checkBytes(f)
        f.checkSettled()
        s.undo()
        #expect(f.outline == [Self.curve()] && versions(f) == before)
        s.redo()
        #expect(f.outline == [expected])
        try checkBytes(f, "redone")
        f.checkSettled("redone")
    }

    /// Exact 16-bit pixels share the tiles that come out the same. The notch leaves the raster where it was, because
    /// Quartz places every edge a little differently in another one.
    @Test func aReleaseKeepsTheTilesItLeavesAlone() async throws {
        let points = [CGPoint(x: 20, y: 20), CGPoint(x: 620, y: 20), CGPoint(x: 620, y: 460), CGPoint(x: 560, y: 380), CGPoint(x: 20, y: 460)]
        let f = try fixture(.rgba16u, Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)), before = try #require(versions(f))
        f.dragged(points[3], CGPoint(x: 555.5, y: 370.25))
        try #require(f.tool.hasPendingState)
        #expect(await eventually { !f.tool.hasPendingState })
        let after = try #require(versions(f))
        for key in [TileCoord(x: 0, y: 0), TileCoord(x: 1, y: 0), TileCoord(x: 2, y: 0)] {
            #expect(before[key] != nil && after[key] == before[key], "tile \(key) was drawn again")
        }
        #expect(after[TileCoord(x: 2, y: 1)] != before[TileCoord(x: 2, y: 1)])
        try checkBytes(f)
        f.checkSettled()
    }

    /// A shape whose outline alone doesn't show how much it paints.
    struct Sized: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var points: [CGPoint]
        var handle: CGPoint?
        let anchor: Int
        let end: CGPoint
        var stroke = 0.0
        var transform = CGAffineTransform.identity

        var outline: Subpath {
            var anchors = points.map { PathAnchor($0) }
            if let handle { anchors[0] = PathAnchor(points[0], out: handle) }
            return Subpath(anchors: anchors, isClosed: true)
        }
        @MainActor func release(_ f: PenShapeFixture) {
            f.dragged(points[anchor].applying(transform), end.applying(transform))
        }
        func style(_ shape: inout ShapeContent) {
            shape.transform = transform
            guard stroke > 0 else { return }
            shape.stroke = RGBA(r: 1, g: 0, b: 0)
            shape.strokeWidth = stroke
            shape.strokeAlignment = .outside
        }
    }
    nonisolated private static let wedge = [CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 10), CGPoint(x: 110, y: 82)]
    nonisolated static let large = [
        Sized(testDescription: "a handle past the largest raster", points: [CGPoint(x: 10, y: 10), CGPoint(x: 420, y: 10), CGPoint(x: 420, y: 410)],
              handle: CGPoint(x: 10, y: 31_000), anchor: 2, end: CGPoint(x: 417, y: 408)),
        Sized(testDescription: "wider than a frame, narrower than the largest raster",
              points: [CGPoint(x: 10, y: 10), CGPoint(x: 30_110, y: 10), CGPoint(x: 30_110, y: 118), CGPoint(x: 10, y: 118)],
              anchor: 3, end: CGPoint(x: 12, y: 116)),
        Sized(testDescription: "sharp corners of a thick outside stroke", points: wedge, anchor: 2, end: CGPoint(x: 107, y: 80), stroke: 70),
        Sized(testDescription: "the same, slanted", points: wedge, anchor: 2, end: CGPoint(x: 107, y: 80), stroke: 45,
              transform: CGAffineTransform(a: 1, b: 0, c: 1, d: 1, tx: 0, ty: 0))
    ]

    @Test(arguments: large) func whateverMayBeLargeIsLeftToTheWorker(_ sized: Sized) async throws {
        let f = try fixture(.rgba8, sized.outline, style: sized.style), before = versions(f)
        sized.release(f)
        try #require(f.tool.hasPendingState, "the event drew and committed the shape")
        #expect(versions(f) == before && f.outline == [sized.outline] && f.step == 1)
        #expect(await eventually { !f.tool.hasPendingState })
        let shape = try #require(f.shape), painted = try #require(ShapeRenderer.inkBounds(of: shape))
        #expect(f.step == 2 && painted.width * painted.height > 65_536 && f.raster?.surface.tiles.isEmpty == false)
        #expect(f.outline?[0].anchors[sized.anchor].point == sized.end)
        try checkBytes(f)
        f.checkSettled()
    }

    /// Stored in the shape's own space, 254 comes back as slightly more, so the raster is 257 pixels wide instead of 256.
    @Test func roundingDoesNotMakeALargeShapeLookSmall() async throws {
        let points = [CGPoint.zero, CGPoint(x: 3000, y: 0), CGPoint(x: 3000, y: 200)]
        let f = try fixture(.rgba8, Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)) {
            $0.transform = CGAffineTransform(scaleX: 0.06, y: 1)
        }
        f.dragged(CGPoint(x: 180, y: 200), CGPoint(x: 254, y: 254))
        try #require(f.tool.hasPendingState, "the event drew and committed the shape")
        #expect(await eventually { !f.tool.hasPendingState })
        #expect(try #require(f.shape.flatMap { ShapeRenderer.inkBounds(of: $0) }).maxX > 254)
        try checkBytes(f)
        f.checkSettled()
    }

    @Test(arguments: [0.0, 3.0]) func aSmallShapeCommitsInsideTheEvent(stroke: Double) throws {
        let small = Sized(testDescription: "small", points: Self.wedge, anchor: 2, end: CGPoint(x: 107, y: 80), stroke: stroke)
        let f = try fixture(.rgba8, small.outline, style: small.style)
        small.release(f)
        #expect(!f.tool.hasPendingState && f.step == 2 && f.outline?[0].anchors[2].point == small.end)
        try checkBytes(f)
        f.checkSettled()
    }

    @Test func aShapeThatIsAlreadyDrawnCommitsInsideTheEvent() async throws {
        let f = try fixture()
        f.down(Self.corner.x, Self.corner.y)
        f.drag(Self.end.x, Self.end.y)
        #expect(await eventually { f.outline?[0].anchors[2].point == Self.end })
        let drawn = versions(f)
        f.up(Self.end.x, Self.end.y)
        #expect(f.step == 2 && versions(f) == drawn)
        f.checkSettled()

        // A move by whole pixels takes the drawn pixels along.
        let moved = try fixture(tool: .pathSelection), tiles = versions(moved)
        moved.dragged(CGPoint(x: 300, y: 240), CGPoint(x: 310, y: 237))
        #expect(moved.step == 2 && versions(moved) == tiles)
        moved.checkSettled()
    }

    enum Next: CaseIterable {
        case undo, undoTwice, redo, history, save, newLayer, delete, escape, `return`, nudge, deleteAnchor, press, clickAway, tool, sibling, close, hide, transform, opacity
    }

    /// Saves as the Save command does. The file holds the finished shape and its pixels.
    private func save(_ f: PenShapeFixture) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".chroma")
        defer { try? FileManager.default.removeItem(at: url) }
        var saved: Bool?
        DocumentActions.write(f.session, to: url, format: .chroma) { saved = $0 }
        await DocumentActions.waitForWrites()
        #expect(await eventually { saved != nil })
        #expect(saved == true && !f.session.isDirty)
        let layer = try #require(try DocumentIO.read(from: url).activeLayer)
        #expect(PenShapeFixture.outline(layer)?[0].anchors[2].point == Self.end)
        #expect(layer.shapeContent == f.shape && layer.raster != nil)
        try checkBytes(f, "saved", raster: layer.raster)
    }

    /// Closes the window. The outline is the only change, so the question shows that closing counted it.
    private func close(_ f: PenShapeFixture) async throws {
        let s = f.session
        _ = NSApplication.shared
        MainRunLoop.keepRunning()
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 500, height: 300), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        s.app.present(s)
        SessionWindows.shared.register(window, for: s)
        defer {
            for sheet in window.sheets { window.endSheet(sheet) }
            window.close()
            s.app.close(s)
        }
        window.performClose(nil)
        #expect(s.isDirty && f.outline?[0].anchors[2].point == Self.end)
        #expect(await eventually { window.attachedSheet != nil })
        let question = try #require(window.attachedSheet, "closed without asking to save")
        #expect(SessionWindows.shared.window(for: s) === window)
        window.endSheet(question, returnCode: .alertThirdButtonReturn)
        #expect(await eventually { SessionWindows.shared.window(for: s) == nil })
    }

    /// What comes next finds the same document as after a release that drew the shape itself.
    @Test(arguments: Next.allCases)
    func whatComesNextFindsTheFinishedShape(_ next: Next) async throws {
        func run(waiting: Bool) async throws -> ([String], Int, [Subpath]?, [String], PenShapeFixture) {
            let f = try fixture(), s = f.session, id = try #require(f.active?.id)
            // Only the released outline is left to save.
            if next == .save || next == .close { s.markSavedAtCurrentState() }
            f.down(Self.corner.x, Self.corner.y)
            f.drag(530, 400)
            f.up(Self.end.x, Self.end.y)
            if waiting { #expect(await eventually { !f.tool.hasPendingState }) }
            else { try #require(f.tool.hasPendingState) }
            switch next {
            case .undo: s.undo()
            case .undoTwice: s.undo(); s.undo()
            case .redo: s.redo()
            case .history: s.jumpToHistory(0)
            case .save: try await save(f)
            case .newLayer: s.newLayer(); s.selectLayer(id)
            case .delete: s.deleteLayers([id]); s.undo()
            case .escape: f.key(.escape)
            case .return: f.key(.return)
            case .nudge: #expect(f.key(.right))
            case .deleteAnchor: #expect(f.key(.delete))
            case .press:
                f.dragged(CGPoint(x: 40, y: 40), CGPoint(x: 70, y: 66))
                #expect(s.history.entries.count == 4 || f.tool.hasPendingState)
                s.endPendingToolEdits()
            case .clickAway: f.click(300, 240)
            case .tool: s.setActiveTool(.brush)
            case .sibling: s.setActiveTool(.pathSelection)
            case .close: try await close(f)
            case .hide: s.setVisibility(id, false); s.setVisibility(id, true)
            case .transform: s.beginLayerTransform(); #expect(f.key(.escape))
            case .opacity: s.setOpacity(id, 0.5, commit: true)
            }
            // Whatever was on its way to the main queue has arrived.
            try await Task.sleep(for: .milliseconds(40))
            #expect(!f.tool.hasPendingState)
            f.checkSettled("\(next)")
            try checkBytes(f, "\(next)")
            return (s.history.entries.map(\.name), s.history.currentIndex, f.outline, f.names, f)
        }
        let settled = try await run(waiting: true), pending = try await run(waiting: false)
        #expect(settled.0 == pending.0 && settled.1 == pending.1 && settled.2 == pending.2 && settled.3 == pending.3,
                "\(settled.0) \(settled.1) against \(pending.0) \(pending.1)")
    }

    /// The keys that choose tools and colors have no need of the shape.
    @Test func otherKeysDoNotWait() throws {
        let f = try fixture()
        f.dragged(Self.corner, Self.end)
        #expect(!f.key(.character("x")) && f.tool.hasPendingState && f.step == 1)
        f.session.endPendingToolEdits()
        f.checkSettled()
    }

    /// Bypasses the command boundary, which would finish the shape first.
    @Test(arguments: [true, false]) func aReleaseNeverOverwritesAnotherEdit(delivered: Bool) async throws {
        let f = try fixture(), s = f.session, id = try #require(f.active?.id)
        f.dragged(Self.corner, Self.end)
        try #require(f.tool.hasPendingState)
        s.document.updateLayer(id) { $0.name = "Replaced" }
        s.commit("Replacement")
        if delivered { #expect(await eventually { !f.tool.hasPendingState }) } else { s.endPendingToolEdits() }
        #expect(f.outline == [Self.curve()] && f.active?.name == "Replaced")
        #expect(s.history.entries.map(\.name) == ["Open", "Opacity", "Replacement"])
        f.checkSettled()
    }

    enum Elsewhere: CaseIterable { case step, disclosure }

    /// Bypasses the command boundary while the drag shows its preview. A step records what is on show, and folding a group
    /// records nothing. Either way the layer ends as the current step has it.
    @Test(arguments: Elsewhere.allCases) func aDragEndedByAnotherChangeLeavesTheCurrentStep(_ change: Elsewhere) async throws {
        let f = try fixture(), s = f.session, id = try #require(f.active?.id)
        s.newGroup()
        let group = try #require(s.document.activeLayerID)
        s.selectLayer(id)
        let step = f.step
        f.down(Self.corner.x, Self.corner.y)
        f.drag(530, 400)
        let shown = CGPoint(x: 530, y: 400)
        #expect(await eventually { f.outline?[0].anchors[2].point == shown })
        switch change {
        case .step:
            s.document.updateLayer(id) { $0.name = "Replaced" }
            s.commit("Replacement")
        case .disclosure: s.setGroupDisclosure(group, expanded: false)
        }
        f.up(Self.end.x, Self.end.y)
        #expect(f.step == (change == .step ? step + 1 : step))
        #expect(f.outline?[0].anchors[2].point == (change == .step ? shown : Self.corner))
        f.checkSettled("\(change)")
        try checkBytes(f, "\(change)")
    }

    /// Whether its pixels fit takes drawing the outline, so the worker finds out.
    @Test(arguments: [true, false]) func aShapeTooLargeIsRefusedOnceTheWorkerKnows(delivered: Bool) async throws {
        let f = try fixture(), s = f.session, before = DocPrint(s.document)
        f.dragged(Self.corner, CGPoint(x: 60_000, y: 420))
        try #require(f.tool.hasPendingState && s.statusMessage == nil)
        if delivered { #expect(await eventually { !f.tool.hasPendingState }) } else { s.endPendingToolEdits() }
        #expect(s.statusMessage == ShapeOutlineEditor.unsupported)
        #expect(DocPrint(s.document) == before && f.step == 1)
        f.checkSettled()
    }

    /// The preview draws nothing for a shape no layer can hold, and that is no reason to keep it.
    @Test func aShapeTooLargeIsRefusedAfterItsPreviewToo() async throws {
        let f = try fixture(), s = f.session, before = DocPrint(s.document)
        f.down(Self.corner.x, Self.corner.y)
        f.drag(60_000, 420)
        #expect(await eventually { f.outline?[0].anchors[2].point.x == 60_000 })
        f.up(60_000, 420)
        #expect(s.statusMessage == ShapeOutlineEditor.unsupported)
        #expect(DocPrint(s.document) == before && f.step == 1)
        f.checkSettled()
    }

    /// Without antialiasing a stroke is at least a pixel wide on average. Stretched like this, that is 7,071 pixels
    /// across, which takes a shape 29,000 pixels wide past what a layer holds.
    @Test func aThinHardStrokeCountsAsWideAsItIsDrawn() throws {
        let stretch = CGAffineTransform(a: 100, b: 0, c: 0, d: 0.000002, tx: 0, ty: 0), back = stretch.inverted()
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 400, y: 0), CGPoint(x: 400, y: 100), CGPoint(x: 0, y: 100)]
        let f = try fixture(.rgba8, Subpath(anchors: corners.map { PathAnchor($0.applying(back)) }, isClosed: true)) {
            $0.transform = stretch
            $0.stroke = RGBA(r: 1, g: 0, b: 0)
            $0.strokeWidth = 1
            $0.antialiased = false
        }
        let s = f.session, before = DocPrint(s.document)
        try #require(f.raster?.surface.tiles.isEmpty == false)
        f.dragged(corners[2], CGPoint(x: 29_000, y: 100))
        s.endPendingToolEdits()
        #expect(s.statusMessage == ShapeOutlineEditor.unsupported)
        #expect(DocPrint(s.document) == before && f.step == 1)
        f.checkSettled()
        // Narrower, the same drag is an ordinary step.
        f.dragged(corners[2], CGPoint(x: 20_000, y: 100))
        s.endPendingToolEdits()
        #expect(f.step == 2 && f.raster?.surface.tiles.isEmpty == false)
        f.checkSettled()
    }

    /// Drawing a large shape point by point, each point its own step.
    @Test func thePenGoesOnFromAnAnchorThatIsStillBeingDrawn() throws {
        let f = try fixture(tool: .pen), s = f.session
        s.options.vector = try s.options.vector.drawingPenShapes()
        let points = [CGPoint(x: 20, y: 20), CGPoint(x: 600, y: 30), CGPoint(x: 590, y: 460), CGPoint(x: 30, y: 450)]
        for point in points { f.click(point.x, point.y) }
        #expect(f.tool.hasPendingState)
        f.click(20, 20)
        s.endPendingToolEdits()
        #expect(f.outline?.count == 1 && f.outline?[0].isClosed == true && f.outline?[0].anchors.map(\.point) == points)
        #expect(f.step == 6)
        try checkBytes(f)
        f.checkSettled()
        s.undo()
        #expect(f.outline?[0].isClosed == false && f.outline?[0].anchors.count == 4)
    }
}
