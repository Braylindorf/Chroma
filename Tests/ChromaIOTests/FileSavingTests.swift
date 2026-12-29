import ChromaCore
@testable import ChromaIO
import Foundation
import Synchronization
import Testing

/// Saving replaces a file's contents and leaves the rest of it as it was.
@Suite struct FileSavingTests {
    private static let tag = "com.apple.metadata:_kMDItemUserTags"

    @Test func interruptedPSDLeavesNoChannelFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let scratch = folder.appending(path: "scratch")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Art.psd")
        let image = PixelBuffer(width: 8, height: 8, fill: .white)
        let document = Document(size: image.size)
        try DocumentIO.writePSD(document, flattened: image, to: url)
        let original = try Data(contentsOf: url)

        // Keep a second writer alive while the child exits without running any destructors.
        let layout = try PSDColorLayout(document: document, options: .init())
        let active = try PSDMergedChannels(BufferCompositeSource(image), layout: layout, large: false, matte: true, scratch: scratch)
        let before = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        await #expect(processExitsWith: .exitCode(37)) { [folder = folder as URL] in
            let scratch = folder.appending(path: "scratch")
            let image = PixelBuffer(width: 16, height: 16, fill: .black)
            let layout = try PSDColorLayout(document: Document(size: image.size), options: .init())
            let merged = try PSDMergedChannels(BufferCompositeSource(image), layout: layout, large: false, matte: true, scratch: scratch)
            try FileIO.atomically(to: folder.appending(path: "Art.psd")) { file in
                try merged.write(to: file)
                withExtendedLifetime(merged) { _exit(37) }
            }
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(before.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        let output = folder.appending(path: "other")
        try FileIO.atomically(to: output) { try active.write(to: $0) }
        let channels = try Data(contentsOf: output)
        #expect(!channels.isEmpty && original.suffix(channels.count) == channels)
    }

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

