import Foundation

/// Atomic replacement addresses a directory entry, including when the file is new.
nonisolated struct SaveDestination: Hashable, Sendable {
    let device: dev_t
    let directory: ino_t
    let name: String

    init?(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        var metadata = stat()
        guard stat(parent.path, &metadata) == 0,
              let sensitive = try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                .volumeSupportsCaseSensitiveNames else { return nil }
        device = metadata.st_dev
        directory = metadata.st_ino
        let filename = url.lastPathComponent
        name = sensitive ? filename : filename.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Where the server volume that `url` is on is mounted, or nil on a local disk. It goes by the resolved path and the
    /// system's list of volumes, so it never waits for a server.
    static func server(of url: URL) -> String? {
        var volumes: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&volumes, MNT_NOWAIT)
        defer { free(volumes) }
        return server(of: url.path, on: UnsafeBufferPointer(start: volumes, count: Int(max(count, 0))).map { volume in
            (withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }, volume.f_flags & UInt32(MNT_LOCAL) != 0)
        })
    }

    static func server(of path: String, on volumes: [(path: String, isLocal: Bool)]) -> String? {
        let volume = volumes.filter { $0.path == "/" || path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
        return volume?.isLocal == false ? volume?.path : nil
    }
}
