import Foundation
import Observation

/// The app-wide visibility choices in View ▸ Show.
@Observable
final class CanvasMarkPreferences {
    static let shared = CanvasMarkPreferences()

    var showsSlices: Bool { didSet { defaults.set(showsSlices, forKey: "chroma.showSlices") } }
    var showsColorSamplers: Bool { didSet { defaults.set(showsColorSamplers, forKey: "chroma.showColorSamplers") } }
    var showsArtboardOutlines: Bool { didSet { defaults.set(showsArtboardOutlines, forKey: "chroma.showArtboardOutlines") } }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsSlices = defaults.object(forKey: "chroma.showSlices") as? Bool ?? true
        showsColorSamplers = defaults.object(forKey: "chroma.showColorSamplers") as? Bool ?? true
        showsArtboardOutlines = defaults.object(forKey: "chroma.showArtboardOutlines") as? Bool ?? true
    }
}
