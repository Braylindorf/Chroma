import AppKit
import ChromaCore
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
import IOSurface
import Testing

/// What the canvas shows while Color Range is open, read from what it draws, and how that goes away.
/// Each test runs in a process of its own, as in `ColorRangeDialogTests`.
@Suite(.serialized) struct ColorRangePreviewTests {
    @Test func edgesTakeThePlaceOfTheSelectionOutline() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().edgesTakeThePlaceOfTheSelectionOutline() }
    }

    @Test(arguments: [false, true]) func overlayAndMaskCoverTheDocument(gray: Bool) async {
        await #expect(processExitsWith: .success) { [gray = gray as Bool] in
            try await ColorRangeDialogChecks().overlayAndMaskCoverTheDocument(gray: gray)
        }
    }

    @Test func nothingShowsUntilAskedFor() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().nothingShowsUntilAskedFor() }
    }

    @Test func anUnfinishedToolEditStaysUnderThePreview() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().anUnfinishedToolEditStaysUnderThePreview() }
    }

    enum Leaving: String, CaseIterable, Codable, Sendable { case ok, cancel, escape, document, window, dialogReplaced }
    @Test(arguments: Leaving.allCases) func thePreviewGoesInEveryWayItShould(_ way: Leaving) async {
        await #expect(processExitsWith: .success) { [way = way as Leaving] in
            try await ColorRangeDialogChecks().thePreviewGoesInEveryWayItShould(way)
        }
    }

    /// However many settings a drag passes over, the previews end on the last one.
    @Test func aFastSliderDragEndsOnItsLastValue() async {
        await #expect(processExitsWith: .success) { try await ColorRangeDialogChecks().aFastSliderDragEndsOnItsLastValue() }
    }

    @Test func aLargeMaskIsScaledDown() throws {
        let size = IntSize(width: 5000, height: 40)
        let selection = Selection(rect: IntRect(x: 2500, y: 0, width: 2500, height: 40), canvas: size)
        let image = try #require(SelectionPreview(selection, style: .mask)?.image)
        #expect(image.width == SelectionPreview.maxSide && image.height == 33)
        #expect(image.bgra(IntPoint(x: 10, y: 10)) == SIMD4(0, 0, 0, 255) && image.bgra(IntPoint(x: 4000, y: 10)) == SIMD4(repeating: 255))
        #expect(SelectionPreview(selection, style: .none) == nil)
    }
}

private extension IOSurface {
    /// Blue, green, red and alpha, as the window server reads them.
    func bgra(_ p: IntPoint) -> SIMD4<UInt8> {
        lock(options: .readOnly, seed: nil)
        defer { unlock(options: .readOnly, seed: nil) }
        return baseAddress.loadUnaligned(fromByteOffset: p.y * bytesPerRow + p.x * 4, as: SIMD4<UInt8>.self)
    }
}

extension ColorRangeDialogChecks {
    private static let original = Selection(rect: IntRect(x: 0, y: 0, width: 2, height: 2), canvas: size)

    private func openCanvas(_ style: SelectionPreview.Style, selected: Bool = true) throws -> CanvasBesidePanel {
        ColorRangeModel.lastStyle = style
        var document = Self.document()
        if selected { document.selection = Self.original }
        return try CanvasBesidePanel(document)
    }

    /// The mask the canvas outlines with marching ants.
    private func edges(_ view: CanvasBesidePanel) -> [UInt8]? { view.canvas.renderer.selection?.mask.data }

    /// The layer laid over the document, if any.
    private func layer(_ view: CanvasBesidePanel) -> CALayer? {
        view.canvas.overlay.layer?.sublayers?.first { !$0.isHidden && $0.contents is IOSurface }
    }
    private func image(_ view: CanvasBesidePanel) -> IOSurface? { layer(view)?.contents as? IOSurface }

