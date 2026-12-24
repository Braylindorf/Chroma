import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaUI
import Foundation
import Testing

/// Saving a PSD asks before it drops something editable.
@MainActor @Suite(.serialized) struct PSDSaveWarningTests {
    private func session(_ directory: URL, layers: [Layer], file: String = "poster.psd") -> EditorSession {
        let session = EditorSession(document: Document(size: IntSize(width: 8, height: 8), layers: layers),
                                    name: "poster", app: AppModel())
        session.fileURL = directory.appendingPathComponent(file)
        session.newLayer()
        return session
    }

    private var text: Layer {
        Layer(name: "Title", content: .text(TextContent(string: "Title"), rendered: RasterContent(format: .rgba8)))
    }
    private var shape: Layer {
        Layer(name: "Shape", content: .shape(ShapeContent(kind: .ellipse, rect: .zero), rendered: RasterContent(format: .rgba8)))
    }

    /// Saves, answers any question with `choice`, and returns what was asked and whether the save finished.
    private func save(_ session: EditorSession, choice: PSDSaveWarning.Choice) async -> (asked: [[PSDSaveLoss]], saved: Bool) {
        var asked: [[PSDSaveLoss]] = []
        let saved = await withCheckedContinuation { done in
            DocumentActions.save(session, confirm: { _, _, losses, decide in
                asked.append(losses)
                decide(choice)
            }, completion: { done.resume(returning: $0) })
        }
        return (asked, saved)
    }

    private func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    @Test func cancelWritesNothingAndKeepsTheDocumentUnsaved() async throws {
        try await withDirectory { directory in
            let session = session(directory, layers: [text])
            let result = await save(session, choice: .cancel)
            #expect(result.asked == [[.text]] && !result.saved)
            #expect(session.isDirty && !session.isSaving)
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(files.isEmpty)
            // Cancelling is not agreement, so the next save asks again.
            #expect(await save(session, choice: .cancel).asked == [[.text]])
        }
    }

