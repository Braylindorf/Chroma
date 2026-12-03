import ChromaTools
import Foundation

extension EditorSession {
    func layerAlignmentReason(_ operation: LayerAlignment.Operation) -> String? {
        menuFacts.layerAlignment?.reason(for: operation, reference: options.selection.alignTo)
    }

    func alignLayers(_ operation: LayerAlignment.Operation) {
        let reference = options.selection.alignTo
        do {
            try perform(operation.title) { document in
                try LayerAlignment.apply(operation, reference: reference, to: &document)
            }
            invalidateOverlay()
        } catch {
            showMessage(error.localizedDescription)
        }
    }
}

extension LayerAlignment.Operation {
    var title: String {
        switch self {
        case .align: "Align " + menuTitle
        case .distribute, .spacing: "Distribute " + menuTitle
        }
    }

    var menuTitle: String {
        switch self {
        case .align(let anchor), .distribute(let anchor): anchor.title
        case .spacing(.horizontal): "Horizontal Spacing"
        case .spacing(.vertical): "Vertical Spacing"
        }
    }
}

private extension LayerAlignment.Anchor {
    var title: String {
        switch self {
        case .left: "Left Edges"
        case .horizontalCenter: "Horizontal Centers"
        case .right: "Right Edges"
        case .top: "Top Edges"
        case .verticalCenter: "Vertical Centers"
        case .bottom: "Bottom Edges"
        }
    }
}