    private func expectUnchanged(_ session: EditorSession, _ revision: UInt64) {
        #expect(session.document.selection == Self.original && session.documentRevision == revision)
        #expect(session.history.entries.count == 1 && !session.isDirty)
    }

    func edgesTakeThePlaceOfTheSelectionOutline() async throws {
        let view = try openCanvas(.edges)
        defer { view.close() }
        let revision = view.session.documentRevision
        #expect(edges(view) == Self.original.mask.data)
        let dialog = try await open(view)
        #expect(dialog.elements.first { $0.role == .popUpButton }?.value == "Selection edges")
        try turnOn("Sample color", dialog)
        view.click(Self.red.x, Self.red.y)
        #expect(await view.wait { edges(view) == mask(Self.red) })
        view.click(Self.blue.x, Self.blue.y, .shift)
        #expect(await view.wait { edges(view) == mask(Self.red, Self.blue) }, "it follows the colors")
        toggle("Invert", dialog)
        #expect(await view.wait { edges(view) == mask(Self.red, Self.blue, inverted: true) })
        #expect(image(view) == nil)
        expectUnchanged(view.session, revision)
        try await press("Cancel", dialog, view)
        #expect(edges(view) == Self.original.mask.data, "the document's own outline is back")
        expectUnchanged(view.session, revision)
    }

    func overlayAndMaskCoverTheDocument(gray: Bool) async throws {
        let view = try openCanvas(gray ? .mask : .overlay)
        defer { view.close() }
        let session = view.session, revision = session.documentRevision
        let dialog = try await open(view)
        try turnOn("Sample color", dialog)
        view.click(Self.blue.x, Self.blue.y)
        let selected: SIMD4<UInt8> = gray ? SIMD4(repeating: 255) : .zero
        #expect(await view.wait { image(view)?.bgra(Self.blue.origin) == selected && image(view)?.bgra(Self.green.origin) != selected })
        let surface = try #require(image(view))
        let covered = surface.bgra(Self.green.origin)
        if gray {
            #expect(covered == SIMD4(0, 0, 0, 255))
        } else {
            #expect(covered.w == 128 && covered.z == 128 && covered.x < 40 && covered.y < 40, "half red: \(covered)")
        }
        #expect(surface.width == 12 && surface.height == 8 && edges(view) == nil, "one preview at a time")
        // Every pixel of the mask lies on its pixel of the document, and moves with the view without a new image.
        func isInPlace() -> Bool {
            guard let layer = layer(view) else { return false }
            return [CGPoint.zero, CGPoint(x: 12, y: 8), CGPoint(x: 12, y: 0)].allSatisfy { p in
                let shown = layer.convert(p, to: view.canvas.overlay.layer)
                let expected = session.viewport.documentToView(p, viewSize: view.canvas.bounds.size)
                return abs(shown.x - expected.x) < 0.01 && abs(shown.y - expected.y) < 0.01
            }
        }
        #expect(isInPlace())
        session.viewport.zoom *= 0.5
        session.viewport.rotation += 0.3
        #expect(await view.wait(until: isInPlace) && image(view) === surface)
        expectUnchanged(session, revision)
        try await press("Cancel", dialog, view)
        #expect(image(view) == nil && edges(view) == Self.original.mask.data)
        expectUnchanged(session, revision)
    }

    func nothingShowsUntilAskedFor() async throws {
        let view = try openCanvas(.none)
        defer { view.close() }
        let dialog = try await open(view)
        #expect(dialog.elements.first { $0.role == .popUpButton }?.value == "None")
        try turnOn("Sample color", dialog)
        view.click(Self.red.x, Self.red.y)
        #expect(await view.wait { dialog.shows("1 color") })
        await view.pause()
        #expect(edges(view) == Self.original.mask.data && image(view) == nil)
        try await press("Cancel", dialog, view)
    }