    /// Host failed saves as sheets so the alert can be dismissed without entering a modal run loop.
    private func saveAsPSD(_ session: EditorSession, to url: URL, confirm: PSDSaveWarning.Confirm) async -> Bool {
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SessionWindows.shared.register(window, for: session)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            SessionWindows.shared.unregister(window)
            window.close()
        }
        return await withCheckedContinuation { done in
            DocumentActions.write(session, to: url, format: .psd, confirm: confirm) { done.resume(returning: $0) }
        }
    }

    @Test func aResolvedLinkCannotChangeFormatOnSaveAsOrExport() async throws {
        try await withDirectory { directory in
            let session = session(directory, layers: [text], file: "Editing.chroma")
            let original = session.fileURL
            let target = directory.appending(path: "Other.chroma")
            let link = directory.appending(path: "Chosen.psd")
            try DocumentIO.writeNative(Document(size: .init(width: 9, height: 9)), to: target)
            let bytes = try Data(contentsOf: target)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            // Save As and Export resolve the URL when the panel closes, before queuing the snapshot.
            let resolved = link.resolvingSymlinksInPath()
            let saved = await saveAsPSD(session, to: resolved) { _, _, _, decide in
                Issue.record("A conflicting destination must be refused before PSD approval")
                decide(.savePSD)
            }
            #expect(!saved && session.isDirty && !session.isSaving && session.fileURL == original)
            #expect(session.acceptedPSDLosses.isEmpty)
            #expect(try Data(contentsOf: target) == bytes)
            for format in [ExportFormat.psd, .png] {
                #expect(throws: IOError.self) {
                    try DocumentActions.exportDocument(session.document, format: format, options: .init(), to: resolved)
                }
                #expect(try Data(contentsOf: target) == bytes)
            }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        }
    }

    @Test func saveAsCannotBeRedirectedWhileThePSDWarningIsOpen() async throws {
        try await withDirectory { directory in
            let session = session(directory, layers: [text], file: "Original.chroma")
            let original = session.fileURL
            let chosen = directory.appending(path: "Chosen.psd"), other = directory.appending(path: "Other.psd")
            let files = FileManager.default, untouched = Data("unrelated".utf8)
            try Data("old".utf8).write(to: chosen)
            try untouched.write(to: other)
            let saved = await saveAsPSD(session, to: chosen) { _, _, _, decide in
                do {
                    try files.moveItem(at: chosen, to: directory.appending(path: "Moved.psd"))
                    try files.createSymbolicLink(at: chosen, withDestinationURL: other)
                    decide(.savePSD)
                } catch {
                    Issue.record(error)
                    decide(.cancel)
                }
            }
            #expect(!saved && session.isDirty && session.fileURL == original)
            #expect(try files.destinationOfSymbolicLink(atPath: chosen.path) == other.path)
            #expect(try Data(contentsOf: other) == untouched)
        }
    }

    @Test func thePSDWarningCoversOnlyTheSnapshotBeingSaved() async throws {
        try await withDirectory { directory in
            let session = session(directory, layers: [text])
            let url = try #require(session.fileURL)
            let count = session.document.layers.count
            let saved = await withCheckedContinuation { done in
                DocumentActions.save(session, confirm: { _, _, losses, decide in
                    #expect(losses == [.text])
                    session.perform("Add Shape") { $0.layers.append(shape) }
                    decide(.savePSD)
                }, completion: { done.resume(returning: $0) })
            }
            #expect(saved && session.isDirty)
            #expect(try DocumentIO.read(from: url).layers.count == count)
            #expect(session.document.layers.count == count + 1)
        }
    }

    @Test func agreeingSavesAndAsksAgainOnlyForANewKindOfLoss() async throws {
        try await withDirectory { directory in
            let session = session(directory, layers: [text])
            let first = await save(session, choice: .savePSD)
            #expect(first.asked == [[.text]] && first.saved && !session.isDirty)
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("poster.psd").path))

            session.newLayer()
            let second = await save(session, choice: .cancel)
            #expect(second.asked.isEmpty && second.saved)

            session.perform("Add Shape") { $0.layers.append(shape) }
            #expect(await save(session, choice: .cancel).asked == [[.text, .shapes]])
        }
    }

    private func maskedLayer() throws -> (Layer, VectorPath) {
        let points = [CGPoint(x: 1, y: 1), CGPoint(x: 7, y: 1), CGPoint(x: 7, y: 7)]
        let clip = VectorPath(name: "Clip", subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
        var layer = Layer.pixels("Paint", buffer: PixelBuffer(width: 8, height: 8, fill: .white))
        let mask = try #require(VectorMask(path: clip))
        layer.vectorMask = mask
        return (layer, clip)
    }

    @Test func disablingAVectorMaskAfterConversionKeepsItsPath() async throws {
        try await withDirectory { directory in
            let (layer, clip) = try maskedLayer()
            let session = session(directory, layers: [layer])
            let url = try #require(session.fileURL)
            let first = await save(session, choice: .savePSD)
            try #require(first.asked == [[.vectorMasks]] && first.saved)
            #expect(try DocumentIO.read(from: url).layers.first?.mask != nil)
            session.toggleVectorMaskEnabled(layer.id)
            try #require(session.isDirty)
            let second = await save(session, choice: .cancel)
            #expect(second.asked.isEmpty && second.saved && !session.isDirty)
            let restored = try #require(try DocumentIO.read(from: url).layers.first?.vectorMask)
            #expect(!restored.isEnabled && restored.path.subpaths == clip.subpaths)
        }
    }

    /// A path beyond PSD's fixed-point range cannot live alongside a disabled painted mask.
    @Test(arguments: [false, true])
    func vectorConversionApprovalCannotDiscardAMask(vectorEnabled: Bool) async throws {
        try await withDirectory { directory in
            let (layer, clip) = try maskedLayer()
            let session = session(directory, layers: [layer])
            let url = try #require(session.fileURL)
            let first = await save(session, choice: .savePSD)
            try #require(first.asked == [[.vectorMasks]] && first.saved)
            let previous = try Data(contentsOf: url)
            var distant = clip
            distant.subpaths[0].anchors[0] = PathAnchor(CGPoint(x: 1024, y: 1))
            let vector = try #require(VectorMask(path: distant, isEnabled: vectorEnabled))
            session.perform("Change Masks") { document in
                document.updateLayer(layer.id) {
                    $0.vectorMask = vector
                    $0.mask = LayerMask(size: IntSize(width: 8, height: 8), fill: 73)
                    $0.mask?.isEnabled = false
                }
            }
            let cancelled = await save(session, choice: .cancel)
            #expect(!cancelled.saved && session.isDirty)
            #expect(try Data(contentsOf: url) == previous)
            let losses = try #require(cancelled.asked.first)
            #expect(losses == [vectorEnabled ? .replacedPixelMasks : .omittedVectorMasks])
            let saved = await save(session, choice: .savePSD)
            #expect(saved.saved && saved.asked == [losses] && !session.isDirty)
            let restored = try #require(try DocumentIO.read(from: url).layers.first)
            #expect(restored.vectorMask == nil)
            #expect(restored.mask?.isEnabled == vectorEnabled)
            if !vectorEnabled { #expect(restored.mask?.value(atDocument: .zero) == 73) }
            session.newLayer()
            #expect(await save(session, choice: .cancel).asked == [losses])
        }
    }

    @Test func layersThePSDKeepsAreSavedWithoutAsking() async throws {
        try await withDirectory { directory in
            let result = await save(session(directory, layers: [.pixels("Pixels")]), choice: .cancel)
            #expect(result.asked.isEmpty && result.saved)
        }
    }

    @Test func chromaDocumentsNeverAsk() async throws {
        try await withDirectory { directory in
            let result = await save(session(directory, layers: [text], file: "poster.chroma"), choice: .cancel)
            #expect(result.asked.isEmpty && result.saved)
        }
    }

    @Test func theWarningSaysWhatHappensToEachKind() {
        #expect(PSDSaveWarning.explanation(of: [.shapes, .adjustment(.curves), .text])
            == "Text and shape layers will become pixels. Adjustment layers PSD can't store will be left out: Curves. "
             + "A Chroma document keeps them all.")
        #expect(PSDSaveWarning.explanation(of: [.vectorMasks, .patternFills, .text, .shapes])
            == "Text, shape, and pattern fill layers will become pixels. Vector masks will become pixel masks. "
             + "A Chroma document keeps them all.")
        #expect(PSDSaveWarning.explanation(of: [.mergedMasks, .replacedPixelMasks, .omittedVectorMasks])
            == "Vector and pixel masks on the same layer will merge into one pixel mask. "
             + "Some disabled pixel masks will be replaced by rasterized vector masks. "
             + "Some vector masks will be left out entirely. A Chroma document keeps them all.")
        #expect(PSDSaveWarning.explanation(of: [.layers])
            == "A Bitmap PSD holds one image, so layers, masks, and effects will be merged. A Chroma document keeps them all.")
    }
}
