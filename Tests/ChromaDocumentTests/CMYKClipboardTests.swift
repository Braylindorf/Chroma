import AppKit
@testable import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import Foundation
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct CMYKClipboardTests {
    private let size = IntSize(width: 24, height: 22)
    private let point = IntPoint(x: 7, y: 11)
    private let hiddenPoint = IntPoint(x: 8, y: 11)

    private func session(_ doc: Document) -> EditorSession {
        let defaults = TestDefaults.make("InkClipboard")
        let app = AppModel(swatchDefaults: defaults)
        app.profileLibrary = ProfileLibrary(settings: ColorSettings(defaults: defaults), files: [])
        let session = EditorSession(document: doc, name: "Ink clipboard", app: app, viewDefaults: defaults)
        session.setViewport(Viewport(zoom: 1, center: CGPoint(x: size.width / 2, y: size.height / 2)), animated: false)
        return session
    }

    private func populated(_ format: CMYKFormat, profile: CMYKProfile) -> (Document, CMYKSample) {
        var doc = Document(size: size, inkFormat: format, profile: profile)
        let sample = format == .cmyk8 ? CMYKSample(ink: [31, 61, 7, 203], alpha: 197)
            : CMYKSample(ink: [8989, 56657, 371, 38700], alpha: 41713)
        if let id = doc.activeLayerID {
            doc.updateLayer(id) { layer in
                layer.withInks { raster in
                    raster.offset = IntPoint(x: 2, y: -3)
                    raster.edit(IntRect(x: point.x, y: point.y, width: 2, height: 1)) { p, _ in
                        CMYKSample(ink: sample.ink, alpha: p == point ? sample.alpha : 0)
                    }
                }
            }
        }
        return (doc, sample)
    }

    @Test(arguments: CMYKFormat.allCases, CMYKFormat.allCases)
    func copyAndPastePreserveCodesAndHiddenInk(from: CMYKFormat, to: CMYKFormat) async throws {
        _ = NSApplication.shared
        let profile = try CMYKProfile.generic()
        let (doc, sample) = populated(from, profile: profile)
        let source = session(doc)
        let target = session(Document(size: size, inkFormat: to, profile: profile))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        try #require(await eventually { !source.isConvertingMode })
        try #require(board.types?.contains(.png) == true)
        #expect(source.history.currentIndex == 0)
        let paste = try #require(target.paste(from: board))
        await paste.value
        let raster = try #require(target.document.activeLayer?.inkRaster)
        let origin = IntPoint(x: 11, y: 11)
        func scale(_ code: UInt16) -> UInt16 {
            UInt16((UInt32(code) * UInt32(to.maximum) + UInt32(from.maximum) / 2) / UInt32(from.maximum))
        }
        let converted = SIMD4(scale(sample.ink.x), scale(sample.ink.y), scale(sample.ink.z), scale(sample.ink.w))
        #expect(raster.sample(at: origin) == CMYKSample(ink: converted, alpha: scale(sample.alpha)))
        #expect(raster.sample(at: origin + IntPoint(x: 1, y: 0)) == CMYKSample(ink: converted, alpha: 0))
        #expect(target.history.current.name == "Paste")
        target.undo()
        #expect(target.document.layers.count == 1)
        target.redo()
        #expect(target.document.activeLayer?.inkRaster?.sample(at: origin) == raster.sample(at: origin))
    }

    @Test(arguments: CMYKFormat.allCases)
    func featheredCutAndLayerEdits(format: CMYKFormat) async throws {
        _ = NSApplication.shared
        let (doc, sample) = populated(format, profile: try .generic())
        let s = session(doc)
        let id = try #require(s.document.activeLayerID)
        var mask = GrayBuffer(size: size)
        mask[point.x, point.y] = 87
        mask[hiddenPoint.x, hiddenPoint.y] = 255
        s.setSelection(Selection(mask: mask), name: "Feather")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        s.cut(to: board)
        try #require(await eventually { !s.isConvertingMode })
        try #require(s.history.current.name == "Cut")
        let remaining = s.document.activeLayer?.inkRaster?.sample(at: point)
        let lifted = UInt16((UInt32(sample.alpha) * 87 + 127) / 255)
        #expect(remaining == CMYKSample(ink: sample.ink, alpha: sample.alpha - lifted))
        #expect(s.document.activeLayer?.inkRaster?.sample(at: hiddenPoint) == .clear)
        s.undo()
        #expect(s.document.activeLayer?.inkRaster?.sample(at: point) == sample)
        s.redo()
        let paste = try #require(s.paste(from: board))
        await paste.value
        #expect(s.document.activeLayer?.inkRaster?.sample(at: point) == CMYKSample(ink: sample.ink, alpha: lifted))
        #expect(s.document.activeLayer?.inkRaster?.sample(at: hiddenPoint) == CMYKSample(ink: sample.ink, alpha: 0))
        s.undo()
        s.undo()
        s.layerVia(cut: true)
        try #require(await eventually { !s.isConvertingMode })
        try #require(s.history.current.name == "Layer Via Cut")
        #expect(s.document.activeLayer?.inkRaster?.sample(at: point) == CMYKSample(ink: sample.ink, alpha: lifted))
        #expect(s.document.layer(id)?.inkRaster?.sample(at: point) == remaining)
        s.undo()
        s.clearSelectedPixels()
        try #require(await eventually { !s.isConvertingMode })
        try #require(s.history.current.name == "Clear")
        #expect(s.document.activeLayer?.inkRaster?.sample(at: point) == remaining)
    }
}

