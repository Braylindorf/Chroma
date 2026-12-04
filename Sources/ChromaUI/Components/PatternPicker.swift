import ChromaCore
import SwiftUI

/// A menu of the saved patterns that shows the one in use.
struct PatternPicker: View {
    let store: PatternPresetStore
    /// The name and picture of the pattern in use (nil: none).
    let name: String?
    let thumbnail: CGImage?
    /// Pattern samples are raw numbers: show them as the document would paint them.
    let colors: InterfaceColors
    let help: String
    /// Why a pattern can't be chosen here (nil: it can).
    var problem: (ChromaCore.Pattern) -> String? = { _ in nil }
    let onChoose: (ChromaCore.Pattern) -> Void

    var body: some View {
        Menu {
            ForEach(store.patterns) { preset in
                if !preset.isEmpty {
                    Button { onChoose(preset) } label: {
                        Label {
                            Text(preset.name)
                        } icon: {
                            if let thumbnail = store.thumbnail(for: preset, colors: colors) {
                                Image(nsImage: NSImage(cgImage: thumbnail, size: NSSize(width: 18, height: 18)))
                            }
                        }
                    }
                    .disabledMenuItem(because: problem(preset))
                    .keepsHelpInMenuWithHelp()
                }
            }
        } label: {
            HStack(spacing: Theme.space2) {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .frame(width: 18, height: 18)
                }
                Text(name ?? "No pattern").lineLimit(1)
            }
        }
        .accessibilityLabel("Pattern")
        .accessibilityValue(name ?? "No pattern")
        .help(help)
    }
}
