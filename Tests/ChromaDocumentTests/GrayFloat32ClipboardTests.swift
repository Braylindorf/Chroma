import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct GrayFloat32ClipboardTests {
    private let size = IntSize(width: 32, height: 24)
    private let origin = IntPoint(x: 7, y: 8)
    private let bright = SIMD4<Float>(1.741337, 1.741337, 1.741337, 0.900013)
    private let dark = SIMD4<Float>(-0.260517, -0.260517, -0.260517, 0.578913)
    private var next: IntPoint { origin + IntPoint(x: 1, y: 0) }

    @Test(arguments: [false, true])
    func copyAndPasteKeepExtendedGrayAndCoverage(merged: Bool) async throws {
        let source = session(fixture())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        #expect(source.availability.copyPixels == nil)
        #expect(source.availability.copyMergedPixels == nil)
        source.copy(merged: merged, to: board)
        let copy = try DocumentIO.decodeFloat32Clipboard(#require(board.data(forType: EditorSession.float32ClipboardType)))
        #expect(copy.colorMode == .grayscale)
        #expect(copy.colorProfile == source.document.colorProfile)
        #expect(copy.size == IntSize(width: 2, height: 1))
        #expect(copy.activeLayer?.raster?.pixel(atDocument: .zero) == bright)
        #expect(copy.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 1, y: 0)) == dark)
        #expect(source.history.currentIndex == 0)
        let png = try #require(board.data(forType: .png))
        #expect(try DocumentIO.decodeExternalClipboardImage(png).colorProfile.digest == source.document.colorProfile.digest)

        let target = session(fixture(withPixels: false))
        try await #require(target.paste(from: board)).value
        let pasted = try #require(target.document.activeLayer?.raster)
        #expect(pasted.pixel(atDocument: pasted.offset) == bright)
        #expect(pasted.pixel(atDocument: pasted.offset + IntPoint(x: 1, y: 0)) == dark)
        #expect(target.history.currentIndex == 1)
        target.undo()
        #expect(target.document.layers.count == 1)
        target.redo()
        #expect(target.document.activeLayer?.raster?.pixel(atDocument: pasted.offset) == bright)
    }

    @Test(arguments: [false, true])
    func cutKeepsExactSoftSelectionAndIsUndoable(feathered: Bool) async throws {
        var doc = fixture()
        let weight: Float = feathered ? 173.0 / 255 : 1
        if feathered {
            var mask = GrayBuffer(size: size)
            mask[origin.x, origin.y] = 173
            mask[next.x, next.y] = 255
            doc.selection = Selection(mask: mask)
        }
        let source = session(doc)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(source.availability.cutPixels == nil)
        source.cut(to: board)
        let copy = try DocumentIO.decodeFloat32Clipboard(#require(board.data(forType: EditorSession.float32ClipboardType)))
        #expect(copy.colorMode == .grayscale)
        #expect(copy.activeLayer?.raster?.pixel(atDocument: .zero) == bright * weight)
        #expect(copy.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 1, y: 0)) == dark)
        #expect(source.document.activeLayer?.raster?.pixel(atDocument: origin) == bright * (1 - weight))
        #expect(source.document.activeLayer?.raster?.pixel(atDocument: next) == .zero)
        #expect(source.history.current.name == "Cut")
        source.undo()
        #expect(source.document.activeLayer?.raster?.pixel(atDocument: origin) == bright)
        source.redo()
        #expect(source.document.activeLayer?.raster?.pixel(atDocument: origin) == bright * (1 - weight))
        let target = session(fixture(withPixels: false))
        try await #require(target.paste(from: board)).value
        let pasted = try #require(target.document.activeLayer?.raster)
        #expect(pasted.pixel(atDocument: pasted.offset) == bright * weight)
        #expect(pasted.pixel(atDocument: pasted.offset + IntPoint(x: 1, y: 0)) == dark)
    }

    @Test func mergedUsesVisibleLayersMaskAndSoftSelection() throws {
        var doc = fixture()
        let active = try #require(doc.activeLayerID)
        let hidden = Layer(name: "Hidden", content: .pixels(try #require(doc.activeLayer?.raster)))
        doc.insert(hidden, above: active)
        doc.updateLayer(hidden.id) { $0.isVisible = false }
        doc.updateLayer(active) {
            var mask = LayerMask(size: size, fill: 0)
            mask.buffer[origin.x, origin.y] = 191
            $0.mask = mask
        }
        var selection = GrayBuffer(size: size)
        selection[origin.x, origin.y] = 253
        selection[next.x, next.y] = 255
        doc.selection = Selection(mask: selection)
        let source = session(doc)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(merged: true, to: board)
        let copy = try DocumentIO.decodeFloat32Clipboard(#require(board.data(forType: EditorSession.float32ClipboardType)))
        #expect(copy.colorMode == .grayscale)
        let pixel = try #require(copy.activeLayer?.raster?.pixel(atDocument: .zero))
        let expected = (bright * (Float(191) / 255)) * (Float(253) / 255)
        for c in 0..<4 { #expect(abs(pixel[c] - expected[c]) < 0.000001) }
        #expect(copy.activeLayer?.raster?.pixel(atDocument: IntPoint(x: 1, y: 0)) == .zero)
    }

    @Test(arguments: [ColorMode.rgb, .grayscale])
    func crossModePasteMatchesPlace(sourceMode: ColorMode) async throws {
        var doc = fixture()
        doc.colorMode = sourceMode
        let id = try #require(doc.activeLayerID)
        if sourceMode == .rgb {
            doc.updateLayer(id) { $0.withPixels {
                $0.surface.fill(premultiplied: SIMD4(3.72922, 1.89341, -0.593012, bright.w), in: IntRect(x: 0, y: 0, width: 1, height: 1))
            } }
        }
        let source = session(doc)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        var destination = fixture(withPixels: false)
        destination.colorMode = sourceMode == .rgb ? .grayscale : .rgb
        let target = session(destination)
        let placed = session(destination)
        try await #require(target.paste(from: board)).value
        try await #require(placed.placeImage(doc, named: "Placed", centeredAt: .zero)).value
        let pasteRaster = try #require(target.document.activeLayer?.raster)
        let placeRaster = try #require(placed.document.activeLayer?.raster)
        let first = pasteRaster.pixel(atDocument: pasteRaster.offset)
        #expect(first == placeRaster.pixel(atDocument: placeRaster.offset))
        #expect(first.x > 1 && first.w == bright.w)
        #expect(pasteRaster.pixel(atDocument: pasteRaster.offset + IntPoint(x: 1, y: 0)) == dark)
    }

    @Test func damagedPrivateImageFallsBackToTaggedPNG() async throws {
        let source = session(fixture())
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        let encoded = try #require(board.data(forType: EditorSession.float32ClipboardType))
        let damaged = Data(encoded.dropLast())
        #expect(throws: IOError.self) { try DocumentIO.decodeFloat32Clipboard(damaged) }
        let png = try #require(board.data(forType: .png))
        board.clearContents()
        board.setData(damaged, forType: EditorSession.float32ClipboardType)
        board.setData(png, forType: .png)

        let target = session(fixture(withPixels: false))
        try await #require(target.paste(from: board)).value
        #expect(target.history.currentIndex == 1)
        let raster = try #require(target.document.activeLayer?.raster)
        let pixel = raster.pixel(atDocument: raster.offset)
        #expect(pixel.x > 0.88 && pixel.x <= 1)
    }

    @Test func lockedCutAndEmptyCopyLeaveTheClipboardAlone() throws {
        var doc = fixture()
        let id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.locks = .pixels }
        let locked = session(doc)
        let empty = session(fixture(withPixels: false))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Existing clipboard", forType: .string)
        #expect(locked.availability.cutPixels != nil)
        locked.cut(to: board)
        empty.copy(to: board)
        #expect(board.string(forType: .string) == "Existing clipboard")
        #expect(locked.history.currentIndex == 0)
        #expect(locked.document.activeLayer?.raster?.pixel(atDocument: origin) == bright)
    }

    private func fixture(withPixels: Bool = true) -> Document {
        var raster = RasterContent(format: .rgba32f, at: origin)
        if withPixels {
            raster.surface.fill(premultiplied: bright, in: IntRect(x: 0, y: 0, width: 1, height: 1))
            raster.surface.fill(premultiplied: dark, in: IntRect(x: 1, y: 0, width: 1, height: 1))
        }
        var doc = Document(size: size, workingProfile: .system(.displayP3, origin: .embedded), pixelFormat: .rgba32f,
                           layers: [Layer(name: "Gray", content: .pixels(raster))])
        doc.colorMode = .grayscale
        return doc
    }

    private func session(_ doc: Document) -> EditorSession {
        _ = NSApplication.shared
        let defaults = TestDefaults.make("gray-float-clipboard")
        let app = AppModel(swatchDefaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        return EditorSession(document: doc, name: "Gray Float32 Clipboard", app: app, viewDefaults: defaults)
    }
}
