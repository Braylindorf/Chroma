import AppKit
import ChromaCore
import ChromaIO
@testable import ChromaTestSupport
@testable import ChromaUI
import Foundation
import Testing

/// Saves and exports to one file end in the order they were asked for, whichever command they came from.
@MainActor @Suite(.serialized) struct ExportOrderingTests {
    private struct Failure: Error {}
    @MainActor private final class Log { var finished: [String] = [] }

    /// A Save whose writer waits for `gate` with the snapshot it took.
    private func save(_ session: EditorSession, to url: URL, after gate: DispatchSemaphore? = nil, fails: Bool = false, log: Log) {
        DocumentActions.write(session, to: url, format: .psd, writer: { document, _, target in
            gate?.wait()
            if fails { throw Failure() }
            try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: target)
        }) { _ in log.finished.append("save") }
    }

    private func export(_ session: EditorSession, to url: URL, after gate: DispatchSemaphore? = nil, fails: Bool = false, log: Log) {
        let document = session.committedDocument
        let export = DocumentActions.export(from: session, to: [url], format: .psd) {
            gate?.wait()
            if fails { throw Failure() }
            try DocumentActions.exportDocument(document, format: .psd, options: .init(), to: url)
        }
        Task {
            _ = await export.value
            log.finished.append("export")
        }
    }

    /// The first write is held until the second had every chance to overtake it.
    @Test(arguments: [false, true], [false, true])
    func theLaterRequestDecidesWhatTheFileHolds(saveFirst: Bool, firstFails: Bool) async throws {
        try await withSaveFolder { folder in
            let file = folder.appending(path: "A.psd"), link = folder.appending(path: "Link.psd")
            let elsewhere = folder.appending(path: "Elsewhere.psd")
            let session = AppModel().createDocument(.init(size: .init(width: 8, height: 8)))
            let window = DocumentWindow(session)
            defer { window.close() }
            try DocumentActions.exportDocument(session.document, format: .psd, options: .init(), to: file)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            session.newLayer()
            let gate = DispatchSemaphore(value: 0), log = Log(), other = Log()
            defer { gate.signal() }
            if saveFirst { save(session, to: file, after: gate, fails: firstFails, log: log) }
            else { export(session, to: file, after: gate, fails: firstFails, log: log) }
            session.newLayer()
            // A save through a link names the same file. An export gets the resolved path from its panel.
            if saveFirst { export(session, to: file, log: log) } else { save(session, to: link, log: log) }
            export(session, to: elsewhere, log: other)
            #expect(await eventually { other.finished == ["export"] }, "an unrelated file waited")
            try await Task.sleep(for: .milliseconds(150))
            #expect(log.finished.isEmpty)
            gate.signal()
            // A failed save explains itself on the window. That must not hold up the export either.
            #expect(await eventually { log.finished.count == 2 })
            #expect(log.finished == (saveFirst ? ["save", "export"] : ["export", "save"]))
            #expect(try layerCount(file) == 3)
            // Export is a copy: only Save marks the document saved.
            #expect(session.isDirty == saveFirst)
        }
    }

    @Test(arguments: [SliceExport.Batch.slices, .artboards])
    func aBatchWaitsForAnExportToOneOfItsFiles(_ batch: SliceExport.Batch) async throws {
        try await withSaveFolder { folder in
            var document = Document(size: .init(width: 16, height: 16), background: .white)
            document.slices = [Slice(rect: .init(x: 0, y: 0, width: 4, height: 4)), Slice(rect: .init(x: 4, y: 0, width: 5, height: 5))]
            for index in 0..<2 {
                var board = Layer(name: "Board \(index)", content: .group(GroupContent()))
                board.artboard = Artboard(rect: .init(x: index * 8, y: 0, width: 4 + index, height: 4 + index))
                document.layers.append(board)
            }
            let snapshot = document
            let targets = batch.targets(snapshot, baseName: "Set", format: .png, in: folder)
            try #require(targets.count == 2)
            let session = AppModel().createDocument(.init(size: .init(width: 8, height: 8)))
            let single = targets[1], gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            let first = DocumentActions.export(from: session, to: [single], format: .png) {
                gate.wait()
                try DocumentActions.exportDocument(snapshot, format: .png, options: .init(), to: single)
            }
            let second = DocumentActions.export(from: session, to: targets, format: .png) {
                try batch.write(snapshot, baseName: "Set", format: .png, to: folder)
            }
            try await Task.sleep(for: .milliseconds(150))
            #expect(!FileManager.default.fileExists(atPath: targets[0].path))
            gate.signal()
            try await first.value.get()
            let written = try await second.value.get()
            #expect(written == targets)
            #expect(try DocumentIO.read(from: single).size.width < 16, "the older export replaced the batch's file")
        }
    }

    @Test func quitWaitsForAnExport() async throws {
        try await withSaveFolder { folder in
            let session = AppModel().createDocument(.init(size: .init(width: 8, height: 8)))
            let gate = DispatchSemaphore(value: 0), log = Log(), file = folder.appending(path: "Copy.psd")
            defer { gate.signal() }
            export(session, to: file, after: gate, log: log)
            var replies: [Bool] = []
            let decision = ChromaAppDelegate().terminationDecision(for: session.app, review: { _, _ in .terminateCancel },
                                                                   reply: { replies.append($0) })
            #expect(decision == .terminateLater && replies.isEmpty)
            gate.signal()
            #expect(await eventually { !replies.isEmpty })
            #expect(replies == [true])
            let written = try layerCount(file)
            #expect(written == 1)
        }
    }

    /// A server that stopped responding can't even tell where the first file is.
    @Test func aLocalExportDoesNotWaitForALookupOnAServer() async throws {
        try await withSaveFolder { folder in
            let session = AppModel().createDocument(.init(size: .init(width: 8, height: 8))), log = Log(), gate = WorkerGate()
            let lookup = Task.detached { () -> [SaveDestination?] in gate.hold { [nil] } }
            let stuck = DocumentActions.inOrder(for: session, WriteClaim(), [folder.appending(path: "Server.psd")], isExport: true,
                                                on: ["/Volumes/Server"], to: lookup, stopped: false, write: { _ in true },
                                                replaced: { _, _ in }, settle: { _, _ in false })
            export(session, to: folder.appending(path: "Local.psd"), log: log)
            let isDone = await eventually(within: 10) { log.finished == ["export"] }
            #expect(isDone, "waits for the server")
            gate.open()
            #expect(await stuck.value)
        }
    }
}
