// The Color panel's mode and the recent colors. App-wide.
import ChromaCore
import Foundation
import Observation

@Observable
@MainActor
final class ColorPanelPreferences {
    /// Permanent keys (docs/development.md, rule 8).
    enum Key {
        static let mode = "chroma.colorPanel.mode"
        static let recentColors = "chroma.recentColors.v1"
    }
    static let recentLimit = 16

    var mode: ColorPanelMode {
        didSet { if mode != oldValue { defaults?.set(mode.rawValue, forKey: Key.mode) } }
    }
    /// Colors that were painted, filled, stroked or typed with, newest first, as sRGB like the shared swatches.
    private(set) var recents: [RGBA]

    @ObservationIgnored private let defaults: UserDefaults?

    /// Nil keeps everything in memory.
    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        mode = defaults?.string(forKey: Key.mode).flatMap(ColorPanelMode.init) ?? .square
        let stored = defaults?.data(forKey: Key.recentColors).flatMap { try? JSONDecoder().decode([RGBA].self, from: $0) } ?? []
        recents = stored.reversed().reduce(into: []) { $0 = Self.adding($1, to: $0) }
    }

    /// Puts a used color first. A color with the same hex is the same entry.
    func use(_ color: RGBA) {
        let updated = Self.adding(color, to: recents)
        guard updated.map(\.hex) != recents.map(\.hex) else { return }
        recents = updated
        if let data = try? JSONEncoder().encode(recents) { defaults?.set(data, forKey: Key.recentColors) }
    }

    private static func adding(_ color: RGBA, to list: [RGBA]) -> [RGBA] {
        guard color.r.isFinite, color.g.isFinite, color.b.isFinite else { return list }
        let opaque = RGBA(r: clamp(color.r, 0, 1), g: clamp(color.g, 0, 1), b: clamp(color.b, 0, 1)), hex = opaque.hex
        return Array(([opaque] + list.filter { $0.hex != hex }).prefix(recentLimit))
    }
}
