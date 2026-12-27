@testable import ChromaUI
import Foundation
import Testing

/// What a window remembers about its file on volumes that keep file numbers and on those that don't, such as FAT disks.
@Suite struct FileRecordTests {
    private func withFile(_ body: (URL) throws -> Void) throws {
        let made = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: made) }
        let file = DocumentFile(made).url.appending(path: "A.psd")
        try Data([1, 2, 3]).write(to: file)
        try body(file)
    }

    private func date(_ url: URL, _ offset: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000 + offset)], ofItemAtPath: url.path)
    }

    @Test func withoutStableNumbersSizeAndARoundedDateDecide() throws {
        try withFile { file in
            try date(file, 0)
            let exact = FileRecord(file), rounded = FileRecord(file, hasStableIdentity: false)
            // The same bytes under another number and a date rounded to two seconds, as after ejecting a disk.
            try Data([1, 2, 3]).write(to: file, options: .atomic)
            try date(file, 1.5)
            #expect(exact.difference(at: file) == .changed)
            #expect(rounded.difference(at: file) == nil)
            try date(file, 60)
            #expect(rounded.difference(at: file) == .changed)
            try date(file, 0)
            try Data([1, 2, 3, 4]).write(to: file)
            try date(file, 0)
            #expect(rounded.difference(at: file) == .changed)
        }
    }

    @Test func aMoveIsFollowedOnlyWithStableNumbers() throws {
        try withFile { file in
            let exact = FileRecord(file), rounded = FileRecord(file, hasStableIdentity: false)
            let moved = file.deletingLastPathComponent().appending(path: "B.psd")
            #expect(exact.moved(from: file) == nil)
            try FileManager.default.moveItem(at: file, to: moved)
            #expect(exact.moved(from: file) == moved && rounded.moved(from: file) == nil)
            #expect(exact.difference(at: moved) == nil)
            #expect(rounded.difference(at: file) == .missing)
            // Something new under the old name makes it uncertain which of them the person means.
            try Data([9]).write(to: file)
            #expect(exact.moved(from: file) == nil && exact.difference(at: file) == .changed)
        }
    }

    @Test func aFileThatWasNeverThereMatchesNothing() throws {
        try withFile { file in
            let missing = file.deletingLastPathComponent().appending(path: "C.psd")
            let record = FileRecord(missing)
            #expect(record.difference(at: missing) == .missing && record.moved(from: missing) == nil)
            #expect(!record.isSameFile(as: record))
            try Data().write(to: missing)
            #expect(record.difference(at: missing) == .changed)
        }
    }
}
