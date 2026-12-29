@testable import ChromaUI
import Foundation
import Testing

/// What a window remembers about its file on volumes that keep file numbers and on those that don't, such as FAT disks.
@Suite struct FileRecordTests {
    private func withFile(_ body: (URL) async throws -> Void) async throws {
        let made = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        let file = DocumentFile(made).url.appending(path: "A.psd")
        try Data([1, 2, 3]).write(to: file)
        try await body(file)
    }

    private func date(_ url: URL, _ offset: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + offset)], ofItemAtPath: url.path)
    }

    /// A new number and date, as after ejecting a disk or restoring a backup.
    @Test(arguments: [true, false])
    func theContentsDecideWhenNumberOrDateDiffer(hasStableIdentity: Bool) async throws {
        try await withFile { file in
            try date(file, 0)
            let known = FileRecord(file, hasStableIdentity: hasStableIdentity).rememberingContents(at: file)
            let unread = FileRecord(file, hasStableIdentity: hasStableIdentity)
            #expect(await known.contents?.value != nil)
            for offset in [0, 1.5, 60, -60] {
                try Data([1, 2, 3]).write(to: file, options: .atomic)
                try date(file, offset)
                #expect(await known.difference(at: file) == nil)
                #expect(await unread.difference(at: file) == .changed, "nothing to compare with")
                try Data([1, 2, 4]).write(to: file)
                try date(file, offset)
                #expect(await known.difference(at: file) == .changed)
            }
            try Data([1, 2, 3, 4]).write(to: file)
            try date(file, 0)
            #expect(await known.difference(at: file) == .changed)
        }
    }

    /// A tag changes only the change time. What the person agreed to replace in a panel has to be exactly that file.
    @Test func aTagIsNoChangeEvenWithoutContentsToCompare() async throws {
        try await withFile { file in
            let unread = FileRecord(file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            #expect(!unread.isStill(at: file))
            #expect(await unread.difference(at: file) == nil)
            #expect(await unread.difference(at: file, isApproval: true) == .changed)
            #expect(await FileRecord(file).difference(at: file, isApproval: true) == nil)
        }
    }

    /// Reading a large file back from a server takes long, and its file numbers can change with every save.
    @Test func filesOnAServerAreNotReadAgain() async throws {
        try await withFile { file in
            try date(file, 0)
            let record = FileRecord(file, hasStableIdentity: false, isLocal: false).rememberingContents(at: file)
            #expect(record.contents == nil)
            try Data([1, 2, 3]).write(to: file, options: .atomic)
            try date(file, 0)
            #expect(await record.difference(at: file) == nil)
            try date(file, 5)
            #expect(await record.difference(at: file) == .changed)
        }
    }

    @Test func onlyFilesOnAServerAreFoundThere() {
        let volumes = [("/", true), ("/Volumes/Disk", true), ("/Volumes/Share", false)]
        for (path, server) in [("/Users/a/A.psd", nil), ("/Volumes/Disk/A.psd", nil), ("/Volumes/Share/A.psd", "/Volumes/Share"),
                               ("/Volumes/Share 2/A.psd", nil)] {
            #expect(SaveDestination.server(of: path, on: volumes) == server, "\(path)")
        }
        #expect(SaveDestination.server(of: FileManager.default.temporaryDirectory) == nil)
    }

    /// The other contents must not become the ones the window knows.
    @Test func aFileThatChangedBeforeItWasReadCannotBeCompared() async throws {
        try await withFile { file in
            let record = FileRecord(file)
            try Data([7, 8, 9]).write(to: file)
            try date(file, 5)
            let late = record.rememberingContents(at: file)
            #expect(await late.contents?.value == nil)
            #expect(await late.difference(at: file) == .changed)
        }
    }

    /// The date alone can't tell a file from another one that was written there a moment later.
    @Test func withoutStableNumbersAFileOfTheSameSizeIsNoticed() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = DocumentFile(folder).url.appending(path: "A.psd")
        for offset in [0, 1.0, 1.9] {
            try Data([1, 2, 3]).write(to: file)
            try date(file, 0)
            let record = FileRecord(file, hasStableIdentity: false)
            try Data([7, 8, 9]).write(to: file, options: .atomic)
            try date(file, offset)
            #expect(await record.difference(at: file) == .changed, "missed one dated \(offset) seconds later")
        }
    }

    @Test func aMoveIsFollowedOnlyWithStableNumbers() async throws {
        try await withFile { file in
            let exact = FileRecord(file), rounded = FileRecord(file, hasStableIdentity: false)
            let moved = file.deletingLastPathComponent().appending(path: "B.psd")
            #expect(exact.moved(from: file) == nil)
            try FileManager.default.moveItem(at: file, to: moved)
            #expect(exact.moved(from: file) == moved && rounded.moved(from: file) == nil)
            #expect(await exact.difference(at: moved) == nil)
            #expect(await rounded.difference(at: file) == .missing)
            // Something new under the old name makes it uncertain which of them the person means.
            try Data([9]).write(to: file)
            #expect(exact.moved(from: file) == nil)
            #expect(await exact.difference(at: file) == .changed)
        }
    }

    /// A name that was free may still be used, but not over a file that appeared there.
    @Test func aFileThatWasNeverThereMatchesNothing() async throws {
        try await withFile { file in
            let missing = file.deletingLastPathComponent().appending(path: "C.psd")
            let record = FileRecord(missing)
            #expect(record.moved(from: missing) == nil)
            #expect(await record.difference(at: missing) == nil)
            #expect(!record.isSameFile(as: record))
            try Data().write(to: missing)
            #expect(await record.difference(at: missing) == .changed)
        }
    }
}
