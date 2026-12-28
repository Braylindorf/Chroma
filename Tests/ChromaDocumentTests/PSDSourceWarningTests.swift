import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Testing

@MainActor @Suite(.serialized) struct PSDSourceWarningTests {
    /// A one-pixel file with an unreadable note, layer comp or preview record.
    private func source(_ key: String) -> Data {
        var data = Data("8BPS".utf8)
        data += [0, 1, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0, 0]
        if key == "notes" {
            data += [0, 0, 0, 0, 0, 0, 0, 28]
            data += Data(count: 8)
            data += Data("8BIMAnno".utf8)
            data += [0, 0, 0, 8, 0, 2, 0, 1, 0, 0, 0, 1]
        } else {
            data += [0, 0, 0, 16]
            data += Data("8BIM".utf8)
            data += [4, key == "layer comps" ? 41 : 12, 0, 0, 0, 0, 0, 4, 0, 0, 0, 1]
            data += Data(count: 4)
        }
        data += Data(count: 5)
        return data
    }

    @Test(arguments: ["notes", "layer comps", "preview"])
    func replacingTheSourceNamesWhatWillBeLost(_ key: String) async throws {
        try await withSaveFolder { folder in
            let url = folder.appending(path: "Poster.psd"), bytes = source(key)
            try bytes.write(to: url)
            let app = AppModel()
            let session = key == "notes" ? try await app.openInBackground(url) : try app.open(url)
            let window = DocumentWindow(session)
            defer { window.close() }
            session.newLayer()
            #expect(!session.canSaveInPlace)
            #expect(session.omittedPSDData?.contains(key) == true)
            var saved: Bool?
            DocumentActions.write(session, to: url, format: .psd) { saved = $0 }
            try #require(await eventually { saved != nil || window.question != nil })
            #expect(window.question?.localizedCaseInsensitiveContains(key) == true)
            window.answer(.alertThirdButtonReturn)
            try #require(await eventually { saved != nil })
            #expect(saved == false && session.isDirty)
            #expect(try Data(contentsOf: url) == bytes)

            let copy = folder.appending(path: "Copy.psd")
            saved = nil
            DocumentActions.write(session, to: copy, format: .psd) { saved = $0 }
            try #require(await eventually { saved != nil || window.question != nil })
            #expect(saved == true && session.canSaveInPlace)
            #expect(session.omittedPSDData == nil)
            #expect(window.question == nil)
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test func exportingOverARenamedSourceDefaultsToCancel() async throws {
        try await withSaveFolder { folder in
            let url = folder.appending(path: "Poster.psd"), bytes = source("notes")
            try bytes.write(to: url)
            let session = try AppModel().open(url), window = DocumentWindow(session)
            defer { window.close() }
            let destination = folder.appending(path: "Other.psd")
            try FileManager.default.moveItem(at: url, to: destination)
            let task = DocumentActions.export(from: session, to: [destination], format: .psd) {
                Issue.record("The source should not be replaced")
            }
            try #require(await eventually { window.question != nil })
            #expect(window.question?.contains("document notes") == true)
            window.answer(.alertFirstButtonReturn)
            guard case .failure(is DocumentActions.WriteCancelled) = await task.value else {
                Issue.record("Expected the export to be cancelled")
                return
            }
            #expect(try Data(contentsOf: destination) == bytes)
        }
    }

    @Test func confirmedReplacementClearsTheWarning() async throws {
        try await withSaveFolder { folder in
            let url = folder.appending(path: "Poster.psd")
            try source("notes").write(to: url)
            let session = try AppModel().open(url), window = DocumentWindow(session)
            defer { window.close() }
            session.newLayer()
            var saved: Bool?
            DocumentActions.write(session, to: url, format: .psd) { saved = $0 }
            try #require(await eventually { window.question != nil })
            window.answer(.alertSecondButtonReturn)
            try #require(await eventually { saved != nil })
            #expect(saved == true && session.canSaveInPlace)
            #expect(session.omittedPSDData == nil)
            #expect(try layerCount(url) == 2)
        }
    }

    @Test func exportRemembersTheSourceWhileSaveAsFinishes() async throws {
        try await withSaveFolder { folder in
            let original = folder.appending(path: "Poster.psd"), bytes = source("notes")
            try bytes.write(to: original)
            let session = try AppModel().open(original), window = DocumentWindow(session)
            defer { window.close() }
            var doc = session.document
            for _ in 0..<11 { doc.layers = [.group("Nested", children: doc.layers)] }
            var decision: ((PSDSaveWarning.Choice) -> Void)?
            var result: Result<Void, any Error>?
            DocumentActions.exportCopy(from: session, document: doc, to: original, replacing: FileRecord(original),
                                       format: .psd, options: .init(), confirm: { _, _, _, reply in
                decision = reply
            }) { _, outcome in result = outcome }
            let proceed = try #require(decision)
            // A previous Save As to a separate copy finishes during the nesting warning.
            session.markSaved(to: folder.appending(path: "Copy.chroma"), record: nil,
                              at: session.history.current.id, pixelAspectRatio: doc.pixelAspectRatio)
            proceed(.savePSD)
            try #require(await eventually { window.question != nil || result != nil })
            #expect(window.question?.contains("document notes") == true)
            window.answer(.alertFirstButtonReturn)
            try #require(await eventually { result != nil })
            #expect(try Data(contentsOf: original) == bytes)
        }
    }
}
