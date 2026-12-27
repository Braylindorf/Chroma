import Darwin
import Foundation

/// The file a window last read or wrote, so Save can tell whether it is still the same one with the same contents.
/// Tags, permissions and other metadata don't count: they leave the size and the modification date alone.
nonisolated struct FileRecord: Sendable {
    /// Where it was. Nil on a volume that can't be identified.
    let place: SaveDestination?
    private let volume: fsid_t
    private let file: ino_t
    private let links: nlink_t
    /// Negative when there was no regular file to describe.
    private let size: off_t
    private let modified: timespec
    /// Whether the volume keeps a file's number while it is open here. FAT disks don't, and some servers don't either.
    private let hasStableIdentity: Bool

    init(_ url: URL) {
        self.init(url, hasStableIdentity: nil)
    }

    /// `hasStableIdentity` stands in for what the volume reports.
    init(_ url: URL, hasStableIdentity: Bool?) {
        place = SaveDestination(url)
        var info = stat(), system = statfs()
        let isFile = lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        let isIdentified = statfs(url.path, &system) == 0
        let support = try? url.resourceValues(forKeys: [.volumeSupportsPersistentIDsKey, .volumeIsLocalKey])
        volume = system.f_fsid
        file = info.st_ino
        links = info.st_nlink
        size = isFile ? info.st_size : -1
        modified = info.st_mtimespec
        self.hasStableIdentity = isIdentified
            && (hasStableIdentity ?? (support?.volumeSupportsPersistentIDs == true && support?.volumeIsLocal == true))
    }

    /// Whether `other` is this file under any name. Another hard link is a file of its own, because a save replaces
    /// only one of them.
    func isSameFile(as other: FileRecord) -> Bool {
        size >= 0 && other.size >= 0 && hasStableIdentity && other.hasStableIdentity && links == 1 && other.links == 1
            && file == other.file && volume.val == other.volume.val
    }

    enum Difference { case missing, changed }

    /// How the file at `url` differs from this record, or nil when Save may replace it.
    func difference(at url: URL) -> Difference? {
        var info = stat()
        if lstat(url.path, &info) != 0 { return .missing }
        // The writer refuses a link and a folder that points elsewhere, and says why.
        let folder = url.deletingLastPathComponent()
        guard info.st_mode & S_IFMT == S_IFREG, folder.resolvingSymlinksInPath().path == folder.standardizedFileURL.path else { return nil }
        guard info.st_size == size else { return .changed }
        if hasStableIdentity {
            let isUntouched = info.st_ino == file && info.st_mtimespec.tv_sec == modified.tv_sec
                && info.st_mtimespec.tv_nsec == modified.tv_nsec
            return isUntouched ? nil : .changed
        }
        // Such a volume can renumber the file and round its date, to two seconds on FAT.
        return abs(info.st_mtimespec.tv_sec - modified.tv_sec) <= 2 ? nil : .changed
    }

    /// Where the file is now, when it was only moved or renamed from `url`. Nil when anything makes that uncertain:
    /// something else has the old name, a second hard link, another file type, or the Trash.
    func moved(from url: URL) -> URL? {
        guard hasStableIdentity, size >= 0, links == 1 else { return nil }
        var info = stat()
        let isVacant = lstat(url.path, &info) != 0
        // The old name also finds the file when only its case changed.
        guard isVacant ? errno == ENOENT : info.st_ino == file else { return nil }
        var path = [CChar](repeating: 0, count: Int(PATH_MAX)), volume = volume
        guard fsgetpath(&path, path.count, &volume, UInt64(file)) > 0 else { return nil }
        let name = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        let found = DocumentFile(URL(filePath: name, directoryHint: .notDirectory))
        guard isSameFile(as: found.record), found.url.pathExtension.lowercased() == url.pathExtension.lowercased() else { return nil }
        guard isVacant || found.url.path != url.path && found.url.path.lowercased() == url.path.lowercased() else { return nil }
        var trash = FileManager.URLRelationship.other
        try? FileManager.default.getRelationship(&trash, of: .trashDirectory, in: [], toItemAt: found.url)
        return trash == .contains ? nil : found.url
    }
}
