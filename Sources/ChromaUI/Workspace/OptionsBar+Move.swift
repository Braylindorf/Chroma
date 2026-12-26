// CONTRACT.
// The Move tool's options bar. Each part lives in its own file:
// `OptionsBar+MoveTarget.swift` (Auto-Select and its Layer/Group menu), `MoveTransformControls` below,
// `OptionsBar+MoveWarp.swift` (the bend of the open transform),
// `OptionsBar+MoveNumbers.swift` (the open transform's reference point and numbers),
// `OptionsBar+MoveAlign.swift` (align and distribute buttons and the ⋯ menu) and
// `OptionsBar+MoveSettings.swift` (the gear menu of hover and Layers-panel settings).
import ChromaCore
import ChromaTools
import SwiftUI

struct MoveControls: View {
    var body: some View {
        MoveTargetControls()
        MoveTransformControls()
        OptionDivider()
        MoveAlignControls()
        MoveSettingsMenu()
    }
}

/// Show Transform Controls, the Free Transform checkbox (on starts a transform, off applies it, like Return) and,
/// while transforming, the open box and the interpolation it resamples with.
struct MoveTransformControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let session = session
        OptionToggle(title: "Show Transform Controls", isOn: Binding(
            get: { session.inkReason(.freeTransform) == nil && session.options.selection.showTransformControls },
            set: { session.options.selection.showTransformControls = $0 }
        ), help: "Show handles around selected layers")
        .disabled(because: session.inkReason(.freeTransform))
        let transforming = session.isFreeTransforming
        FreeTransformToggle()
        if transforming {
            OpenTransformControls()
            OptionMenu(label: "Interpolation", selection: Binding(
                get: { session.options.selection.interpolation },
                set: { session.options.selection.interpolation = $0 }
            ), options: Interpolation.allCases, title: \.displayName, help: "Resampling used when the transform is applied", width: 130)
        }
    }
}

/// On while a box is open, around layers or a path. Turning it off applies the transform.
struct FreeTransformToggle: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let session = session
        let transforming = session.isFreeTransforming
        OptionToggle(title: "Free Transform", isOn: Binding(
            get: { transforming },
            set: { on in
                if on { session.beginLayerTransform() } else { _ = session.activeTool.keyDown(.return, modifiers: [], session) }
            }
        ), help: transforming ? "Apply the transform (Return); Esc cancels it" : "Scale, rotate and skew selected layers (⌘T)")
        .disabled(because: session.layerTransformReason())
    }
}

/// The open box: how its handles work, and its numbers.
struct OpenTransformControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let session = session
        OptionMenu(label: "Mode", selection: Binding(
            get: { session.freeTransformMode ?? .scale },
            set: { session.beginLayerTransform($0) }
        ), options: TransformMode.allCases, title: \.title,
                   reason: { session.layerTransformReason($0) },
                   help: session.pathTransform == nil ? "Choose how to transform selected layers" : "Choose how to transform the path")
        if session.freeTransformMode == .warp { WarpControls() }
        TransformNumberControls()
    }
}
