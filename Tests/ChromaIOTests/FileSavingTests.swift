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

    private func setAccessRule(_ rule: String, on file: URL) throws {
        let acl = try #require(acl_from_text("!#acl 1\ngroup::everyone::\(rule)\n"))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        try #require(acl_set_file(file.path, ACL_TYPE_EXTENDED, acl) == 0)
    }

    @Test(arguments: ["deny:execute", "deny:read", "deny,inherited:write"])
    func aSaveKeepsTheAccessListOrLeavesTheFileAlone(rule: String) throws {
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("art.chroma")
            defer { unlink(url.path) }
            try Data("old".utf8).write(to: url)
            let tag = try PropertyListSerialization.data(fromPropertyList: ["Red\n6"], format: .binary, options: 0)
            try #require(tag.withUnsafeBytes { setxattr(url.path, Self.tag, $0.baseAddress, tag.count, 0, 0) } == 0)
            try setAccessRule(rule, on: url)

            func save() throws {
                try FileIO.atomically(to: url) { try $0.write(contentsOf: Data("new".utf8)) }
            }
            if rule == "deny:read" {
                // The metadata copy needs read access. The original must still be at this path.
                var before = stat(), after = stat()
                try #require(lstat(url.path, &before) == 0)
                #expect(throws: IOError.self) { try save() }
                try #require(lstat(url.path, &after) == 0)
                #expect(after.st_ino == before.st_ino)
            } else {
                try save()
                #expect(try Data(contentsOf: url) == Data("new".utf8))
            }
            #expect(attribute(Self.tag, of: url) == tag)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["art.chroma"])
            let saved = try #require(acl_get_file(url.path, ACL_TYPE_EXTENDED))
            defer { acl_free(UnsafeMutableRawPointer(saved)) }
            let text = try #require(acl_to_text(saved, nil))
            defer { acl_free(text) }
            #expect(String(cString: text).contains(rule))
        }
    }

    @Test func aLinkToAnInaccessibleFileIsNeverOverwritten() throws {
        try withIOTestDirectory { dir in
            let file = dir.appendingPathComponent("art.chroma"), link = dir.appendingPathComponent("link.chroma")
            defer { unlink(file.path) }
            try Data("old".utf8).write(to: file)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            try setAccessRule("deny:readattr", on: file)
            #expect(throws: IOError.self) {
                try FileIO.atomically(to: link) { try $0.write(contentsOf: Data("new".utf8)) }
            }
            #expect(isLink(link))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == file.path)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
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

    @Test(arguments: [false, true])
    func aFixedDestinationRejectsLinksIntroducedAfterPreflight(duringEncoding: Bool) throws {
        try withIOTestDirectory { dir in
            let files = FileManager.default
            let url = dir.appending(path: "art.chroma"), other = dir.appending(path: "other.chroma")
            let original = Data("original".utf8)
            try original.write(to: other)
            try DocumentIO.withFixedDestinations([url]) {
                if !duringEncoding { try files.createSymbolicLink(at: url, withDestinationURL: other) }
                #expect(throws: IOError.self) {
                    try FileIO.atomically(to: url) { output in
                        try output.write(contentsOf: Data("changed".utf8))
                        if duringEncoding { try files.createSymbolicLink(at: url, withDestinationURL: other) }
                    }
                }
            }
            #expect(isLink(url))
            #expect(try Data(contentsOf: other) == original)
            #expect(try files.contentsOfDirectory(atPath: dir.path).count == 2)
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

    // MARK: Sizes

    /// 151 megapixels, one medium-format frame, takes 605 MB as 8-bit RGBA and more than the limit as 16-bit.
    @Test func theSizeLimitCountsTheStoredSamples() throws {
        try RasterIO.checkSize(width: 14_204, height: 10_652, depth: 8)
        for (width, height, depth) in [(14_204, 10_652, 16), (14_204, 10_652, nil), (20_000, 20_000, 8), (Int.max, 2, 8)] {
            do {
                try RasterIO.checkSize(width: width, height: height, depth: depth)
                Issue.record("\(width) × \(height) passed")
            } catch IOError.tooLarge {
            } catch { Issue.record("\(error)") }
        }
        #expect(!IOError.tooLarge.description.contains("damaged"))
    }
}