    func anUnfinishedToolEditStaysUnderThePreview() async throws {
        let view = try openCanvas(.overlay)
        defer { view.close() }
        let session = view.session
        session.selectTool(.polygonalLasso)
        view.click(2, 2)
        view.click(8, 2)
        try #require(session.pendingTool(for: .polygonalLasso) != nil)
        let marks = session.activeTool.overlay(session).count
        let dialog = try await open(view, fuzziness: nil)
        #expect(await view.wait { image(view) != nil })
        #expect(session.pendingTool(for: .polygonalLasso) != nil && view.canvas.overlay.content.items.count == marks)
        try await press("Cancel", dialog, view)
        #expect(session.pendingTool(for: .polygonalLasso) != nil && session.activeTool.overlay(session).count == marks)
        #expect(session.history.entries.count == 1)
    }

    func thePreviewGoesInEveryWayItShould(_ way: ColorRangePreviewTests.Leaving) async throws {
        for style in [SelectionPreview.Style.edges, .overlay, .mask] {
            let view = try openCanvas(style, selected: false)
            defer { if way != .window { view.close() } }
            let session = view.session
            session.app.activeSession = session
            let dialog = try await open(view)
            try turnOn("Sample color", dialog)
            view.click(Self.red.x, Self.red.y)
            let shows = { style == .edges ? edges(view)?.contains(255) == true : image(view) != nil }
            let gone = { image(view) == nil && edges(view) == nil }
            #expect(await view.wait(until: shows), "\(style)")
            // A result on its way when the dialog goes must not bring the preview back.
            toggle("Invert", dialog)
            switch way {
            case .ok:
                try await press("OK", dialog, view)
                #expect(image(view) == nil && edges(view) == session.document.selection?.mask.data)
                #expect(session.history.entries.count == 2 && edges(view) == mask(Self.red, inverted: true))
                session.undo()
            case .cancel: try await press("Cancel", dialog, view)
            case .escape:
                view.pressEscape(in: dialog.window)
                await view.pause()
                #expect(session.activeDialog != nil && shows(), "the first Escape is the eyedropper's")
                view.pressEscape(in: dialog.window)
                #expect(await view.wait { view.panel.window.attachedSheet == nil })
            case .document:
                session.app.activeSession = EditorSession(document: Document(size: Self.size), name: "Other", app: session.app)
                #expect(await view.wait(until: gone), "\(style)")
                await view.pause()
                #expect(gone(), "\(style)")
                session.app.activeSession = session
                #expect(await view.wait(until: shows), "the dialog is still open on it")
                try await press("Cancel", dialog, view)
            case .window:
                view.close()
            case .dialogReplaced:
                session.activeDialog = .canvasSize
                #expect(gone(), "\(style)")
                await view.pause()
                #expect(gone(), "\(style)")
                session.activeDialog = nil
                #expect(await view.wait { view.panel.window.attachedSheet == nil })
            }
            await view.pause()
            #expect(gone() && session.selectionPreview == nil, "\(style)")
            #expect(session.document.selection == nil)
        }
    }

    func aFastSliderDragEndsOnItsLastValue() async throws {
        let view = try openCanvas(.edges)
        defer { view.close() }
        let dialog = try await open(view, fuzziness: "40")
        try turnOn("Sample color", dialog)
        view.click(Self.red.x, Self.red.y)
        #expect(await view.wait { dialog.shows("1 color") })
        let slider = try #require(dialog.slider("Fuzziness"))
        for _ in 0..<60 { _ = (slider.node as AnyObject).accessibilityPerformIncrement?() }
        for _ in 0..<5 { _ = (slider.node as AnyObject).accessibilityPerformDecrement?() }
        let image = ColorRangeImage(view.session.compositeImage())
        let color = try #require(image.color(at: Self.red.origin))
        let expected = image.selection(ColorRangeSamples(color), fuzziness: 95).mask.data
        #expect(await view.wait { edges(view) == expected })
        await view.pause()
        #expect(edges(view) == expected && Set(expected).count > 2)
        try await press("OK", dialog, view)
        #expect(view.session.document.selection?.mask.data == expected)
    }
}
