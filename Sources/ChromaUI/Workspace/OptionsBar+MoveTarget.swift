import ChromaCore
import ChromaTools
import SwiftUI

/// Auto-Select and what it picks (Layer or Group).
struct MoveTargetControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let session = session
        OptionToggle(title: "Auto-Select", isOn: Binding(
            get: { session.options.selection.autoSelectLayer },
            set: { session.options.selection.autoSelectLayer = $0 }
        ), help: "Click selects what is under the pointer: the topmost layer, or the outermost group that holds it")
        OptionMenu(label: "Auto-Select Target", showsLabel: false, selection: Binding(
            get: { session.options.selection.autoSelectTarget },
            set: { session.options.selection.autoSelectTarget = $0 }
        ), options: AutoSelectTarget.allCases, title: Self.title,
        help: "Layer selects the topmost layer under the pointer; Group selects the outermost group that holds it",
        width: 76)
    }

    static func title(_ target: AutoSelectTarget) -> String {
        switch target {
        case .layer: "Layer"
        case .group: "Group"
        }
    }
}
