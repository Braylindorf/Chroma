// Shared pieces of the Layers panel's fx badge, "Effects" rows and style drags (the views themselves are AppKit
// now: `LayersListCells.swift`).
import AppKit
import ChromaCore
import SwiftUI

/// What is being dragged out of the Layers panel when it isn't a layer: a layer's whole style (fx badge
/// or "Effects" row) or one effect.
struct StyleDragItem: Equatable {
    var source: LayerID
    /// nil = the whole style.
    var effect: LayerEffectKind?
}

/// Page the dialog opens on from the fx badge: the first effect that's on, else the first present.
func firstEffectPage(_ style: LayerStyle?) -> LayerStylePage {
    guard let style else { return .blending }
    if let k = LayerEffectKind.allCases.first(where: { $0.isEnabled(in: style) }) ?? LayerEffectKind.present(in: style).first {
        return .effect(k)
    }
    return .blending
}

