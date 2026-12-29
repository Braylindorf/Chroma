// Blend mode menu in groups (separators between sections).
import ChromaCore
import SwiftUI

struct BlendModePicker: View {
    @Binding var mode: LayerBlendMode
    /// Groups add Pass Through at the top.
    var includesPassThrough = false
    var label = "Blend mode"
    @Environment(\.disabledReason) private var disabledReason

    var body: some View {
        Picker(label, selection: $mode) {
            if includesPassThrough {
                Text(LayerBlendMode.passThrough.displayName).tag(LayerBlendMode.passThrough)
                Divider()
            }
            ForEach(Array(LayerBlendMode.menuSections.enumerated()), id: \.offset) { i, section in
                if i > 0 { Divider() }
                ForEach(section) { m in Text(m.displayName).tag(m) }
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .help(disabledReason ?? label)
    }
}
