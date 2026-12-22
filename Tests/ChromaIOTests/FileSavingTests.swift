@testable import ChromaIO
import Foundation
import Testing

/// Saving replaces a file's contents and leaves the rest of it as it was.
@Suite struct FileSavingTests {
    private static let tag = "com.apple.metadata:_kMDItemUserTags"

    private func attribute(_ name: String, of url: URL) -> Data? {
        let count = getxattr(url.path, name, nil, 0, 0, 0)
        guard count >= 0 else { return nil }
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, count, 0, 0) }
        return read == count ? data : nil
    }

    private func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    @Test func replacingAFileKeepsItsMetadata() throws {
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("art.chroma")
            try Data("old".utf8).write(to: url)
            let tag = Data("tagged".utf8), born = Date(timeIntervalSince1970: 1_000_000_000)
            #expect(tag.withUnsafeBytes { setxattr(url.path, Self.tag, $0.baseAddress, tag.count, 0, 0) } == 0)
            try FileManager.default.setAttributes([.posixPermissions: 0o600, .creationDate: born, .modificationDate: born],
                                                  ofItemAtPath: url.path)
            try FileIO.atomically(to: url) { try $0.write(contentsOf: Data("new".utf8)) }

            #expect(try Data(contentsOf: url) == Data("new".utf8))
            #expect(attribute(Self.tag, of: url) == tag)
            let after = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(after[.posixPermissions] as? Int == 0o600)
            #expect(after[.creationDate] as? Date == born)
            #expect(try #require(after[.modificationDate] as? Date) > Date(timeIntervalSinceNow: -60))
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["art.chroma"])
        }
    }

    @Test func savingThroughALinkReplacesTheFileItPointsTo() throws {
        try withIOTestDirectory { dir in
            let folder = dir.appendingPathComponent("elsewhere")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let file = folder.appendingPathComponent("art.chroma"), link = dir.appendingPathComponent("link.chroma")
            try Data("old".utf8).write(to: file)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            try FileIO.atomically(to: link) { try $0.write(contentsOf: Data("new".utf8)) }
            #expect(isLink(link))
            #expect(try Data(contentsOf: file) == Data("new".utf8))
        }
    }

    @Test func aFailedSaveKeepsTheFile() throws {
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("art.chroma")
            try Data("old".utf8).write(to: url)
            #expect(throws: IOError.self) { try FileIO.atomically(to: url) { _ in throw IOError.writeFailed("stop") } }
            #expect(try Data(contentsOf: url) == Data("old".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["art.chroma"])
        }
    }

    @Test func onlyAbandonedSavesAreRemoved() throws {
        try withIOTestDirectory { dir in
            func file(_ name: String, age: TimeInterval) throws {
                let url = dir.appendingPathComponent(name)
                try Data("x".utf8).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
            }
            let old = ".chroma-save-\(UUID().uuidString)", recent = ".chroma-save-\(UUID().uuidString)"
            try file(old, age: 200_000)
            try file(recent, age: 60)
            try file(".chroma-save-notes", age: 200_000)
            try file("art.chroma", age: 200_000)
            FileIO.removeAbandonedFiles(in: dir)
            #expect(try Set(FileManager.default.contentsOfDirectory(atPath: dir.path)) == [recent, ".chroma-save-notes", "art.chroma"])
        }
    }
}
