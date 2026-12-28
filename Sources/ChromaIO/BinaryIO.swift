import Compression
import Darwin
import Foundation
import Synchronization

/// A bounded view into a file. Sections keep the original storage and their own read limit.
struct ByteReader: Sendable {
    let data: Data
    private(set) var offset: Int
    let end: Int
    var remaining: Int { end - offset }

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
        end = data.endIndex
    }

    private init(data: Data, start: Int, end: Int) {
        self.data = data
        offset = start
        self.end = end
    }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, count <= remaining else { throw IOError.corrupt("truncated binary section") }
        offset += count
    }

    mutating func section(_ count: Int) throws -> ByteReader {
        let start = offset
        try skip(count)
        return ByteReader(data: data, start: start, end: offset)
    }

    mutating func bytes(_ count: Int) throws -> Data {
        let section = try section(count)
        return data[section.offset..<section.end]
    }

    mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let start = offset
        try skip(MemoryLayout<T>.size)
        return data.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: start - data.startIndex, as: T.self)) }
    }

    mutating func u8() throws -> UInt8 { try number(UInt8.self) }
    mutating func u16() throws -> Int { Int(try number(UInt16.self)) }
    mutating func i16() throws -> Int { Int(try number(Int16.self)) }
    mutating func u32() throws -> Int { Int(try number(UInt32.self)) }
    mutating func i32() throws -> Int { Int(try number(Int32.self)) }
    mutating func u64() throws -> Int {
        guard let value = Int(exactly: try number(UInt64.self)) else { throw IOError.corrupt("section length overflow") }
        return value
    }

    mutating func tag() throws -> String { String(decoding: try bytes(4), as: UTF8.self) }

    mutating func unicode() throws -> String {
        let count = try u32()
        return String(decoding: try (0..<checkedUnicodeCount(count)).map { _ in try number(UInt16.self) }, as: UTF16.self)
    }

    private func checkedUnicodeCount(_ count: Int) throws -> Int {
        guard count <= remaining / 2 else { throw IOError.corrupt("truncated Unicode string") }
        return count
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func appendTag(_ value: String) { append(contentsOf: value.utf8) }

    mutating func appendSized(_ value: Data) throws {
        guard let count = UInt32(exactly: value.count) else { throw IOError.writeFailed("section exceeds 4 GiB") }
        appendBE(count)
        append(value)
    }

    mutating func appendUnicode(_ value: String) {
        appendBE(UInt32(value.utf16.count))
        for unit in value.utf16 { appendBE(unit) }
    }
}

extension DocumentIO {
    /// An open document already names its resolved entry. A batch names entries in the chosen folder.
    /// Check the whole batch before writing its first file, then keep that policy through the synchronous encoders.
    package static func withFixedDestinations<T>(_ urls: [URL], write: () throws -> T) throws -> T {
        for url in urls {
            var info = stat()
            if lstat(url.path, &info) == 0 {
                guard info.st_mode & S_IFMT != S_IFLNK else { throw FileIO.linkError(url) }
                guard info.st_mode & S_IFMT == S_IFREG else {
                    throw IOError.writeFailed("“\(url.lastPathComponent)” is not a regular file. Choose a different name or folder.")
                }
            } else if errno != ENOENT {
                throw IOError.writeFailed("could not check the destination “\(url.lastPathComponent)”")
            }
        }
        // Each slice checks its destination again. Keep the outer batch's cleanup schedule.
        if FileIO.fixedDestinations { return try write() }
        let scheduled = Mutex(Set<String>())
        let schedule = FileIO.scheduleCleanup
        return try FileIO.$fixedDestinations.withValue(true) {
            try FileIO.$scheduleCleanup.withValue({ directory in
                let path = directory.standardizedFileURL.path
                if scheduled.withLock({ $0.insert(path).inserted }) { schedule(directory) }
            }, operation: write)
        }
    }
}

