import Foundation

/// A throwaway `UserDefaults` for tests. macOS accepts an absolute path as a suite name, so the plist lives in
/// the temporary directory (which `bench.sh` deletes and macOS purges) instead of ~/Library/Preferences, where a
/// uniquely named suite leaves a file behind on every run.
enum TestDefaults {
    static func make(_ label: String) -> UserDefaults {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("chroma.\(label).\(UUID().uuidString)")
        guard let defaults = UserDefaults(suiteName: path) else { preconditionFailure("UserDefaults(suiteName: \(path))") }
        return defaults
    }
}
