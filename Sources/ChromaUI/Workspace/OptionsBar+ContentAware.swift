// Options-bar controls for Remove, Patch and Content-Aware Move.
import ChromaCore
import ChromaTools
import SwiftUI

struct ContentAwareFamilyControls: View {
    let tool: ToolID
    @Environment(EditorSession.self) private var session

    var body: some View {
        switch tool {
        case .remove:
            ScrubField(label: "Size", value: bind(\.removeDiameter), range: 1...5000, unit: " px",
                       help: "Width of the area marked for removal")
            OptionToggle(title: "Remove After Each Stroke", isOn: bind(\.removeAfterEachStroke),
                         help: "Fill on release. Turn off to mark several areas and apply them together.")
            sampleAllLayers(\.removeSampleAllLayers)
            if !session.options.contentAware.removeAfterEachStroke {
                Button("Apply") { session.activeTool.commitPending(session) }
                    .help("Fill the marked areas (Return)")
            }
        case .patch:
            OptionMenu(label: "Patch", selection: bind(\.patchMode), options: ContentAwareOptions.PatchMode.allCases,
                       title: \.rawValue, help: "Choose a translated patch or synthesize from the donor region", width: 118)
            OptionMenu(label: "Direction", selection: bind(\.patchDirection),
                       options: ContentAwareOptions.PatchDirection.allCases, title: \.rawValue,
                       help: "Drag to the source of the texture or to its destination", width: 105)
            if session.options.contentAware.patchMode == .contentAware { adaptation }
            OptionToggle(title: "Transparent", isOn: bind(\.patchTransparent),
                         help: "Blend the donor over the target, retaining the target under transparent pixels")
            sampleAllLayers(\.patchSampleAllLayers)
        case .contentAwareMove:
            OptionMenu(label: "Mode", selection: bind(\.moveMode), options: ContentAwareOptions.MoveMode.allCases,
                       title: \.rawValue, help: "Move fills the original area. Extend leaves a copy there.", width: 90)
            adaptation
            sampleAllLayers(\.moveSampleAllLayers)
            OptionToggle(title: "Transform On Drop", isOn: bind(\.transformOnDrop),
                         help: "Move, resize, or rotate the drop before applying (Return)")
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var adaptation: some View {
        ScrubField(label: "Structure", value: bind(\.structure), range: 1...7,
                   help: "How strongly to preserve nearby texture structure")
        ScrubField(label: "Color", value: bind(\.color), range: 0...10,
                   help: "How strongly to adapt source color to the surrounding image")
    }

    private func sampleAllLayers(_ kp: WritableKeyPath<ContentAwareOptions, Bool>) -> some View {
        OptionToggle(title: "Sample All Layers", isOn: bind(kp),
                     help: "Sample the visible composite and write to the active layer")
    }

    private func bind<T>(_ kp: WritableKeyPath<ContentAwareOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options.contentAware[keyPath: kp] },
                       set: { session.options.contentAware[keyPath: kp] = $0 })
    }
}
