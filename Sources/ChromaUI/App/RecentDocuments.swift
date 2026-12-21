// File ▸ Open Recent and the start window's list. Mirrors into NSDocumentController so the Dock menu shows the
// same files.
import AppKit
import Observation
import QuickLookThumbnailing

@Observable
@MainActor
public final class RecentDocuments {
    public static let shared = RecentDocuments()
    public private(set) var urls: [URL]
    private static let key = "chroma.recentDocuments"
    private static let limit = 12
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let paths = defaults.stringArray(forKey: Self.key) ?? []
        urls = paths.map { URL(fileURLWithPath: $0) }
    }

    public func add(_ url: URL) {
        urls.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        urls.insert(url, at: 0)
        if urls.count > Self.limit { urls.removeLast(urls.count - Self.limit) }
        save()
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    public func removeIfMissing(_ url: URL) {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        urls.removeAll { $0 == url }
        save()
    }

    /// Start window ▸ Remove from Recents. The file itself is untouched.
    public func remove(_ url: URL) {
        urls.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        save()
        // NSDocumentController can't drop a single URL; rebuild its list from ours (oldest first).
        let controller = NSDocumentController.shared
        controller.clearRecentDocuments(nil)
        for u in urls.reversed() { controller.noteNewRecentDocumentURL(u) }
    }

    public func clear() {
        urls.removeAll()
        save()
        NSDocumentController.shared.clearRecentDocuments(nil)
    }

    /// Undo for `clear()`: puts `cleared` back after anything opened since, newest first.
    public func restore(_ cleared: [URL]) {
        var merged = urls
        for u in cleared where !merged.contains(where: { $0.standardizedFileURL == u.standardizedFileURL }) {
            merged.append(u)
        }
        urls = Array(merged.prefix(Self.limit))
        save()
        let controller = NSDocumentController.shared
        controller.clearRecentDocuments(nil)
        for u in urls.reversed() { controller.noteNewRecentDocumentURL(u) }
    }

    private func save() { defaults.set(urls.map(\.path), forKey: Self.key) }

    /// A Quick Look thumbnail for the start window (nil when the file can't be previewed).
    nonisolated static func thumbnail(for url: URL, size: CGSize, scale: CGFloat) async -> NSImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: scale, representationTypes: .thumbnail)
        do {
            let rep = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            return rep.nsImage
        } catch { return nil }
    }
}
