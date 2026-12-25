import Foundation

/// A throwaway `UserDefaults` for tests. macOS accepts an absolute path as a suite name, so the plist lives under
/// the temporary directory instead of ~/Library/Preferences, where a uniquely named suite leaves a file behind on
/// every run. The files have a folder of their own: a save looks through the whole folder it writes to, and many tests
/// save straight into the temporary directory.
enum TestDefaults {
    static func make(_ label: String) -> UserDefaults {
        let path = folder.appendingPathComponent("chroma.\(label).\(UUID().uuidString)").path
        guard let defaults = UserDefaults(suiteName: path) else { preconditionFailure("UserDefaults(suiteName: \(path))") }
        return defaults
    }

    /// Emptied of what earlier runs left. A file from today can belong to a run still going.
    private static let folder: URL = {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("chroma-test-defaults", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cutoff = Date(timeIntervalSinceNow: -86_400)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        for file in files ?? [] where file.lastPathComponent.hasPrefix("chroma.") && file.pathExtension == "plist" {
            guard UUID(uuidString: file.deletingPathExtension().pathExtension) != nil,
                  let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
        return folder
    }()
}