/// Decides whether a finished file may take its place. Called on the writing thread.
package protocol ReplacementPolicy: Sendable {
    /// What the new file may do at `destination`, asked once, right before it is put there. Nil refuses.
    func replacement(at destination: URL) -> Replacement?
    /// `file` describes the new file in its place.
    func didReplace(_ destination: URL, with file: stat)
}

package enum Replacement: Sendable { case replacesFile, takesFreeName }

extension DocumentIO {
    /// Holds each file that a write finishes to what the policy allows. A refusal throws `IOError.destinationChanged`
    /// and leaves what is at the destination as it is.
    @TaskLocal package static var replacementPolicy: (any ReplacementPolicy)?
}

enum FileIO {
    @TaskLocal fileprivate static var fixedDestinations = false

    @TaskLocal static var scheduleCleanup: @Sendable (URL) -> Void = { directory in
        DispatchQueue.global(qos: .utility).async { removeAbandonedFiles(in: directory) }
    }

    fileprivate static func linkError(_ url: URL) -> IOError {
        .writeFailed("“\(url.lastPathComponent)” is now a symbolic link. Choose a different name or folder.")
    }

    /// Cap allocations from a single raster or channel while allowing much larger sparse documents.
    static let maximumRasterBytes = 1 << 30

    static func rasterByteCount(width: Int, height: Int, stride: Int) throws -> Int {
        let (area, areaOverflow) = width.multipliedReportingOverflow(by: height)
        let (bytes, bytesOverflow) = area.multipliedReportingOverflow(by: stride)
        guard width >= 0, height >= 0 else { throw IOError.corrupt("negative raster dimensions") }
        guard !areaOverflow, !bytesOverflow, bytes <= maximumRasterBytes else { throw IOError.tooLarge }
        return bytes
    }

    private static let temporaryPrefix = ".chroma-save-"

