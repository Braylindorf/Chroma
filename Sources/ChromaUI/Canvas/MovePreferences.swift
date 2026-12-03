// The Move tool's gear-menu settings: hover outlines and group expansion. App-wide.
import ChromaTools
import Foundation
import Observation

/// Move tool hover and click settings shared by every window, persisted in user defaults.
@Observable
@MainActor
public final class MovePreferences {
    /// The app's settings. Tests swap in an instance backed by `TestDefaults` and restore it afterwards.
    public internal(set) static var shared = MovePreferences()

    static let showsHoverBoundsKey = "chroma.move.showLayerBoundsOnHover"
    static let expandsGroupsKey = "chroma.move.expandLayerGroupOnClick"
    static let showsLayersPanelBoundsKey = "chroma.move.showHoverBoundsFromLayers"

    /// Show Layer Bounds on Hover: with Auto-Select on, the canvas outlines what a Move click would select.
    public var showsHoverBounds: Bool {
        didSet { if showsHoverBounds != oldValue { defaults.set(showsHoverBounds, forKey: Self.showsHoverBoundsKey) } }
    }
    /// Expand Layer Group on Click: an Auto-Select click expands the collapsed groups holding its target.
    public var expandsGroupsOnClick: Bool {
        didSet { if expandsGroupsOnClick != oldValue { defaults.set(expandsGroupsOnClick, forKey: Self.expandsGroupsKey) } }
    }
    /// Show Hover Bounds from Layers: hovering a Layers-panel row outlines that layer on the canvas, with any tool.
    public var showsLayersPanelHoverBounds: Bool {
        didSet {
            if showsLayersPanelHoverBounds != oldValue {
                defaults.set(showsLayersPanelHoverBounds, forKey: Self.showsLayersPanelBoundsKey)
            }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// The defaults: both hover outlines on, group expansion off.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsHoverBounds = defaults.object(forKey: Self.showsHoverBoundsKey) as? Bool ?? true
        expandsGroupsOnClick = defaults.object(forKey: Self.expandsGroupsKey) as? Bool ?? false
        showsLayersPanelHoverBounds = defaults.object(forKey: Self.showsLayersPanelBoundsKey) as? Bool ?? true
    }
}

/// The Move tool reads Expand Layer Group on Click through the session.
extension EditorSession: MoveTargetingContext {
    public var expandsGroupsOnAutoSelect: Bool { MovePreferences.shared.expandsGroupsOnClick }
}
