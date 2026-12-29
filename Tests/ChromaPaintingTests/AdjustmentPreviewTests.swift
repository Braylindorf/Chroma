import AppKit
import ChromaCore
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

/// What an adjustment or filter sheet shows on the canvas, and how that goes away. The sheets are real ones on a
/// document window. Each test runs in a process of its own, as in `ColorRangePreviewTests`.
@Suite(.serialized) struct AdjustmentPreviewTests {
    /// A dialog, and the kind of target it previews on.
    enum Sheet: String, CaseIterable, Codable, Sendable { case threshold, blur, mask, inks }
    enum Leaving: String, CaseIterable, Codable, Sendable { case ok, cancel, escape, dismissed, window, otherDialog, otherPreview }

    @Test(arguments: Sheet.allCases, Leaving.allCases) func thePreviewGoesWithItsSheet(_ sheet: Sheet, _ way: Leaving) async {
        await #expect(processExitsWith: .success) { [sheet = sheet as Sheet, way = way as Leaving] in
            try await AdjustmentPreviewChecks(sheet: sheet).thePreviewGoesWithItsSheet(way)
        }
    }
}

@MainActor private struct AdjustmentPreviewChecks {
    private static let size = IntSize(width: 12, height: 8)
    let sheet: AdjustmentPreviewTests.Sheet

    private var request: DialogRequest {
        switch sheet {
        case .threshold: .adjustment(.threshold)
        case .mask: .adjustment(.levels)
        case .blur: .filter(.gaussianBlur)
        case .inks: .adjustment(.posterize)
        }
    }

    /// The setting that is changed, and to what. The one its result waits for is the last.
    private var edits: (field: String, first: String, last: String) {
        switch sheet {
        case .threshold: ("Threshold level", "60", "200")
        case .mask: ("Input black", "80", "200")
        case .blur: ("Radius", "2", "9")
        case .inks: ("Levels", "3", "2")
        }
    }

    private func document() throws -> ChromaCore.Document {
        func ramp(_ p: IntPoint) -> Float { Float(p.x * 20 + p.y * 3) / 255 }
        if sheet == .inks {
            var raster = CMYKRaster(format: .cmyk8)
            raster.edit(IntRect(size: Self.size)) { p, _ in
                CMYKSample(ink: SIMD4(repeating: UInt16(p.x * 20 + p.y * 3)), alpha: 255)
            }
            var document = Document(size: Self.size, inkFormat: .cmyk8, profile: try .generic(), background: .paper(.cmyk8))
            document.layers.append(Layer(name: "Plates", content: .inks(raster)))
            document.setActiveLayer(document.layers[1].id)
            return document
        }
        var buffer = PixelBuffer(size: Self.size)
        for y in 0..<Self.size.height {
            for x in 0..<Self.size.width { buffer.setPixel(x, y, SIMD4(SIMD3(repeating: ramp(IntPoint(x: x, y: y))), 1)) }
        }
        var layer = Layer.pixels("Ramp", buffer: buffer, at: .zero)
        if sheet == .mask {
            var mask = LayerMask(size: Self.size)
            for y in 0..<Self.size.height { for x in 0..<Self.size.width { mask.buffer[x, y] = UInt8(x * 20 + y * 3) } }
            mask.touch()
            layer.mask = mask
        }
        var document = Document(size: Self.size, background: .white)
        document.layers.append(layer)
        document.setActiveLayer(layer.id)
        return document
    }

    private func picture(_ session: EditorSession) -> [SIMD4<Float>] {
        let image = session.compositeImage()
        return (0..<Self.size.height).flatMap { y in (0..<Self.size.width).map { image.pixel($0, y) } }
    }

    func thePreviewGoesWithItsSheet(_ way: AdjustmentPreviewTests.Leaving) async throws {
        // Plates have one adjustment with a dialog.
        if sheet == .inks, way == .otherPreview { return }
        let view = try CanvasBesidePanel(document())
        var isOpen = true
        defer { if isOpen { view.close() } }
        let session = view.session
        session.app.openWindow = nil
        if sheet == .mask { session.paintTarget = .mask }
        let original = picture(session)
        let dialog = try await view.openDialog(request)
        try #require(session.activeDialog == request)
        #expect(await view.wait { session.isPreviewing })
        try #require(dialog.type(edits.first, into: edits.field))
        #expect(await view.wait { picture(session) != original }, "it previews")
        #expect(session.history.entries.count == 1 && !session.isDirty)
        // A result on its way when the sheet goes must not bring the preview back.
        try #require(dialog.type(edits.last, into: edits.field))

        func expectGone() {
            #expect(picture(session) == original && !session.isPreviewing)
            #expect(session.history.entries.count == 1 && !session.isDirty)
        }
        let closed = { session.activeDialog == nil && view.panel.window.attachedSheet == nil }
        switch way {
        case .ok:
            try #require(dialog.press("OK"))
            #expect(await view.wait(until: closed))
            await view.pause()
            #expect(session.history.entries.count == 2 && !session.isPreviewing)
            #expect(picture(session) != original)
            session.undo()
            #expect(picture(session) == original)
            return
        case .cancel:
            try #require(dialog.press("Cancel"))
            expectGone()
            #expect(await view.wait(until: closed))
        case .escape:
            view.pressEscape(in: dialog.window)
            expectGone()
            #expect(await view.wait(until: closed))
        case .dismissed:
            session.activeDialog = nil
            expectGone()
            #expect(await view.wait(until: closed))
        case .window:
            // As the app's own document windows close, with the sheet still up.
            SessionWindows.shared.register(view.panel.window, for: session)
            view.close()
            isOpen = false
            #expect(session.activeDialog == nil)
            expectGone()
        case .otherDialog:
            session.activeDialog = .newGuide
            try #require(session.activeDialog == .newGuide)
            expectGone()
            await view.pause()
            expectGone()
            session.activeDialog = nil
            #expect(await view.wait(until: closed))
        case .otherPreview:
            // The next dialog previews from the untouched picture, and the one before it doesn't end that.
            let next = DialogRequest.adjustment(sheet == .threshold ? .posterize : .threshold)
            session.activeDialog = next
            try #require(session.activeDialog == next)
            #expect(picture(session) == original && !session.isPreviewing)
            await view.pause()
            #expect(await view.wait { session.isPreviewing && picture(session) != original })
            try? await Task.sleep(for: .seconds(1))
            await view.pause()
            #expect(session.isPreviewing && picture(session) != original, "the first dialog's end is not the second's")
            let sheetWindow = try #require(view.panel.window.attachedSheet)
            #expect(HostedPanel(reading: sheetWindow).press("OK"))
            #expect(await view.wait(until: closed))
            #expect(session.history.entries.count == 2)
            session.undo()
            #expect(picture(session) == original)
            return
        }
        await view.pause()
        expectGone()
    }
}
