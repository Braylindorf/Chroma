import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
import ChromaTools
@testable import ChromaUI
@testable import ChromaTestSupport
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

    /// The unanswered PSB question must survive the Quit or Close that was waiting for Save As.
    @Test(arguments: [false, true], [true, false])
    func waitingForOversizedSaveAs(dirty: Bool, quits: Bool) async throws {
        _ = NSApplication.shared
        try await withSaveFolder { folder in
            let app = AppModel(swatchDefaults: TestDefaults.make(#function))
            let session = app.createDocument(.init(size: .init(width: 8, height: 8)))
            let window = DocumentWindow(session)
            defer { window.close() }
            if dirty { session.newLayer() }
            #expect(session.isDirty == dirty)
            let psd = folder.appending(path: "Copy.psd")
            let quit = QuitRequest()
            var closing: [Bool] = []
            var choose: ((DocumentFile?) -> Void)?
            var saved: [Bool] = []
            DocumentIO.$psdByteLimit.withValue(64) {
                DocumentActions.write(session, to: psd, format: .psd, confirm: PSDSaveWarning.present,
                                      retry: { _, _, _, _, answer in choose = answer }) { saved.append($0) }
            }
            #expect(session.isSaving)
            if quits { #expect(quit.ask(app) == .terminateLater) }
            else { DocumentActions.confirmClose(session, in: window.window) { closing.append($0) } }
            try #require(await eventually { choose != nil && (!quit.replies.isEmpty || !closing.isEmpty || window.asksToSave) })
            #expect((quits ? quit.replies : closing) == [false])
            #expect(quit.reviewed.isEmpty && !window.asksToSave)
            #expect(saved.isEmpty)
            if window.asksToSave { window.answer(.alertSecondButtonReturn) }
            choose?(nil)
            #expect(saved == [false])
            #expect(!FileManager.default.fileExists(atPath: psd.path))
        }
    }

    enum RetryOutcome: CaseIterable { case saved, cancelled, failed }

    @Test(arguments: RetryOutcome.allCases, [false, true])
    func quitFollowsThePSBRetry(_ outcome: RetryOutcome, quits: Bool) async throws {
        _ = NSApplication.shared
        try await withSaveFolder { folder in
            let app = AppModel(swatchDefaults: TestDefaults.make(#function))
            let session = app.createDocument(.init(size: .init(width: 8, height: 8)))
            let window = DocumentWindow(session)
            defer { window.close() }
            session.newLayer()
            let psd = folder.appending(path: "A.psd")
            let psb = folder.appending(path: outcome == .failed ? "Missing/B.psb" : "B.psb")
            let quit = QuitRequest()
            var saved: [Bool] = []
            var closed: [Bool] = []
            // Stand in only for the two system file panels. The window asks to save and
            // the quit delegate waits for that window's answer.
            @MainActor func close(_ reply: @escaping (Bool) -> Void) {
                DocumentActions.confirmClose(session, in: window.window, save: { s, finish in
                    DocumentIO.$psdByteLimit.withValue(64) {
                        DocumentActions.write(s, to: psd, format: .psd, confirm: PSDSaveWarning.present,
                                              retry: { _, _, _, _, choose in
                            choose(outcome == .cancelled ? nil : DocumentFile(psb))
                        }) { ok in
                            saved.append(ok)
                            finish(ok)
                        }
                    }
                }, proceed: reply)
            }
            if quits {
                quit.steps = [{ _, reply in close(reply) }]
                #expect(quit.ask(app) == .terminateLater)
            } else { close { closed.append($0) } }
            try #require(await eventually { window.asksToSave })
            window.answer(.alertFirstButtonReturn)
            try #require(await eventually { !quit.replies.isEmpty || !closed.isEmpty })
            #expect(saved == [outcome == .saved])
            #expect((quits ? quit.replies : closed) == saved)
            #expect(session.isDirty == (outcome != .saved))
            #expect(!FileManager.default.fileExists(atPath: psd.path))
            #expect(FileManager.default.fileExists(atPath: psb.path) == (outcome == .saved))
        }
    }

    @Test(arguments: [false, true])
    func waitingForAcceptedPSBRetry(quits: Bool) async throws {
        _ = NSApplication.shared
        try await withSaveFolder { folder in
            let app = AppModel(swatchDefaults: TestDefaults.make(#function))
            let session = app.createDocument(.init(size: .init(width: 8, height: 8)))
            let window = DocumentWindow(session)
            defer { window.close() }
            session.newLayer()
            let psd = folder.appending(path: "Copy.psd")
            let psb = folder.appending(path: "Large.psb")
            let quit = QuitRequest()
            var closed: [Bool] = []
            var saved: [Bool] = []
            var choose: ((DocumentFile?) -> Void)?
            DocumentIO.$psdByteLimit.withValue(64) {
                DocumentActions.write(session, to: psd, format: .psd, confirm: PSDSaveWarning.present,
                                      retry: { _, _, _, _, answer in choose = answer }) { saved.append($0) }
            }
            try #require(await eventually { choose != nil })
            choose?(DocumentFile(psb))
            try #require(session.isSaving)
            if quits { #expect(quit.ask(app) == .terminateLater) }
            else { DocumentActions.confirmClose(session, in: window.window) { closed.append($0) } }
            try #require(await eventually { !quit.replies.isEmpty || !closed.isEmpty })
            #expect((quits ? quit.replies : closed) == [true])
            #expect(saved == [true] && !session.isDirty && session.fileURL == psb)
            #expect(quit.reviewed.isEmpty && !window.asksToSave)
            #expect(try Data(contentsOf: psb)[5] == 2)
        }
    }

    @Test(arguments: [ExportFormat.psd, .psb])
    func exportLeavesSaveOnlyLossesForSave(format: ExportFormat) async throws {
        _ = NSApplication.shared
        try await withDirectory { directory in
            let s = session(directory, layers: [text, shape])
            let url = directory.appending(path: "Copy." + format.fileExtension)
            let result: Result<URL, any Error> = await withCheckedContinuation { done in
                DocumentActions.exportCopy(from: s, document: s.committedDocument, to: url,
                                           replacing: FileRecord(url), format: format, options: .init(),
                                           confirm: { _, _, _, decide in
                    Issue.record("Export asked about text or shapes")
                    decide(.cancel)
                }) { target, result in done.resume(returning: result.map { target }) }
            }
            #expect((try? result.get()) == url)
            let response = await save(s, choice: .cancel)
            #expect(response.asked == [[.text, .shapes]])
        }
    }

    @Test func failedRetryNamesThePSBExport() async throws {
        _ = NSApplication.shared
        try await withSaveFolder { folder in
            let s = session(folder, layers: [.pixels("Paint")])
            let psd = folder.appending(path: "Copy.psd")
            let psb = folder.appending(path: "Missing/Other.psb")
            let (target, result): (URL, Result<Void, any Error>) = await DocumentIO.$psdByteLimit.withValue(64) {
                await withCheckedContinuation { done in
                    DocumentActions.exportCopy(from: s, document: s.committedDocument, to: psd,
                                               replacing: FileRecord(psd), format: .psd, options: .init(),
                                               retry: { _, _, _, _, choose in choose(DocumentFile(psb)) }) {
                        done.resume(returning: ($0, $1))
                    }
                }
            }
            #expect(target == psb)
            guard case .failure(let error) = result else { Issue.record("Expected a failed retry"); return }
            #expect(!(error is PSDSizeLimit) && !(error is DocumentActions.WriteCancelled))
        }
    }

    @Test(arguments: [false, true])
    func retryHoldsTheFileFromPanelAcceptance(exporting: Bool) async throws {
        _ = NSApplication.shared
        try await withSaveFolder { folder in
            let s = session(folder, layers: [.pixels("Paint")], file: "Source.chroma")
            let window = DocumentWindow(s)
            defer { window.close() }
            let psd = folder.appending(path: "Copy.psd")
            let psb = folder.appending(path: "Other.psb")
            let changed = Data("New contents".utf8)
            try Data("Old".utf8).write(to: psb)
            let retry: PSBRetry.Choose = { _, _, _, _, choose in
                let accepted = DocumentFile(psb)
                do { try changed.write(to: psb, options: .atomic) }
                catch { Issue.record(error) }
                choose(accepted)
            }
            var completed: Bool?
            DocumentIO.$psdByteLimit.withValue(64) {
                if exporting {
                    DocumentActions.exportCopy(from: s, document: s.committedDocument, to: psd,
                                               replacing: FileRecord(psd), format: .psd, options: .init(), retry: retry) { _, result in
                        completed = (try? result.get()) != nil
                    }
                } else {
                    DocumentActions.write(s, to: psd, format: .psd, confirm: PSDSaveWarning.present,
                                          retry: retry) { completed = $0 }
                }
            }
            try #require(await eventually { window.question != nil || completed != nil })
            #expect(window.question?.contains("was changed outside this window") == true)
            window.answer(exporting ? .alertSecondButtonReturn : .alertThirdButtonReturn)
            #expect(await eventually { completed == false })
            #expect(try Data(contentsOf: psb) == changed)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func oversizedPSDNeedsItsOwnPSBDestination(exporting: Bool, cancelled: Bool) async throws {
        _ = NSApplication.shared
        try await withDirectory { directory in
            let s = session(directory, layers: [.pixels("Leaf")], file: "Source.chroma")
            let source = s.fileURL
            let url = directory.appending(path: "Poster.psd")
            let other = directory.appending(path: "Other.psb")
            let original = Data("Original".utf8)
            try original.write(to: url)
            try original.write(to: other)
            var attempts = 0
            let retry: PSBRetry.Choose = { _, failed, limit, isExport, finish in
                attempts += 1
                #expect(failed == url && isExport == exporting && limit == .bytes)
                finish(cancelled ? nil : DocumentFile(other))
            }
            let success: Bool = await DocumentIO.$psdByteLimit.withValue(64) {
                await withCheckedContinuation { done in
                    if exporting {
                        DocumentActions.exportCopy(from: s, document: s.committedDocument, to: url,
                                                   replacing: FileRecord(url), format: .psd, options: .init(), retry: retry) { target, result in
                            done.resume(returning: target == other && (try? result.get()) != nil)
                        }
                    } else {
                        DocumentActions.write(s, to: url, format: .psd, confirm: PSDSaveWarning.present,
                                              retry: retry) { done.resume(returning: $0) }
                    }
                }
            }
            #expect(attempts == 1 && success != cancelled)
            #expect(try Data(contentsOf: url) == original)
            #expect(s.fileURL == (exporting || cancelled ? source : other))
            #expect(s.isDirty == (exporting || cancelled))
            if cancelled {
                #expect(try Data(contentsOf: other) == original)
            } else {
                #expect(try Data(contentsOf: other)[5] == 2)
                #expect(try DocumentIO.read(from: other).layers.count == s.document.layers.count)
            }
        }
    }

    @Test(arguments: [ExportFormat.psd, .psb])
    func exportAndSaveShareTheGroupWarning(format: ExportFormat) async throws {
        _ = NSApplication.shared
        try await withDirectory { directory in
            var layer = Layer.pixels("Leaf")
            for _ in 0..<11 { layer = .group("Group", children: [layer]) }
            let session = session(directory, layers: [layer])
            let url = directory.appending(path: "Copy." + format.fileExtension)
            let original = Data("Original".utf8)
            try original.write(to: url)
            var asked: [[PSDSaveLoss]] = []
            @MainActor func export(_ answer: PSDSaveWarning.Choice) async -> Result<URL, any Error> {
                await withCheckedContinuation { done in
                    DocumentActions.exportCopy(from: session, document: session.committedDocument, to: url,
                                               replacing: FileRecord(url), format: format, options: .init(),
                                               confirm: { _, _, losses, decide in
                        asked.append(losses)
                        decide(answer)
                    }) { target, result in done.resume(returning: result.map { target }) }
                }
            }
            if case .success = await export(.cancel) { Issue.record("Export ignored Cancel") }
            #expect(asked == [[.groupDepth]])
            #expect(try Data(contentsOf: url) == original)
            _ = try await export(.savePSD).get()
            #expect(asked == [[.groupDepth], [.groupDepth]])
            #expect(session.isDirty)
            let copy = try DocumentIO.read(from: url)
            #expect(copy.layerTree.contains { $0.depth == 11 && $0.layer.name == "Leaf" })
            let result = await save(session, choice: .cancel)
            #expect(result.saved && result.asked.isEmpty)
            let native = directory.appending(path: "Kept.chroma")
            try DocumentIO.writeNative(copy, to: native)
            #expect(try DocumentIO.read(from: native).allLayers.count == copy.allLayers.count)
        }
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
    private func hosting<T>(_ session: EditorSession, _ body: () async throws -> T) async rethrows -> T {
        let window = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SessionWindows.shared.register(window, for: session)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            SessionWindows.shared.unregister(window)
            window.close()
        }
        return try await body()
    }

    private func saveAsPSD(_ session: EditorSession, to url: URL, confirm: PSDSaveWarning.Confirm) async -> Bool {
        await hosting(session) {
            await withCheckedContinuation { done in
                DocumentActions.write(session, to: url, format: .psd, confirm: confirm) { done.resume(returning: $0) }
            }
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

    /// A file without version info keeps the adjustment formula it was drawn with, which Save can't write back.
    @Test(arguments: ["psd", "psb"]) func savingOverAFileWithAnEarlierFormulaAsksFirst(type: String) async throws {
        try await withDirectory { directory in
            let url = directory.appendingPathComponent("poster.\(type)")
            var params = HueSaturationParams()
            params.lightness = 60
            let paint = Layer.pixels("Paint", buffer: PixelBuffer(width: 8, height: 8, fill: RGBA(r: 0.8, g: 0.3, b: 0.1)))
            let document = Document(size: IntSize(width: 8, height: 8),
                                    layers: [paint, Layer(name: "Light", content: .adjustment(.hueSaturation(params)))])
            try DocumentIO.writePSD(document, flattened: PixelBuffer(width: 8, height: 8), to: url)
            var file = try Data(contentsOf: url)
            // Its header, id and name take 8 bytes, and its length and contents 46. The section's length is at byte 30.
            let info = try #require(file.range(of: Data("8BIM".utf8) + [4, 33]))
            file.removeSubrange(info.lowerBound..<(info.lowerBound + 54))
            let length = file[30..<34].reduce(0) { $0 << 8 | UInt32($1) } - 54
            file.replaceSubrange(30..<34, with: withUnsafeBytes(of: length.bigEndian) { Data($0) })
            try file.write(to: url)

            let opened = try DocumentIO.readForEditing(from: url, labProfile: { _ in .sRGB }, labConversion: .init())
            #expect(opened.canSaveInPlace)
            let session = EditorSession(document: opened.document, name: "poster", app: AppModel(swatchDefaults: TestDefaults.make("released-psd")))
            session.fileURL = url
            session.newLayer()
            let cancelled = await save(session, choice: .cancel)
            #expect(cancelled.asked == [[.earlierFormulas]] && !cancelled.saved)
            #expect(try Data(contentsOf: url) == file)
            let saved = await save(session, choice: .savePSD)
            #expect(saved.asked == [[.earlierFormulas]] && saved.saved)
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

    @Test(arguments: ["psd", "psb"])
    func discardingAnEffectOutlineNeedsConsentEachTime(format: String) async throws {
        try await withDirectory { directory in
            var (layer, _) = try maskedLayer()
            layer.effectShapeMask = layer.vectorMask
            layer.vectorMask = nil
            var style = LayerStyle()
            style.stroke = StrokeEffect()
            layer.style = style
            let session = session(directory, layers: [layer], file: "poster." + format)
            let url = try #require(session.fileURL)
            let first = await save(session, choice: .savePSD)
            #expect(first.asked == [[.omittedEffectOutlines]])
            #expect(first.saved)
            let written = try Data(contentsOf: url)
            session.newLayer()
            let second = await save(session, choice: .cancel)
            #expect(second.asked == [[.omittedEffectOutlines]])
            #expect(!second.saved && session.isDirty)
            #expect(try Data(contentsOf: url) == written)
            #expect(PSDSaveWarning.explanation(of: [.omittedEffectOutlines]).contains("shape outlines"))
        }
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

    /// A closed path near the right edge of a 2048-pixel canvas. A 12-pixel canvas puts it beyond a PSD's reach.
    private func distantPath(_ name: String) -> VectorPath {
        let points = [CGPoint(x: 1536, y: 10), CGPoint(x: 1534, y: 12), CGPoint(x: 1532, y: 11)]
        return VectorPath(name: name, subpaths: [Subpath(anchors: points.map { PathAnchor($0) }, isClosed: true)])
    }

    private func croppedSession(_ directory: URL, width: Int, deletePixels: Bool = true, layers: [Layer] = [],
                                paths: (inout Document) -> Void) -> EditorSession {
        var document = Document(size: IntSize(width: 2048, height: 32), layers: layers)
        paths(&document)
        let session = EditorSession(document: document, name: "poster", app: AppModel())
        session.fileURL = directory.appendingPathComponent("poster.psd")
        session.perform("Crop") {
            $0 = ImageOps.crop($0, to: IntRect(x: 0, y: 0, width: width, height: 32), deletePixels: deletePixels)
        }
        return session
    }

    @Test(arguments: [false, true])
    func aNarrowCropAsksBeforeLeavingOutADistantPath(deletePixels: Bool) async throws {
        try await withDirectory { directory in
            let path = distantPath("Work Path")
            let fits = croppedSession(directory, width: 13, deletePixels: deletePixels) { $0.workPath = path }
            let url = try #require(fits.fileURL)
            let kept = await hosting(fits) { await save(fits, choice: .cancel) }
            #expect(kept.asked.isEmpty && kept.saved)
            #expect(try DocumentIO.read(from: url).workPath?.subpaths.first?.anchors.count == 3)
            let previous = try Data(contentsOf: url)

            let session = croppedSession(directory, width: 12, deletePixels: deletePixels) { $0.workPath = path }
            let cancelled = await hosting(session) { await save(session, choice: .cancel) }
            try #require(cancelled.asked.count == 1, "nothing was asked before a save that can't succeed")
            #expect(!cancelled.saved && session.isDirty)
            #expect(PSDSaveWarning.explanation(of: cancelled.asked[0])
                == "The path “Work Path” is too far from the canvas and will be left out. PSD paths can reach up to "
                 + "128 times the canvas width or height. Move the path closer to keep it. A Chroma document keeps them all.")
            #expect(try Data(contentsOf: url) == previous)

            let saved = await save(session, choice: .savePSD)
            #expect(saved.saved && saved.asked == cancelled.asked && !session.isDirty)
            #expect(try DocumentIO.read(from: url).workPath == nil)
            #expect(session.document.workPath == path && session.committedDocument.workPath == path)
            #expect(session.document.activePathID == session.committedDocument.activePathID)

            // Agreeing once doesn't cover the next save.
            session.newLayer()
            #expect(await save(session, choice: .cancel).asked == cancelled.asked)
        }
    }

    /// The remaining path keeps its own Unicode name, and the active path is never one the file lacks.
    @Test(arguments: [false, true])
    func theRemainingPathsStayInStep(distantIsActive: Bool) async throws {
        try await withDirectory { directory in
            let distant = distantPath("Détourage 🖋")
            let near = VectorPath(name: "東の輪郭", subpaths: [Subpath(anchors: [PathAnchor(CGPoint(x: 3, y: 4)),
                                                                           PathAnchor(CGPoint(x: 6, y: 8))])])
            let title = text
            let session = croppedSession(directory, width: 12, layers: [title]) {
                $0.paths = [distant, near]
                $0.activePathID = distantIsActive ? distant.id : near.id
            }
            let url = try #require(session.fileURL)
            let result = await hosting(session) { await save(session, choice: .savePSD) }
            // One question covers the text and the path.
            try #require(result.saved && result.asked.count == 1)
            let explanation = PSDSaveWarning.explanation(of: result.asked[0])
            #expect(explanation.contains("Text layers") && explanation.contains("“Détourage 🖋”"))
            #expect(!explanation.contains("東の輪郭"))
            #expect(session.acceptedPSDLosses == [.text])
            let read = try DocumentIO.read(from: url)
            #expect(read.paths.map(\.name) == ["東の輪郭"])
            #expect(read.paths.first?.subpaths.first?.anchors.count == 2)
            #expect(read.activePathID == (distantIsActive ? nil : read.paths.first?.id))
            #expect(session.document.paths == [distant, near])
            #expect(session.document.activePathID == (distantIsActive ? distant.id : near.id))
        }
    }

    @Test func aDamagedPathIsRefusedWithoutAsking() async throws {
        try await withDirectory { directory in
            let session = session(directory, layers: [.pixels("Pixels")])
            let url = try #require(session.fileURL), previous = Data([1, 2, 3])
            try previous.write(to: url)
            session.perform("Damage") {
                $0.workPath = VectorPath(name: "Work Path", subpaths: [
                    Subpath(anchors: [PathAnchor(CGPoint(x: Double.nan, y: 1))])
                ])
            }
            let saved = await saveAsPSD(session, to: url) { _, _, losses, decide in
                Issue.record("Offered to leave out a damaged path: \(losses)")
                decide(.savePSD)
            }
            #expect(!saved && session.isDirty)
            #expect(try Data(contentsOf: url) == previous)
        }
    }

    @Test func theWarningNamesAFewPathsAndCountsTheRest() {
        func explanation(_ names: [String]) -> String {
            var document = Document(size: IntSize(width: 12, height: 32))
            document.paths = names.map(distantPath)
            return PSDSaveWarning.explanation(of: DocumentIO.psdSaveLosses(in: document))
        }
        let advice = " are too far from the canvas and will be left out. PSD paths can reach up to 128 times the canvas "
            + "width or height. Move the paths closer to keep them. A Chroma document keeps them all."
        #expect(explanation(["One", ""]) == "The paths “One” and “Unnamed path”" + advice)
        #expect(explanation(["One", "Two", "Three", "Four"]) == "The paths “One”, “Two”, “Three”, and “Four”" + advice)
        #expect(explanation(["One", "Two", "Three", "Four", "Five"]) == "The paths “One”, “Two”, “Three”, and 2 more" + advice)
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
        #expect(PSDSaveWarning.explanation(of: [.translucentFills], format: "PSB")
            == "Effects on translucent solid colors may look different, because PSB stores the transparency as Opacity. "
             + "A Chroma document keeps them all.")
        #expect(PSDSaveWarning.explanation(of: [.layers])
            == "A Bitmap PSD holds one image, so layers, masks, and effects will be merged. A Chroma document keeps them all.")
    }
}
