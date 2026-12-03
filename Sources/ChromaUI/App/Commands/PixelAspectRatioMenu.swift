import ChromaCore
import SwiftUI

/// The View menu hosts this alongside the other canvas display options.
struct PixelAspectRatioMenu: View {
    let session: EditorSession?

    var body: some View {
        let current = session?.menuFacts.pixelAspectRatio ?? .square
        Menu("Pixel Aspect Ratio") {
            let presets = PixelAspectRatio.presets
            let choices = presets.contains(current) ? presets : presets + [current]
            ForEach(choices) { choice in
                Button { session?.setPixelAspectRatio(choice) } label: {
                    if choice == current { Label(choice.name, systemImage: "checkmark") }
                    else { Text(choice.name) }
                }
            }
        }
        .disabled(session == nil)
    }
}
