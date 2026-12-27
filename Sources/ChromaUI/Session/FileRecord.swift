import CryptoKit
import Darwin
import Foundation

/// The file a window last read or wrote, so Save can tell whether it is still the same one with the same contents.
/// A new date, change time or file number is only a reason to compare the contents, because tags, permissions, sync
/// tools and backups change those too.
nonisolated struct FileRecord: Sendable {
    /// Where it was. Nil on a volume that can't be identified.
    private(set) var place: SaveDestination?
    private let volume: fsid_t
    private let file: ino_t
    private let links: nlink_t
    /// Negative when there was no regular file to describe.
    private let size: off_t
    var exists: Bool { size >= 0 }
    private let modified: timespec
    /// When anything about the file changed last. A tool that restores the date of a file it edited can't set this one.
    private let changed: timespec
    /// Whether the volume keeps a file's number while it is open here. FAT disks don't, and some servers don't either.
    private let hasStableIdentity: Bool
    private let isLocal: Bool
    /// The digest of the contents, for the records that `rememberingContents` made. It gives nil when the file changed
    /// before it was read to the end.
    private(set) var contents: Task<SHA256Digest?, Never>?

    init(_ url: URL) {
        self.init(url, hasStableIdentity: nil)
    }

    /// `hasStableIdentity` and `isLocal` stand in for what the volume reports.
    init(_ url: URL, hasStableIdentity: Bool?, isLocal: Bool? = nil) {
        place = SaveDestination(url)
        var info = stat(), system = statfs()
        let isFile = lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        // The folder tells about the volume even when there is no file yet.
        let folder = url.deletingLastPathComponent()
        let isIdentified = statfs(folder.path, &system) == 0
        let support = try? folder.resourceValues(forKeys: [.volumeSupportsPersistentIDsKey, .volumeIsLocalKey])
        volume = system.f_fsid
        file = info.st_ino
        links = info.st_nlink
        size = isFile ? info.st_size : -1
        modified = info.st_mtimespec
        changed = info.st_ctimespec
        self.isLocal = isLocal ?? (support?.volumeIsLocal == true)
        self.hasStableIdentity = isIdentified && (hasStableIdentity ?? (support?.volumeSupportsPersistentIDs == true && self.isLocal))
    }

    /// The record of a file that was just written where `other` was.
    init(_ info: stat, like other: FileRecord) {
        place = other.place
        volume = other.volume
        hasStableIdentity = other.hasStableIdentity
        isLocal = other.isLocal
        file = info.st_ino
        links = info.st_nlink
        size = info.st_size
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    /// Whether exactly this file, or nothing if there was none, is at `url`.
    func isStill(at url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT && size < 0 }
        return size >= 0 && matches(info)
    }

    /// The record of these contents under `other`'s number and date.
    func updated(to other: FileRecord) -> FileRecord {
        var record = other
        record.contents = contents
        return record
    }

    /// Whether `other` is this file under any name. Another hard link is a file of its own, because a save replaces
    /// only one of them.
    func isSameFile(as other: FileRecord) -> Bool {
        size >= 0 && other.size >= 0 && hasStableIdentity && other.hasStableIdentity && links == 1 && other.links == 1
            && file == other.file && volume.val == other.volume.val
    }

    /// The record of the same file after it was moved to `place`.
    func moved(to place: SaveDestination?) -> FileRecord {
        var record = self
        record.place = place
        return record
    }

    /// Whether size, dates and number are the recorded ones, which settles that nothing changed.
    private func matches(_ info: stat) -> Bool {
        looksAlike(info) && info.st_ino == file
            && (!hasStableIdentity || info.st_ctimespec.tv_sec == changed.tv_sec && info.st_ctimespec.tv_nsec == changed.tv_nsec)
    }

    /// The same without the change time, which a tag sets too, and without the numbers that FAT disks give out anew when
    /// a file is renamed into place.
    private func looksAlike(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_size == size && (!hasStableIdentity || info.st_ino == file)
            && info.st_mtimespec.tv_sec == modified.tv_sec && info.st_mtimespec.tv_nsec == modified.tv_nsec
    }

    /// The same record, which also reads the contents in the background to compare them later. It is for the file that
    /// a window saves to: reading a large one again takes a moment, and too long from a server.
    func rememberingContents(at url: URL) -> FileRecord {
        guard isLocal, size >= 0, contents == nil else { return self }
        var record = self
        record.contents = Task.detached(priority: .utility) { digest(at: url) }
        return record
    }

    private func digest(at url: URL) -> SHA256Digest? {
        guard let input = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? input.close() }
        func isRecorded() -> Bool {
            var info = stat()
            return fstat(input.fileDescriptor, &info) == 0 && looksAlike(info)
        }
        guard isRecorded() else { return nil }
        var hash = SHA256()
        do {
            while try !Task.isCancelled && autoreleasepool(invoking: {
                guard let part = try input.read(upToCount: 1 << 22), !part.isEmpty else { return false }
                hash.update(data: part)
                return true
            }) {}
        } catch { return nil }
        return !Task.isCancelled && isRecorded() ? hash.finalize() : nil
    }

    enum Difference { case missing, changed }

    /// How the file at `url` differs from this record, or nil when it may be replaced. With `isApproval` this is what the
    /// person agreed to replace in a panel, which covers exactly that file.
    @concurrent func difference(at url: URL, isApproval: Bool = false) async -> Difference? {
        var info = stat()
        if lstat(url.path, &info) != 0 { return exists ? .missing : nil }
        // The writer refuses a link and a folder that points elsewhere, and says why.
        let folder = url.deletingLastPathComponent()
        guard info.st_mode & S_IFMT == S_IFREG, folder.resolvingSymlinksInPath().path == folder.standardizedFileURL.path else { return nil }
        guard info.st_size == size else { return .changed }
        if matches(info) { return nil }
        let found = FileRecord(url, hasStableIdentity: hasStableIdentity)
        guard let known = await contents?.value else {
            // Without contents to compare, a new change time alone most likely comes from a tag, and a new number on a
            // server from how it makes them up.
            return !isApproval && (hasStableIdentity || !isLocal) && looksAlike(info) ? nil : .changed
        }
        return known == found.digest(at: url) ? nil : .changed
    }

    /// Where the file is now, when it was only moved or renamed from `url`. Nil when anything makes that uncertain:
    /// something else has the old name, a second hard link, another file type, or the Trash. `evenIfReplaced` follows it
    /// although something else has the old name, for a window that isn't saving there itself.
    func moved(from url: URL, evenIfReplaced: Bool = false) -> URL? {
        guard hasStableIdentity, size >= 0, links == 1 else { return nil }
        var info = stat()
        let isVacant = lstat(url.path, &info) != 0
        // The old name also finds the file when only its case changed.
        let isReplaced = !isVacant && info.st_ino != file
        guard isVacant ? errno == ENOENT : !isReplaced || evenIfReplaced else { return nil }
        var path = [CChar](repeating: 0, count: Int(PATH_MAX)), volume = volume
        guard fsgetpath(&path, path.count, &volume, UInt64(file)) > 0 else { return nil }
        let name = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        let found = DocumentFile(URL(filePath: name, directoryHint: .notDirectory))
        guard isSameFile(as: found.record), found.url.pathExtension.lowercased() == url.pathExtension.lowercased() else { return nil }
        guard isVacant || isReplaced || found.url.path != url.path && found.url.path.lowercased() == url.path.lowercased() else { return nil }
        var trash = FileManager.URLRelationship.other
        try? FileManager.default.getRelationship(&trash, of: .trashDirectory, in: [], toItemAt: found.url)
        return trash == .contains ? nil : found.url
    }
}