    /// Gives a file about to replace `original` its tags and other extended attributes, access list, group, permissions
    /// and creation date. A failed transfer must stop the rename while the original is still intact. macOS lets
    /// few accounts assign an owner or group, so those can differ. Another group gets no access the original didn't give it.
    /// Returns the version it copied from, or nil without a file there.
    private static func keepMetadata(of original: URL, on replacement: URL) throws -> MetadataVersion? {
        // Read before copying, so that a change during the copy shows later.
        var info = stat()
        guard lstat(original.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw IOError.writeFailed("could not read the existing file’s attributes")
        }
        if info.st_mode & S_IFMT == S_IFLNK {
            if fixedDestinations { throw linkError(original) }
            // Resolution can fail when the target denies access. Only replace a genuinely dangling link.
            var target = stat()
            if stat(original.path, &target) != 0, errno == ENOENT { return MetadataVersion(info) }
            throw IOError.writeFailed("could not resolve the link to the existing file")
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return MetadataVersion(info) }
        if info.st_birthtimespec.tv_sec != 0 || info.st_birthtimespec.tv_nsec != 0 {
            let born = Date(timeIntervalSince1970: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9)
            try FileManager.default.setAttributes([.creationDate: born], ofItemAtPath: replacement.path)
        }
        guard copyfile(original.path, replacement.path, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0 else {
            throw IOError.writeFailed("could not preserve the existing file’s extended attributes")
        }
        let access = try accessList(of: original, copyingTo: replacement)
        if chown(replacement.path, info.st_uid, info.st_gid) != 0 { _ = chown(replacement.path, uid_t.max, info.st_gid) }
        var saved = stat()
        var mode = info.st_mode & 0o777
        guard lstat(replacement.path, &saved) == 0 else {
            throw IOError.writeFailed("could not preserve the existing file’s attributes and permissions")
        }
        if saved.st_gid != info.st_gid {
            guard access?.range(of: owningGroup) == nil else {
                throw IOError.writeFailed("could not preserve the access list of the existing file’s group")
            }
            // Members of either group could gain access, so keep only what the group and everyone else both had.
            let shared = mode >> 3 & mode & 0o007
            mode = mode & 0o700 | shared << 3 | shared
        }
        guard chmod(replacement.path, mode) == 0,
              try accessList(of: replacement) == access else {
            throw IOError.writeFailed("could not preserve the existing file’s attributes and permissions")
        }
        return MetadataVersion(info)
    }

    /// Changes with every edit of a file's attributes, access list or permissions, where the volume keeps change times.
    private struct MetadataVersion: Equatable {
        let device: dev_t, file: ino_t, seconds: Int, nanoseconds: Int

        init(_ info: stat) {
            (device, file) = (info.st_dev, info.st_ino)
            (seconds, nanoseconds) = (info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec)
        }
    }

    /// Copies the metadata again when someone changed it after `copied`. A file that changes all the time can't hold up the
    /// save, and what changes between the last look and the rename is lost.
    private static func refreshMetadata(of original: URL, on replacement: URL, copied: MetadataVersion?) throws {
        var copied = copied
        for _ in 0..<3 {
            var info = stat()
            guard lstat(original.path, &info) == 0, MetadataVersion(info) != copied else { return }
            // The first copy can have taken away the permission to write another one.
            guard clearAccessList(of: replacement), chmod(replacement.path, 0o600) == 0 else {
                throw IOError.writeFailed("could not preserve the existing file’s attributes and permissions")
            }
            copied = try keepMetadata(of: original, on: replacement)
        }
    }

    /// The identifier of an access list entry for whichever group owns the file.
    private static let owningGroup = Data([0xAB, 0xCD, 0xEF, 0xAB, 0xCD, 0xEF, 0xAB, 0xCD, 0xEF, 0xAB, 0xCD, 0xEF, 0, 0, 0, 0x10])

    /// COPYFILE_ACL can succeed while omitting inherited entries. Set the whole list and compare its
    /// binary representation after the ownership and mode changes, including the order and inheritance flags.
    /// Without a list on `file`, clear the one `replacement` inherited from its folder.
    private static func accessList(of file: URL, copyingTo replacement: URL? = nil) throws -> Data? {
        let failure = IOError.writeFailed("could not preserve the existing file’s access list")
        guard let list = acl_get_file(file.path, ACL_TYPE_EXTENDED) else {
            guard errno == ENOENT || errno == ENOTSUP else { throw failure }
            if let replacement, !clearAccessList(of: replacement) { throw failure }
            return nil
        }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        if let replacement, acl_set_file(replacement.path, ACL_TYPE_EXTENDED, list) != 0 { throw failure }
        let size = acl_size(list)
        guard size > 0 else { throw failure }
        var data = Data(count: size)
        guard data.withUnsafeMutableBytes({ acl_copy_ext($0.baseAddress, list, size) }) == size else { throw failure }
        return data
    }

    /// False when the file still has a list afterwards.
    private static func clearAccessList(of file: URL) -> Bool {
        guard let list = acl_get_file(file.path, ACL_TYPE_EXTENDED) else { return true }
        acl_free(UnsafeMutableRawPointer(list))
        guard let empty = acl_init(0) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(empty)) }
        return acl_set_file(file.path, ACL_TYPE_EXTENDED, empty) == 0
    }

    /// Removes what a save left in `directory` when the app or the Mac stopped in the middle of it. A save in progress
    /// keeps writing to its file, so one that is a day old belongs to none.
    static func removeAbandonedFiles(in directory: URL, before limit: Date = Date(timeIntervalSinceNow: -86_400)) {
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
        for file in files ?? [] where file.lastPathComponent.hasPrefix(temporaryPrefix) {
            guard UUID(uuidString: String(file.lastPathComponent.dropFirst(temporaryPrefix.count))) != nil,
                  let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true, let modified = values.contentModificationDate, modified < limit else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func atomically(to url: URL, format: ExportFormat? = nil, _ write: (FileHandle) throws -> Void) throws {
        try atomically(to: url, format: format, withTemporaryURL: { file, _ in try write(file) })
    }

    static func atomically(to url: URL, format: ExportFormat?, withTemporaryURL write: (FileHandle, URL) throws -> Void) throws {
        // Never resolve a bound entry again, even if it became a link after the preflight.
        let destination = fixedDestinations ? url : url.resolvingSymlinksInPath()
        try format?.validateDestination(destination, directWriteTo: fixedDestinations ? nil : url)
        let directory = destination.deletingLastPathComponent()
        // A replacement link can also be an ancestor of an otherwise ordinary file.
        if fixedDestinations, directory.resolvingSymlinksInPath().path != directory.standardizedFileURL.path {
            throw IOError.writeFailed("the destination folder now points elsewhere. Choose a new location.")
        }
        let temporary = directory.appendingPathComponent(temporaryPrefix + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            // The person's alone until it has the permissions of the file it replaces.
            let replaces = FileManager.default.fileExists(atPath: destination.path)
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                                 attributes: replaces ? [.posixPermissions: 0o600] : nil) else {
                throw IOError.writeFailed("cannot create a temporary file")
            }
            let file = try FileHandle(forWritingTo: temporary)
            defer { try? file.close() }
            try write(file, temporary)
            try file.synchronize()
            try file.close()
            let copied = try keepMetadata(of: destination, on: temporary)
            try replace(destination, with: temporary, metadataFrom: copied)
            scheduleCleanup(directory)
        } catch let limit as PSDSizeLimit {
            throw limit
        } catch let error as IOError {
            throw error
        } catch {
            throw IOError.writeFailed(error.localizedDescription)
        }
    }

    /// Moves `temporary` to `destination`, on the same volume. rename replaces an existing file atomically. What another
    /// program writes there between the check and the rename is lost.
    private static func replace(_ destination: URL, with temporary: URL, metadataFrom copied: MetadataVersion?) throws {
        func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var file = stat(), placed = stat()
        let policy = DocumentIO.replacementPolicy
        guard let replacement = policy.map({ $0.replacement(at: destination) }) ?? .replacesFile else {
            throw IOError.destinationChanged(destination)
        }
        // The policy can take a while, because it may read the whole file.
        if replacement == .replacesFile { try refreshMetadata(of: destination, on: temporary, copied: copied) }
        guard lstat(temporary.path, &file) == 0 else { throw systemError() }
        switch replacement {
        case .takesFreeName:
            if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { break }
            if errno == EEXIST { throw IOError.destinationChanged(destination) }
            // Some volumes can't refuse a taken name.
            guard errno == ENOTSUP || errno == EINVAL else { throw systemError() }
            fallthrough
        case .replacesFile:
            guard rename(temporary.path, destination.path) == 0 else { throw systemError() }
        }
        // The rename changed only the file's change time.
        if lstat(destination.path, &placed) == 0, placed.st_ino == file.st_ino { file.st_ctimespec = placed.st_ctimespec }
        policy?.didReplace(destination, with: file)
    }

    /// Private, seekable scratch storage with deterministic cleanup on cancellation or failure.
    static func withScratch<T>(_ use: (FileHandle) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chroma-raster-\(UUID())")
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw IOError.writeFailed("could not create raster scratch space")
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        return try use(file)
    }

    static func readExactly(_ count: Int, from file: FileHandle) throws -> Data {
        guard let data = try file.read(upToCount: count), data.count == count else {
            throw IOError.writeFailed("incomplete raster scratch data")
        }
        return data
    }

    static func compress(_ input: Data, algorithm: compression_algorithm, capacity: Int? = nil) -> Data? {
        let capacity = capacity ?? input.count - 1
        guard !input.isEmpty, capacity > 0 else { return nil }
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                // Both buffers are nonempty.
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, algorithm)
            }
        }
        guard written > 0 else { return nil }
        output.count = written
        return output
    }

    static func inflate(_ input: Data, length: Int, algorithm: compression_algorithm) throws -> Data {
        guard !input.isEmpty, length >= 0, length <= maximumRasterBytes else {
            throw IOError.corrupt("invalid compressed block length")
        }
        // One extra byte distinguishes a valid stream from a truncated larger result.
        var output = Data(count: length + 1)
        let written = output.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, algorithm)
            }
        }
        guard written == length, written > 0 else { throw IOError.corrupt("invalid compressed pixels") }
        output.count = written
        return output
    }
}
