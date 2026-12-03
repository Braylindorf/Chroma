// App-wide snapping settings (View ▸ Snap, Snap To, Show ▸ Smart Guides).
import ChromaCore
import ChromaTools
import Foundation
import Observation
import AppKit

/// Snapping settings shared by every window. Persisted in user defaults.
@Observable
@MainActor
public final class SnapPreferences {
    public static let shared = SnapPreferences()
    private static let key = "chroma.snapSettings"

    public var settings: SnapSettings {
        didSet {
            guard settings != oldValue, let data = try? JSONEncoder().encode(settings) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(SnapSettings.self, from: $0) } ?? SnapSettings()
    }
}

/// Tools snap through the session: the app-wide settings, and the window's View ▸ Guides state.
extension EditorSession: SnapContext {
    public var snapSettings: SnapSettings { SnapPreferences.shared.settings }
    public var guidesVisible: Bool { showGuides }
}

extension EditorSession {
    /// Where a guide being dragged lands: on the nearest layer edge, layer center or canvas edge/center
    /// within the snap distance (never on another guide), else the whole pixel under the pointer.
    /// Holding ⌃ (or ⌘) places it freely.
    func snappedGuidePosition(_ orientation: Guide.Orientation, at doc: CGPoint, modifiers: NSEvent.ModifierFlags) -> Double {
        let free = (orientation == .horizontal ? doc.y : doc.x).rounded()
        var settings = snapSettings
        settings.toGuides = false
        settings.showsSmartGuides = false
        guard settings.isEnabled, settings.isActive, !CanvasNSView.modifiers(modifiers).disablesSnapping else { return free }
        let snapper = Snapper(document: document, settings: settings, excluding: [], guidesVisible: false)
        let p = snapper.snap(doc, zoom: viewport.zoom, x: orientation == .vertical, y: orientation == .horizontal)
        let snapped = orientation == .horizontal ? p.y : p.x
        let raw = orientation == .horizontal ? doc.y : doc.x
        return snapped != raw ? snapped : free
    }
}
