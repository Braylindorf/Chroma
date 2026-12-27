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
}
