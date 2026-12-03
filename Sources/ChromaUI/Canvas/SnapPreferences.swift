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
    public var snapSettings: SnapSettings {
        var settings = snapPreferences.settings
        settings.showsSmartGuides = settings.showsSmartGuides && showExtras
        return settings
    }
    public var guidesVisible: Bool { showExtras && showGuides }
    var gridVisible: Bool { showExtras && showGrid }

    public var snapGridSpacing: CGSize {
        guard gridVisible else { return .zero }
        let grid = canvasPreferences.grid
        let spacing = GridGeometry.spacing(grid, resolution: document.resolution, documentSize: document.size)
        let x = GridGeometry.lineLayout(spacing: spacing.x, subdivisions: grid.subdivisions,
                                        scale: viewport.zoom * viewport.pixelAspect)?.step
        let y = GridGeometry.lineLayout(spacing: spacing.y, subdivisions: grid.subdivisions,
                                        scale: viewport.zoom)?.step
        return CGSize(width: x ?? 0, height: y ?? 0)
    }
}

extension EditorSession {
    func snappedGuidePosition(_ orientation: Guide.Orientation, at doc: CGPoint, modifiers: NSEvent.ModifierFlags) -> Double {
        var drag = GuideDragSnapper()
        return drag.position(orientation, at: doc, modifiers: modifiers, in: self)
    }
}

/// Reuses the layer and document targets while a guide is moved. Live changes to that guide's position
/// leave the other targets valid.
struct GuideDragSnapper {
    private var cached: (revision: Int, settings: SnapSettings, spacing: CGSize, snapper: Snapper)?

    /// Where a guide being dragged lands: on the nearest layer edge, layer center, canvas edge/center
    /// or visible gridline within the snap distance, else the whole pixel under the pointer.
    /// Holding ⌃ (or ⌘) places it freely.
    mutating func position(_ orientation: Guide.Orientation, at doc: CGPoint, modifiers: NSEvent.ModifierFlags,
                           in session: EditorSession) -> Double {
        let raw = orientation == .horizontal ? doc.y : doc.x
        let free = raw.rounded()
        var settings = session.snapSettings
        settings.toGuides = false
        settings.showsSmartGuides = false
        guard settings.isEnabled, !CanvasNSView.modifiers(modifiers).disablesSnapping else { return free }
        let spacing = settings.toGrid ? session.snapGridSpacing : .zero
        if spacing == .zero { settings.toGrid = false }
        guard settings.isActive else { return free }
        let revision = session.structureRevision
        if cached?.revision != revision || cached?.settings != settings || cached?.spacing != spacing {
            let snapper = Snapper(document: session.document, settings: settings, excluding: [], guidesVisible: false,
                                  gridSpacing: spacing)
            cached = (revision, settings, spacing, snapper)
        }
        return cached?.snapper.coordinate(raw, for: orientation, zoom: session.viewport.zoom) ?? free
    }
}
