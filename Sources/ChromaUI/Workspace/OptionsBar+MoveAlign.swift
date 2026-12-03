import ChromaTools
import SwiftUI

/// Align and distribute buttons for the selected layers, and the ⋯ menu with every option and Align To.
struct MoveAlignControls: View {
    @Environment(EditorSession.self) private var session
    @State private var showsOptions = false

    var body: some View {
        HStack(spacing: Theme.space1) {
            buttons([.align(.left), .align(.horizontalCenter), .align(.right)])
            button(.spacing(.vertical), title: "Distribute Vertically")
            buttons([.align(.top), .align(.verticalCenter), .align(.bottom)])
            button(.spacing(.horizontal), title: "Distribute Horizontally")
            Button { showsOptions.toggle() } label: {
                Image(systemName: "ellipsis").font(Theme.textLabel)
            }
            .buttonStyle(ChromaIconButtonStyle(isSelected: showsOptions, size: OptionMetrics.height))
            .help("More alignment and distribution options")
            .accessibilityLabel("More alignment and distribution options")
            .chromaPopover(isPresented: $showsOptions) { options }
        }
    }

    private var options: some View {
        let session = session
        return VStack(alignment: .leading, spacing: Theme.space2) {
            PanelSection(title: "Align") {
                HStack(spacing: Theme.space1) {
                    buttons(LayerAlignment.Anchor.allCases.map(LayerAlignment.Operation.align))
                }
            }
            PanelSection(title: "Distribute") {
                HStack(spacing: Theme.space1) {
                    buttons([.distribute(.top), .distribute(.verticalCenter), .distribute(.bottom),
                             .distribute(.left), .distribute(.horizontalCenter), .distribute(.right)])
                }
            }
            PanelSection(title: "Distribute Spacing") {
                HStack(spacing: Theme.space1) { buttons([.spacing(.vertical), .spacing(.horizontal)]) }
            }
            Divider()
            OptionMenu(label: "Align To:", selection: Binding(
                get: { session.options.selection.alignTo },
                set: { session.options.selection.alignTo = $0 }
            ), options: AlignReference.allCases, title: { $0 == .selection ? "Selection" : "Canvas" },
               help: "Set the reference for alignment and distribution")
        }
        .padding(Theme.space3)
    }

    private func buttons(_ operations: [LayerAlignment.Operation]) -> some View {
        ForEach(operations, id: \.self) { operation in
            button(operation, title: operation.title)
        }
    }

    private func button(_ operation: LayerAlignment.Operation, title: String) -> some View {
        let reason = session.layerAlignmentReason(operation)
        return Button { session.alignLayers(operation) } label: {
            Image(systemName: operation.symbol).font(Theme.textLabel)
        }
        .buttonStyle(ChromaIconButtonStyle(size: OptionMetrics.height))
        .accessibilityLabel(title)
        .disabled(because: reason)
        .help(reason ?? title)
    }
}

private extension LayerAlignment.Operation {
    var symbol: String {
        switch self {
        case .align(let anchor): "align." + anchor.symbolSuffix
        case .distribute(let anchor): "distribute." + anchor.symbolSuffix
        case .spacing(.horizontal): "distribute.horizontal"
        case .spacing(.vertical): "distribute.vertical"
        }
    }
}

private extension LayerAlignment.Anchor {
    var symbolSuffix: String {
        switch self {
        case .left: "horizontal.left"
        case .horizontalCenter: "horizontal.center"
        case .right: "horizontal.right"
        case .top: "vertical.top"
        case .verticalCenter: "vertical.center"
        case .bottom: "vertical.bottom"
        }
    }
}