extension CMYKClipboardTests {
    @Test func copyMergedUsesTheVisibleNativeComposite() async throws {
        _ = NSApplication.shared
        var (doc, _) = populated(.cmyk16, profile: try .generic())
        var over = CMYKRaster(format: .cmyk16)
        over.fill(IntRect(origin: point, size: .init(width: 1, height: 1)), with: .black(.cmyk16))
        var top = Layer(name: "Top", content: .inks(over))
        top.mask = LayerMask(size: size, fill: 97)
        top.opacity = 0.48
        doc.layers.append(top)
        var hidden = Layer(name: "Hidden", content: .inks(over))
        hidden.isVisible = false
        doc.layers.append(hidden)
        let expected = doc.mergedInks(at: point).quantized(to: .cmyk16)
        let source = session(doc)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(merged: true, to: board)
        try #require(await eventually { !source.isConvertingMode })
        let data = try #require(board.data(forType: EditorSession.inkClipboardType))
        let copied = try DocumentIO.decodeInkClipboard(data)
        #expect(copied.size == IntSize(width: 1, height: 1))
        #expect(copied.activeLayer?.inkRaster?.sample(at: .zero) == expected)
        #expect(source.history.currentIndex == 0)
    }

    @Test func pasteAcrossProfilesUsesBothProfilesAndReportsTheConversion() async throws {
        _ = NSApplication.shared
        let targetICC = try #require(IncludedPress.entry(id: "included.fogra39")?.option().ink)
        let (doc, _) = populated(.cmyk16, profile: try .generic())
        let source = session(doc)
        let target = session(Document(size: size, inkFormat: .cmyk8, profile: targetICC))
        target.app.colorSettings.intent = .absoluteColorimetric
        target.app.colorSettings.compensateBlack = false
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        try #require(await eventually { !source.isConvertingMode })
        let reference = try doc.convertedInks(profile: targetICC, format: .cmyk8, settings: target.app.colorSettings.conversion)
        let paste = try #require(target.paste(from: board))
        await paste.value
        #expect(target.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 11, y: 11))
                == reference.activeLayer?.inkRaster?.sample(at: point))
        #expect(target.document.cmykProfile == targetICC)
        #expect(target.document.activeLayer?.inkRaster?.losslessBounds() == IntRect(x: 11, y: 11, width: 2, height: 1), "no ink around the pasted image")
        #expect(target.statusMessage?.contains("this document’s CMYK profile") == true)
        #expect(target.history.currentIndex == 1)
    }

    @Test(arguments: [BitDepth.eight, .sixteen])
    func externalPNGAndFilePlacementUseOpenSeparation(depth: BitDepth) async throws {
        _ = NSApplication.shared
        let patch = IntSize(width: 2, height: 2)
        let buffer = PixelBuffer(width: 2, height: 2, fill: RGBA(r: 0.72, g: 0.33, b: 0.58, a: 1))
        let profile = try CMYKProfile.generic()
        let inkFormat: CMYKFormat = depth == .eight ? .cmyk8 : .cmyk16
        let original = Document(size: patch, workingProfile: .adobeRGB, pixelFormat: depth.pixelFormat,
                                layers: [Layer.pixels("RGB", buffer: buffer, format: depth.pixelFormat)])
        let raster = try #require(original.activeLayer?.raster)
        let png = depth == .sixteen
            ? try DocumentIO.encodeExact16Clipboard(raster, size: patch, mode: .rgb, profile: .adobeRGB)
            : try #require(DocumentIO.encodePNG(buffer, workingProfile: .adobeRGB))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try png.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(png, forType: .png)
        let target = session(Document(size: size, inkFormat: inkFormat, profile: profile))
        let expected = try DocumentIO.read(from: url).convertedInks(profile: profile, format: inkFormat,
                                                                    settings: target.app.colorSettings.conversion)
        let paste = try #require(target.paste(from: board))
        await paste.value
        let destination = IntPoint(x: 11, y: 10)
        let pasted = try #require(target.document.activeLayer?.inkRaster)
        let expectedSample = try #require(expected.activeLayer?.inkRaster?.sample(at: .zero))
        let actual = pasted.sample(at: destination)
        #expect(actual.alpha == expectedSample.alpha)
        for c in 0..<4 {
            #expect(abs(Int(actual.ink[c]) - Int(expectedSample.ink[c])) <= (depth == .sixteen ? 0 : Int(inkFormat.maximum) / 255))
        }
        target.undo()
        target.placeImages(at: [url], centeredAt: CGPoint(x: 12, y: 11))
        try #require(await eventually { !target.isConvertingMode })
        #expect(target.history.current.name == "Place")
        #expect(target.document.activeLayer?.inkRaster?.sample(at: destination) == actual)
    }

    @Test func originalFloat32ClipboardRemainsLosslessAndCanSeparateToInk() async throws {
        _ = NSApplication.shared
        let size = IntSize(width: 2, height: 2)
        let rgba: SIMD4<Float> = SIMD4(0.311001, 0.509877, 0.098765, 0.767431)
        var raster = RasterContent(format: .rgba32f)
        raster.surface.fill(premultiplied: rgba, in: IntRect(size: size))
        let doc = Document(size: size, pixelFormat: .rgba32f, layers: [Layer(name: "RGB", content: .pixels(raster))])
        let source = session(doc)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        #expect(board.types?.contains(EditorSession.inkClipboardType) == false)
        let data = try #require(board.data(forType: EditorSession.float32ClipboardType))
        let copied = try DocumentIO.decodeFloat32Clipboard(data)
        #expect(copied.activeLayer?.raster?.pixel(atDocument: .zero) == rgba)
        let profile = try CMYKProfile.generic()
        let target = session(Document(size: self.size, inkFormat: .cmyk16, profile: profile))
        let expected = try doc.convertedInks(profile: profile, format: .cmyk16, settings: target.app.colorSettings.conversion)
        let paste = try #require(target.paste(from: board))
        await paste.value
        #expect(target.document.activeLayer?.inkRaster?.sample(at: IntPoint(x: 11, y: 10))
                == expected.activeLayer?.inkRaster?.sample(at: .zero))
    }

    @Test(arguments: [ColorMode.rgb, .grayscale, .lab])
    func pastingIntoAdditiveDocumentsUsesDestinationICC(mode: ColorMode) async throws {
        _ = NSApplication.shared
        let (doc, _) = populated(.cmyk16, profile: try .generic())
        let source = session(doc)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        try #require(await eventually { !source.isConvertingMode })
        let png = try #require(board.data(forType: .png))
        let decoded = try DocumentIO.decodeExact16Clipboard(png)
        let fallback = try #require(decoded)
        #expect(fallback.colorProfile.digest == WorkingColorProfile.sRGB.digest)
        let original = try #require(fallback.activeLayer?.raster)
        #expect(original.exact16Pixel(at: .zero)?.w == 41713)
        for depth in mode.supportedDepths {
            let working: WorkingColorProfile = mode == .grayscale && depth != .thirtyTwo ? .genericGray() : .sRGB
            var destination = Document(size: size, workingProfile: working, pixelFormat: depth.pixelFormat)
            destination.colorMode = mode
            let target = session(destination)
            let paste = try #require(target.paste(from: board))
            await paste.value
            let raster = try #require(target.document.activeLayer?.raster)
            #expect(target.history.current.name == "Paste")
            #expect(target.document.colorMode == mode)
            let proof = try doc.convertedFromInksExactly(to: working, mode: working.graySpace == nil ? .rgb : .grayscale,
                                                         depth: depth, settings: target.app.colorSettings.conversion)
            let reference = try #require(proof.activeLayer?.raster)
            let placedPoint = IntPoint(x: 11, y: 11)
            if mode == .grayscale, depth == .thirtyTwo {
                #expect(raster.pixel(atDocument: placedPoint).w == reference.pixel(atDocument: point).w)
            } else {
                #expect(raster.pixel(atDocument: placedPoint) == reference.pixel(atDocument: point))
            }
        }
    }

    @Test func locksHiddenMasksAndEmptySelectionKeepTheClipboardAndHistory() async throws {
        _ = NSApplication.shared
        let (doc, sample) = populated(.cmyk8, profile: try .generic())
        let s = session(doc)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Sentinel", forType: .string)
        let id = try #require(s.document.activeLayerID)
        for locks in [LayerLocks.pixels, .transparency] {
            s.setLocks(id, locks)
            let step = s.history.current.id
            let reason = try #require(s.availability.cutPixels)
            s.cut(to: board)
            #expect(s.statusMessage == reason)
            s.layerVia(cut: true)
            #expect(s.statusMessage == reason)
            s.clearSelectedPixels()
            #expect(s.statusMessage == reason)
            #expect(s.history.current.id == step)
            #expect(board.string(forType: .string) == "Sentinel")
        }
        s.setLocks(id, [.position])
        s.setVisibility(id, false)
        let hidden = try #require(s.availability.copyPixels)
        s.copy(to: board)
        #expect(s.statusMessage == hidden)
        s.setVisibility(id, true)
        s.layerVia(cut: false)
        try #require(await eventually { !s.isConvertingMode })
        #expect(s.document.activeLayer?.inkRaster?.sample(at: point) == sample)
        #expect(s.history.current.name == "Layer Via Copy")
        s.undo()
        s.addMask(id, .revealAll)
        s.paintTarget = .mask
        let mask = try #require(s.availability.copyPixels)
        s.copy(to: board)
        #expect(s.statusMessage == mask)
        #expect(s.paste(from: board) == nil && s.statusMessage == s.clipboardPasteReason)
        s.paintTarget = .pixels

        // A non-nil empty selection can be present in a restored document.
        var empty = s.document
        empty.selection = Selection(size: size)
        let blank = session(empty)
        blank.copy(to: board)
        try #require(await eventually { !blank.isConvertingMode })
        blank.cut(to: board)
        try #require(await eventually { !blank.isConvertingMode })
        blank.layerVia(cut: true)
        try #require(await eventually { !blank.isConvertingMode })
        blank.clearSelectedPixels()
        try #require(await eventually { !blank.isConvertingMode })
        #expect(blank.history.currentIndex == 0)
        #expect(blank.document.activeLayer?.inkRaster?.sample(at: point) == sample)
        #expect(board.string(forType: .string) == "Sentinel")
    }

    /// Clear without a selection leaves what lies off the canvas. Cut takes it too.
    @Test func offCanvasInkStaysWhenClearing() async throws {
        _ = NSApplication.shared
        var (doc, sample) = populated(.cmyk8, profile: try .generic())
        let outside = IntPoint(x: -9, y: 4), id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.withInks { $0.edit(IntRect(origin: outside, size: .init(width: 1, height: 1))) { _, _ in sample } } }
        let s = session(doc)
        s.clearSelectedPixels()
        #expect(s.history.current.name == "Clear")
        #expect(s.document.activeLayer?.inkRaster?.losslessBounds() == IntRect(origin: outside, size: .init(width: 1, height: 1)))
        s.undo()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        s.cut(to: board)
        try #require(await eventually { !s.isConvertingMode })
        #expect(s.history.current.name == "Cut" && s.document.activeLayer?.inkRaster?.losslessBounds() == nil)
    }

    @Test func nothingElseStartsWhileInksAreCopied() async throws {
        _ = NSApplication.shared
        let s = session(try populated(.cmyk8, profile: .generic()).0)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        s.copy(to: board)
        try #require(s.isConvertingMode)
        let a = s.availability
        #expect([a.copyPixels, a.cutPixels, a.copyMergedPixels, a.clearPixels] == Array(repeating: "A conversion is running.", count: 4))
        try #require(await eventually { !s.isConvertingMode })
        #expect(s.availability.copyPixels == nil)
    }

    /// The tiles reach past the image. Ink stored there isn't part of it.
    @Test func inkBeyondTheCopiedImageIsDropped() throws {
        var (doc, sample) = populated(.cmyk16, profile: try .generic())
        let id = try #require(doc.activeLayerID)
        doc.updateLayer(id) { $0.withInks { $0.edit(IntRect(x: 3, y: 3, width: 90, height: 90)) { _, _ in sample } } }
        let decoded = try DocumentIO.decodeInkClipboard(DocumentIO.encodeInkClipboard(doc))
        #expect(decoded.activeLayer?.inkRaster?.losslessBounds() == IntRect(x: 3, y: 3, width: size.width - 3, height: size.height - 3))
    }

    @Test func changingThePasteboardBeforeCutPublishesKeepsItsSource() async throws {
        _ = NSApplication.shared
        let (doc, sample) = populated(.cmyk16, profile: try .generic())
        let s = session(doc)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        s.cut(to: board)
        try #require(s.isConvertingMode)
        board.clearContents()
        board.setString("New owner", forType: .string)
        try #require(await eventually { !s.isConvertingMode })
        #expect(board.string(forType: .string) == "New owner")
        #expect(s.document.activeLayer?.inkRaster?.sample(at: point) == sample)
        #expect(s.history.currentIndex == 0)
    }

    @Test func damagedClipboardDoesNotInsertAPartialLayer() async throws {
        _ = NSApplication.shared
        let profile = try CMYKProfile.generic()
        let (doc, _) = populated(.cmyk16, profile: profile)
        let source = session(doc)
        let target = session(Document(size: size, inkFormat: .cmyk16, profile: profile))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        source.copy(to: board)
        try #require(await eventually { !source.isConvertingMode })
        let valid = try #require(board.data(forType: EditorSession.inkClipboardType))
        let fallback = try #require(board.data(forType: .png))
        var duplicate = valid
        duplicate.replaceSubrange(28..<32, with: [0, 0, 0, 2])
        duplicate.append(contentsOf: valid.dropFirst(32 + profile.bytes.count))
        var bad = [Data(valid.dropLast()), Data(), valid + Data([0]), duplicate]
        for field in [4, 8, 12, 24, 28, 36 + profile.bytes.count] {
            var corrupt = valid
            corrupt.replaceSubrange(field..<(field + 4), with: [UInt8](repeating: 255, count: 4))
            bad.append(corrupt)
        }
        for payload in bad {
            #expect(throws: (any Error).self) { try DocumentIO.decodeInkClipboard(payload) }
            board.clearContents()
            board.setData(payload, forType: EditorSession.inkClipboardType)
            board.setData(fallback, forType: .png)
            let paste = try #require(target.paste(from: board))
            await paste.value
            #expect(target.history.currentIndex == 0 && target.document.layers.count == 1)
        }
    }
}