    /// A file moved into a shared folder keeps its own access. Only files created there inherit the folder's list.
    @Test func aSaveInASharedFolderAddsNoAccessList() throws {
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("art.chroma")
            try Data("old".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
            try setAccessRule("allow,file_inherit:read", on: dir)
            let control = dir.appendingPathComponent("control")
            try Data().write(to: control)
            let inherited = try #require(acl_get_file(control.path, ACL_TYPE_EXTENDED))
            acl_free(UnsafeMutableRawPointer(inherited))

            try FileIO.atomically(to: url) { try $0.write(contentsOf: Data("new".utf8)) }
            #expect(try Data(contentsOf: url) == Data("new".utf8))
            #expect(acl_get_file(url.path, ACL_TYPE_EXTENDED) == nil)
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o640)
        }
    }

    /// Files made in /tmp belong to wheel, which most accounts aren't in, and keep that group when they move.
    private static let canSetWheel = getuid() == 0 || {
        var groups = [gid_t](repeating: 0, count: Int(getgroups(0, nil)))
        return getgroups(Int32(groups.count), &groups) >= 0 && groups.contains(0)
    }()

    @Test(.disabled(if: canSetWheel, "This account can assign the group."),
          arguments: [(0o640, 0o600), (0o664, 0o644), (0o604, 0o600), (0o755, 0o755)])
    func aSaveNeverWidensAccessWhenItCannotKeepTheGroup(mode: Int, expected: Int) throws {
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("art.chroma")
            let source = URL(fileURLWithPath: "/private/tmp/chroma-test-\(UUID().uuidString)")
            defer { unlink(source.path) }
            try Data("old".utf8).write(to: source)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: source.path)
            try #require(rename(source.path, url.path) == 0)
            var before = stat(), after = stat()
            try #require(lstat(url.path, &before) == 0 && before.st_gid == 0)

            try FileIO.atomically(to: url) { try $0.write(contentsOf: Data("new".utf8)) }
            #expect(try Data(contentsOf: url) == Data("new".utf8))
            try #require(lstat(url.path, &after) == 0)
            #expect(after.st_uid == before.st_uid && after.st_gid != before.st_gid)
            #expect(Int(after.st_mode & 0o777) == expected)
        }
    }

    @Test(.disabled(if: canSetWheel, "This account can assign the group."))
    func anAccessEntryForTheOwningGroupNeverPassesToAnotherGroup() throws {
        try withIOTestDirectory { dir in
            let url = dir.appendingPathComponent("art.chroma")
            let source = URL(fileURLWithPath: "/private/tmp/chroma-test-\(UUID().uuidString)")
            defer { unlink(source.path) }
            try Data("old".utf8).write(to: source)
            let list = try #require(acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF00000010:::allow:read\n"))
            defer { acl_free(UnsafeMutableRawPointer(list)) }
            try #require(acl_set_file(source.path, ACL_TYPE_EXTENDED, list) == 0)
            try #require(rename(source.path, url.path) == 0)
            #expect(throws: IOError.self) {
                try FileIO.atomically(to: url) { try $0.write(contentsOf: Data("new".utf8)) }
            }
            #expect(try Data(contentsOf: url) == Data("old".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["art.chroma"])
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

    @Test(arguments: [ExportFormat.psd, .png, .tiff, .chroma])
    func aLinkedOutputCannotReplaceAnotherFormat(_ format: ExportFormat) throws {
        try withIOTestDirectory { dir in
            let target = dir.appending(path: format == .chroma ? "Original.psd" : "Original.chroma")
            let link = dir.appending(path: "Export." + format.fileExtension)
            let original = Document(size: .init(width: 9, height: 9))
            if format == .chroma {
                try DocumentIO.writePSD(original, flattened: PixelBuffer(width: 9, height: 9, fill: .white), to: target)
            } else {
                try DocumentIO.writeNative(original, to: target)
            }
            let bytes = try Data(contentsOf: target)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let doc = Document(size: .init(width: 4, height: 4))
            let image = PixelBuffer(width: 4, height: 4, fill: .white)
            #expect(throws: IOError.self) {
                switch format {
                case .psd: try DocumentIO.writePSD(doc, flattened: image, to: link)
                case .chroma: try DocumentIO.writeNative(doc, to: link)
                default:
                    try DocumentIO.export(image, workingProfile: .sRGB, resolution: 72, format: format,
                                          options: .init(), to: link)
                }
            }
            #expect(isLink(link))
            #expect(try Data(contentsOf: target) == bytes)
            #expect(try DocumentIO.read(from: target).size == original.size)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
        }
    }

    @Test func anExtensionlessScratchFileCanLiveInALinkedDirectory() throws {
        try withIOTestDirectory { dir in
            let folder = dir.appending(path: "Folder"), link = dir.appending(path: "Alias")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
            let file = folder.appending(path: "Scratch")
            try Data().write(to: file)
            let doc = Document(size: .init(width: 4, height: 4))
            try DocumentIO.writeNative(doc, to: link.appending(path: "Scratch"))
            #expect(try DocumentIO.read(from: file).size == doc.size)
        }
    }

    @Test(arguments: ["Original.psb", "Original", "Original.txt"])
    func aPSDLinkRequiresACompatibleDestination(_ name: String) throws {
        try withIOTestDirectory { dir in
            let target = dir.appending(path: name), link = dir.appending(path: "Export.psd")
            let bytes = Data("original".utf8)
            try bytes.write(to: target)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            #expect(throws: IOError.self) {
                try DocumentIO.writePSD(Document(size: .init(width: 4, height: 4)),
                                        flattened: PixelBuffer(width: 4, height: 4, fill: .white), to: link)
            }
            #expect(try Data(contentsOf: target) == bytes)
            #expect(isLink(link))
        }
    }

    @Test(arguments: [("psd", "PSD"), ("psb", "PSB"), ("jpg", "jpeg"), ("tiff", "TIF")])
    func matchingLinkTargetsKeepTheirNames(ext: String, targetExt: String) throws {
        try withIOTestDirectory { dir in
            let target = dir.appending(path: "Original." + targetExt)
            let link = dir.appending(path: "Export." + ext)
            try Data("old".utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let doc = Document(size: .init(width: 4, height: 4))
            let image = PixelBuffer(width: 4, height: 4, fill: .white)
            if ext == "psd" || ext == "psb" {
                try DocumentIO.writePSD(doc, flattened: image, to: link)
            } else {
                try DocumentIO.export(image, workingProfile: .sRGB, resolution: 72,
                                      format: ext == "jpg" ? .jpeg : .tiff, options: .init(), to: link)
            }
            #expect(isLink(link))
            #expect(try DocumentIO.read(from: target).size == doc.size)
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

    /// Allows only a file with the contents `expected`, or a free name.
    private final class Policy: ReplacementPolicy {
        let expected: Data?
        let afterCheck: @Sendable () -> Void
        let replaced = Mutex([ino_t]())

        init(expecting expected: String?, afterCheck: @escaping @Sendable () -> Void = {}) {
            self.expected = expected.map { Data($0.utf8) }
            self.afterCheck = afterCheck
        }

        func replacement(at destination: URL) -> Replacement? {
            defer { afterCheck() }
            guard (try? Data(contentsOf: destination)) == expected else { return nil }
            return expected == nil ? .takesFreeName : .replacesFile
        }

        func didReplace(_ destination: URL, with file: stat) { replaced.withLock { $0.append(file.st_ino) } }
    }

    /// Whether "new" was saved at `url`. Whatever happens, the folder has nothing else in it afterwards.
    private func isSaved(to url: URL, _ policy: Policy) throws -> Bool {
        defer { #expect((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path))?.allSatisfy { $0 == "art.chroma" } == true) }
        do {
            try DocumentIO.$replacementPolicy.withValue(policy) {
                try DocumentIO.withFixedDestinations([url]) {
                    try FileIO.atomically(to: url) { try $0.write(contentsOf: Data("new".utf8)) }
                }
            }
            var info = stat()
            #expect(lstat(url.path, &info) == 0 && policy.replaced.withLock { $0 } == [info.st_ino])
            #expect(try Data(contentsOf: url) == Data("new".utf8))
            return true
        } catch IOError.destinationChanged(let changed) {
            #expect(changed == url && policy.replaced.withLock { $0.isEmpty })
            return false
        }
    }

    @Test(arguments: [nil, "old"], [nil, "old", "theirs"])
    func onlyTheExpectedFileIsReplaced(expected: String?, found: String?) throws {
        try withIOTestDirectory { dir in
            let url = dir.resolvingSymlinksInPath().appending(path: "art.chroma")
            try found.map { try Data($0.utf8).write(to: url) }
            #expect(try isSaved(to: url, Policy(expecting: expected)) == (found == expected))
            #expect((try? Data(contentsOf: url)) == (found == expected ? "new" : found).map { Data($0.utf8) })
        }
    }

    /// Someone changes the old file after the save has copied its metadata.
    @Test(arguments: [("deny:execute", 0o644, 0o400), ("deny:write,writeattr,writeextattr,writesecurity", 0o400, 0o640)])
    func aMetadataChangeRightBeforeTheReplacementIsKept(rule: String, before: Int, after: Int) throws {
        try withIOTestDirectory { dir in
            let url = dir.resolvingSymlinksInPath().appending(path: "art.chroma")
            defer { unlink(url.path) }
            try Data("old".utf8).write(to: url)
            for name in [Self.tag, "com.example.removed"] { try #require(setxattr(url.path, name, "old", 3, 0, 0) == 0) }
            try #require(chmod(url.path, mode_t(before)) == 0)
            if before == 0o400 { try setAccessRule(rule, on: url) }
            let policy = Policy(expecting: "old", afterCheck: {
                if before == 0o400, let empty = acl_init(0) {
                    #expect(acl_set_file(url.path, ACL_TYPE_EXTENDED, empty) == 0)
                    acl_free(UnsafeMutableRawPointer(empty))
                    #expect(chmod(url.path, 0o600) == 0)
                }
                #expect(setxattr(url.path, Self.tag, "new", 3, 0, 0) == 0)
                #expect(removexattr(url.path, "com.example.removed", 0) == 0)
                #expect(chmod(url.path, mode_t(after)) == 0)
            })
            #expect(try isSaved(to: url, policy))
            var info = stat()
            #expect(lstat(url.path, &info) == 0 && Int(info.st_mode & 0o777) == after)
            #expect(attribute(Self.tag, of: url) == Data("new".utf8))
            #expect(attribute("com.example.removed", of: url) == nil)
            if let list = acl_get_file(url.path, ACL_TYPE_EXTENDED) {
                acl_free(UnsafeMutableRawPointer(list))
                Issue.record("The removed access list came back")
            }
        }
    }

    /// The volume itself refuses a name that was still free a moment before.
    @Test func aFileThatAppearsAfterTheCheckSurvives() throws {
        try withIOTestDirectory { dir in
            let url = dir.resolvingSymlinksInPath().appending(path: "art.chroma"), theirs = Data("theirs".utf8)
            let policy = Policy(expecting: nil, afterCheck: { try? theirs.write(to: url) })
            let isReplaced = try isSaved(to: url, policy)
            #expect(!isReplaced)
            #expect(try Data(contentsOf: url) == theirs)
        }
    }

    @Test func aTIFFBatchSchedulesOneCleanupPerOutputFolder() throws {
        try withIOTestDirectory { dir in
            let first = dir.resolvingSymlinksInPath(), second = first.appending(path: "Other")
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
            let outputs = [first, first, second, first].enumerated().map { index, folder in
                folder.appending(path: "slice-\(index).tiff")
            }
            let image = PixelBuffer(width: 4, height: 4, fill: .white)
            let scans = Mutex([String]())
            try FileIO.$scheduleCleanup.withValue({ folder in
                scans.withLock { $0.append(folder.path) }
                FileIO.removeAbandonedFiles(in: folder)
            }) {
                try DocumentIO.withFixedDestinations(outputs) {
                    for output in outputs {
                        // Slice export also checks each destination again in the individual encoder.
                        try DocumentIO.withFixedDestinations([output]) {
                            try DocumentIO.export(image, workingProfile: .sRGB, resolution: 72, format: .tiff,
                                                  options: .init(), to: output)
                        }
                    }
                }
                for output in outputs {
                    #expect(try DocumentIO.read(from: output).size == IntSize(width: 4, height: 4))
                }
                #expect(scans.withLock { $0.sorted() } == [first.path, second.path].sorted())
            }
        }
    }

    @Test func cleanupFollowsSuccessfulWritesEvenInAPartialBatch() throws {
        try withIOTestDirectory { dir in
            let file = dir.resolvingSymlinksInPath().appending(path: "art.chroma")
            let count = Mutex(0)
            func partialBatch() throws {
                try DocumentIO.withFixedDestinations([file]) {
                    #expect(throws: IOError.self) {
                        try FileIO.atomically(to: file) { _ in throw IOError.writeFailed("stop") }
                    }
                    #expect(count.withLock { $0 } == 0)
                    try FileIO.atomically(to: file) { _ in }
                    throw IOError.writeFailed("interrupted batch")
                }
            }
            try FileIO.$scheduleCleanup.withValue({ _ in count.withLock { $0 += 1 } }) {
                #expect(throws: IOError.self) { try partialBatch() }
                #expect(count.withLock { $0 } == 1)
                try DocumentIO.withFixedDestinations([file]) {
                    try FileIO.atomically(to: file) { _ in }
                }
                try FileIO.atomically(to: file) { _ in }
                #expect(count.withLock { $0 } == 3)
            }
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
