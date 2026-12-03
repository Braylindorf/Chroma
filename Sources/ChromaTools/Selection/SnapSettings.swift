// What snapping is allowed to do, and how tools read it from their context.
import ChromaCore
import CoreGraphics

/// View ▸ Snap, View ▸ Snap To ▸ …, View ▸ Show ▸ Smart Guides. App-wide.
public struct SnapSettings: Codable, Sendable, Equatable {
    /// View ▸ Snap (⇧⌘;). Off: nothing moves to a target; smart guides still mark exact alignment.
    public var isEnabled = true
    /// View ▸ Snap To ▸ Guides.
    public var toGuides = true
    /// View ▸ Snap To ▸ Layers: other visible layers' content edges and centers.
    public var toLayers = true
    /// View ▸ Snap To ▸ Document Bounds: the canvas edges and center lines.
    public var toDocumentBounds = true
    /// View ▸ Snap To ▸ Grid. The document grid must be visible.
    public var toGrid = true
    /// View ▸ Show ▸ Smart Guides: alignment lines and distance labels while dragging.
    public var showsSmartGuides = true

    /// Distance in view points within which a feature is pulled onto a target.
    public static let threshold: CGFloat = 6
    /// Everything off (contexts that don't host snapping, e.g. most unit tests).
    public static let off: SnapSettings = {
        var settings = SnapSettings(isEnabled: false, toGuides: false, toLayers: false, toDocumentBounds: false, showsSmartGuides: false)
        settings.toGrid = false
        return settings
    }()

    public init(isEnabled: Bool = true, toGuides: Bool = true, toLayers: Bool = true, toDocumentBounds: Bool = true,
                showsSmartGuides: Bool = true) {
        self.isEnabled = isEnabled; self.toGuides = toGuides; self.toLayers = toLayers
        self.toDocumentBounds = toDocumentBounds; self.showsSmartGuides = showsSmartGuides
    }

    /// Tolerant decoding: missing keys (older saved settings) keep their defaults.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SnapSettings()
        isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? d.isEnabled
        toGuides = (try? c.decodeIfPresent(Bool.self, forKey: .toGuides)) ?? d.toGuides
        toLayers = (try? c.decodeIfPresent(Bool.self, forKey: .toLayers)) ?? d.toLayers
        toDocumentBounds = (try? c.decodeIfPresent(Bool.self, forKey: .toDocumentBounds)) ?? d.toDocumentBounds
        toGrid = (try? c.decodeIfPresent(Bool.self, forKey: .toGrid)) ?? d.toGrid
        showsSmartGuides = (try? c.decodeIfPresent(Bool.self, forKey: .showsSmartGuides)) ?? d.showsSmartGuides
    }

    /// True when a drag needs targets at all (snapping or smart guides).
    public var isActive: Bool {
        ((isEnabled || showsSmartGuides) && (toGuides || toLayers || toDocumentBounds)) || (isEnabled && toGrid)
    }
}

/// Implemented by contexts that host snapping (the UI's `EditorSession`). Tools cast their context to it,
/// so `ToolContext` itself stays unchanged; contexts that don't conform never snap.
@MainActor
public protocol SnapContext: AnyObject {
    var snapSettings: SnapSettings { get }
    /// View ▸ Guides: hidden guides don't attract.
    var guidesVisible: Bool { get }
    /// Visible grid interval per axis in document pixels. Zero means no lines on that axis.
    var snapGridSpacing: CGSize { get }
}

public extension SnapContext {
    var snapGridSpacing: CGSize { .zero }
}

public extension ToolModifiers {
    /// Holding ⌃ (or ⌘, where the drag gives ⌘ no other meaning) while dragging turns snapping off.
    var disablesSnapping: Bool { contains(.control) || contains(.command) }
    /// For drags where ⌘ already means something (Free Transform handles distort with ⌘): only ⌃ turns snapping off.
    var disablesSnappingControlOnly: Bool { contains(.control) }
}

@MainActor
public extension ToolContext {
    /// Snapping as the context allows it (`.off` for contexts that don't host it).
    var snapSettings: SnapSettings { (self as? any SnapContext)?.snapSettings ?? .off }

    /// A snapper for the current document, ignoring `excluding` layers (the ones being moved).
    /// Returns nil when snapping and smart guides are both off, so tools skip the work entirely.
    func makeSnapper(excluding: Set<LayerID> = []) -> Snapper? {
        guard let context = self as? any SnapContext else { return nil }
        var settings = context.snapSettings
        let spacing = settings.toGrid && settings.isEnabled ? context.snapGridSpacing : .zero
        if spacing == .zero { settings.toGrid = false }
        settings.toGuides = settings.toGuides && context.guidesVisible
        guard settings.isActive else { return nil }
        return Snapper(document: document, settings: settings, excluding: excluding, guidesVisible: context.guidesVisible,
                       gridSpacing: spacing)
    }
}
