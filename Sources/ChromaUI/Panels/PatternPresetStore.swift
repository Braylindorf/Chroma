import ChromaCore
import CoreGraphics
import CryptoKit
import Foundation
import Observation

/// App-wide persisted store of tileable patterns (procedural built-ins + user-defined patterns).
@Observable
@MainActor
public final class PatternPresetStore {
    public static let shared = PatternPresetStore()

    public private(set) var patterns: [ChromaCore.Pattern] = []
    // Shared by the Patterns panel across windows for the duration of the app run.
    var fillScale = 100.0
    var fillOpacity = 100.0
    var fillMode: BlendMode = .normal

    public var selectedPatternID: UUID? {
        didSet {
            if let id = selectedPatternID {
                defaults.set(id.uuidString, forKey: Self.selectedKey)
            } else {
                defaults.removeObject(forKey: Self.selectedKey)
            }
        }
    }

    /// Currently active pattern for Edit ▸ Fill with Pattern, the Pattern Stamp, new Pattern Fill layers and the Patterns panel.
    public var selectedPattern: ChromaCore.Pattern? {
        if let id = selectedPatternID, let match = patterns.first(where: { $0.id == id }) {
            return match
        }
        return patterns.first
    }

    static let storageKey = "chroma.patternPresets.v1"
    static let selectedKey = "chroma.patternPresets.selected.v1"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var thumbnailCache: [ThumbnailKey: CGImage] = [:]

    private struct ThumbnailKey: Hashable {
        var pattern: UUID
        /// The pixels of a pattern a document holds, which are its own. Nil for a preset.
        var pixels: SHA256.Digest?
        var colors: InterfaceColors
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([ChromaCore.Pattern].self, from: data) {
            patterns = decoded
        } else {
            patterns = ChromaCore.Pattern.builtInPresets
        }
        if let raw = defaults.string(forKey: Self.selectedKey),
           let id = UUID(uuidString: raw),
           patterns.contains(where: { $0.id == id }) {
            selectedPatternID = id
        } else {
            selectedPatternID = patterns.first?.id
        }
    }

    /// Adds a newly defined pattern, selects it, and persists the store.
    public func add(_ pattern: ChromaCore.Pattern) {
        guard !pattern.isEmpty else { return }
        patterns.append(pattern)
        selectedPatternID = pattern.id
        save()
    }

    /// Renames the pattern with `id` (ignores empty/whitespace-only names).
    public func rename(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = patterns.firstIndex(where: { $0.id == id }) else { return }
        patterns[i].name = trimmed
        save()
    }

    /// Deletes the pattern with `id` and updates the selection if needed.
    public func delete(id: UUID) {
        let before = patterns.count
        patterns.removeAll { $0.id == id }
        thumbnailCache = thumbnailCache.filter { $0.key.pattern != id }
        if selectedPatternID == id {
            selectedPatternID = patterns.first?.id
        }
        if patterns.count != before { save() }
    }

    /// Appends any missing built-in procedural patterns without removing user-defined ones.
    public func restoreDefaults() {
        let existing = Set(patterns.map(\.id))
        let missing = ChromaCore.Pattern.builtInPresets.filter { !existing.contains($0.id) }
        guard !missing.isEmpty else { return }
        patterns.insert(contentsOf: missing, at: 0)
        if selectedPatternID == nil { selectedPatternID = patterns.first?.id }
        save()
    }

    public func nextDefaultName(base: String = "Pattern") -> String {
        let existing = Set(patterns.map(\.name))
        var n = 1
        while existing.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// Cached 96×96 preview image: tiles small patterns so their repeat reads clearly, or fits larger ones.
    /// Pattern samples are raw numbers with no profile, so the preview shows them through `colors`: as the active
    /// document would paint them (`stored` of its interface), or as sRGB with no document.
    public func thumbnail(for pattern: ChromaCore.Pattern) -> CGImage? { thumbnail(for: pattern, colors: .sRGB) }

    func thumbnail(for pattern: ChromaCore.Pattern, colors: InterfaceColors) -> CGImage? {
        thumbnail(for: pattern, key: ThumbnailKey(pattern: pattern.id, colors: colors))
    }

    /// The pattern of a fill layer. It has the preset's ID, with colors the document gave it.
    func thumbnail(for fill: PatternFill, colors: InterfaceColors) -> CGImage? {
        thumbnail(for: fill.pattern, key: ThumbnailKey(pattern: fill.pattern.id, pixels: fill.storage.digest, colors: colors))
    }

    private func thumbnail(for pattern: ChromaCore.Pattern, key: ThumbnailKey) -> CGImage? {
        if let cached = thumbnailCache[key] { return cached }
        guard let image = Self.preview(pattern, side: 96, colors: key.colors) else { return nil }
        if thumbnailCache.count > 256 { thumbnailCache.removeAll() }
        thumbnailCache[key] = image
        return image
    }

    /// A pattern shown through `colors`. With `tiles`, a pattern smaller than `side` repeats to fill it; otherwise
    /// the whole pattern is fitted within `side`. A space the canvas tags draws the samples directly; other
    /// profiles convert a sampling of them at the preview's size.
    static func preview(_ pattern: ChromaCore.Pattern, side: Int, tiles: Bool = true, colors: InterfaceColors) -> CGImage? {
        guard !pattern.isEmpty else { return nil }
        let tiled = tiles && (pattern.width < side || pattern.height < side)
        if let space = colors.taggedSpace {
            return tiled ? makeTiledPreview(pattern, side: side, space: space) : pattern.makeCGImage(colorSpace: space)
        }
        let size = tiled ? IntSize(width: side, height: side)
            : pattern.width <= side && pattern.height <= side ? pattern.size
            : ImageSampling.fitted(pattern.size, maxSide: side)
        let sx = Double(pattern.width) / Double(size.width), sy = Double(pattern.height) / Double(size.height)
        var samples = [RGBA]()
        samples.reserveCapacity(size.area)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let px = tiled ? x % pattern.width : min(pattern.width - 1, Int((Double(x) + 0.5) * sx))
                let py = tiled ? y % pattern.height : min(pattern.height - 1, Int((Double(y) + 0.5) * sy))
                samples.append(pattern.color(atX: px, y: py))
            }
        }
        return colors.previewImage(samples, width: size.width, height: size.height)
    }

    private static func makeTiledPreview(_ pattern: ChromaCore.Pattern, side: Int, space: CGColorSpace) -> CGImage? {
        let pw = pattern.width, ph = pattern.height
        guard pw > 0, ph > 0, pattern.rgba8.count == pw * ph * 4 else { return nil }
        var out = [UInt8](repeating: 0, count: side * side * 4)
        pattern.rgba8.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<side {
                    let sy = y % ph
                    for x in 0..<side {
                        let sx = x % pw
                        let si = (sy * pw + sx) * 4
                        let di = (y * side + x) * 4
                        dst[di] = src[si]
                        dst[di + 1] = src[si + 1]
                        dst[di + 2] = src[si + 2]
                        dst[di + 3] = src[si + 3]
                    }
                }
            }
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: side * 4, space: space, bitmapInfo: info,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private func save() {
        if let data = try? JSONEncoder().encode(patterns) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
