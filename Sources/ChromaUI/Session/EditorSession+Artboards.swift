import ChromaCore
import ChromaTools

extension EditorSession {
    func addArtboard(size: IntSize, background: Artboard.Background) {
        endPendingToolEdits()
        if let reason = ToolID.artboard.unavailableReason(mode: document.colorMode, depth: document.bitDepth) {
            showMessage(reason)
            return
        }
        perform("New Artboard") { ArtboardTools.add(in: &$0, size: size, background: background) }
    }

    func resizeArtboard(_ id: LayerID, to size: IntSize) {
        editArtboard(id, action: "Resize Artboard", changesPosition: true) { board, doc in
            board.rect = ArtboardTools.resized(board.rect, to: size, within: doc.bounds)
        }
    }

    func setArtboardBackground(_ id: LayerID, to background: Artboard.Background) {
        editArtboard(id, action: "Artboard Background", changesPosition: false) { board, doc in
            board.background = ArtboardTools.background(background, in: doc)
        }
    }

    private func editArtboard(_ id: LayerID, action: String, changesPosition: Bool,
                              _ edit: (inout Artboard, Document) -> Void) {
        endPendingToolEdits()
        if let reason = ToolID.artboard.unavailableReason(mode: document.colorMode, depth: document.bitDepth) {
            showMessage(reason)
            return
        }
        guard let layer = document.layer(id), let board = layer.artboard else { return }
        if changesPosition, layer.locks.contains(.position) {
            showMessage("The artboard position is locked.")
            return
        }
        var next = board
        edit(&next, document)
        guard next != board else { return }
        perform(action) { $0.updateLayer(id) { $0.artboard = next } }
    }
}
