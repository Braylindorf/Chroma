import ChromaCore
import ChromaTools
import SwiftUI

/// The gear menu: Show layer bounds on hover, Expand layer group on click, Show hover bounds from Layers.
/// App-wide settings (`MovePreferences`), shown as checkboxes in a popover.
struct MoveSettingsMenu: View {
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Image(systemName: "gearshape").font(.system(size: 13))
        }
        .buttonStyle(ChromaIconButtonStyle(isSelected: isPresented, size: OptionMetrics.height))
        .help("Move tool settings")
        .accessibilityLabel("Move Tool Settings")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            MoveSettingsList(preferences: MovePreferences.shared)
        }
    }
}

private struct MoveSettingsList: View {
    @Bindable var preferences: MovePreferences

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            OptionToggle(title: "Show layer bounds on hover", isOn: $preferences.showsHoverBounds,
                         help: "With Auto-Select on, outline the layer or group a click would select")
            OptionToggle(title: "Expand layer group on click", isOn: $preferences.expandsGroupsOnClick,
                         help: "When Auto-Select picks a layer inside collapsed groups, expand them in the Layers panel")
            OptionToggle(title: "Show hover bounds from Layers", isOn: $preferences.showsLayersPanelHoverBounds,
                         help: "Outline a layer on the canvas while the pointer is over its row in the Layers panel")
        }
        .padding(Theme.space3)
    }
}
