import ChromaCore
import ChromaTools
import SwiftUI

struct ArtboardControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let document = session.snapshot
        let layer = ArtboardTools.active(in: document)
        let board = layer?.artboard
        let size = board?.rect.size ?? session.options.artboard.size
        let background = board?.background ?? session.options.artboard.background
        let revision = session.historyRevision
        Group {
            OptionMenu(label: "Size", selection: session.artboardPreset(of: size, on: layer?.id),
                       options: ArtboardPreset.allCases, title: \.rawValue, help: ArtboardHelp.size, width: 160)
            Group {
                IntScrubField(label: "W", value: Binding(get: { size.width }, set: {
                    setSize(IntSize(width: $0, height: size.height), on: layer?.id, since: revision)
                }), range: 1...max(1, document.size.width), unit: "px", help: "Artboard width", commitsOnDragEnd: true)
                IntScrubField(label: "H", value: Binding(get: { size.height }, set: {
                    setSize(IntSize(width: size.width, height: $0), on: layer?.id, since: revision)
                }), range: 1...max(1, document.size.height), unit: "px", help: "Artboard height", commitsOnDragEnd: true)
            }
            .id(layer?.id)
            OptionMenu(label: "Orientation", showsLabel: false, selection: session.artboardOrientation(of: size, on: layer?.id),
                       options: ArtboardOrientation.allCases, title: \.rawValue, help: ArtboardHelp.orientation, width: 110)
        }
        .disabled(because: layer.flatMap(EditorSession.artboardLockReason))
        OptionDivider()
        ArtboardBackgroundEditor(board: layer?.id, background: background,
                                 chipSize: CGSize(width: OptionMetrics.height - 4, height: OptionMetrics.height - 4)) { well, fill in
            well
            OptionMenu(label: "Background", showsLabel: false, selection: fill, options: ArtboardFill.allCases, title: \.rawValue,
                       help: ArtboardHelp.background, width: 110)
        }
        .id(layer?.id)
        OptionDivider()
        Button("Add New Artboard") {
            let fill = layer == nil ? ArtboardTools.backgroundFromInterface(background, in: session.document) : background
            session.addArtboard(size: size, background: fill)
        }
            .buttonStyle(OptionButtonStyle())
            .help("Add a board at the current size")
    }

    /// A number can arrive after another layer became active. It is still for the board it was typed for, unless the
    /// change came from undo or another step.
    private func setSize(_ size: IntSize, on id: LayerID?, since revision: Int) {
        guard id == ArtboardTools.active(in: session.document)?.id || session.historyRevision == revision else { return }
        session.setArtboardSize(size, on: id)
    }
}
