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
        resizeArtboard(id, width: size.width, height: size.height)
    }

    /// Nil keeps the side it has once pending edits have ended.
    func resizeArtboard(_ id: LayerID, width: Int? = nil, height: Int? = nil) {
        editArtboard(id, action: "Resize Artboard", changesPosition: true) { board, doc in
            let size = IntSize(width: width ?? board.rect.width, height: height ?? board.rect.height)
            board.rect = ArtboardTools.resized(board.rect, to: size, within: doc.bounds)
        }
    }

    /// Puts the board's top left corner at an exact place, with everything in it, as dragging the board there does.
    func moveArtboard(_ id: LayerID, x: Int? = nil, y: Int? = nil) {
        guard let rect = editableArtboard(id, changesPosition: true)?.rect else { return }
        let allowed = ArtboardTools.positions(for: rect, in: document.bounds)
        let target = IntPoint(x: clamp(x ?? rect.x, allowed.x.lowerBound, allowed.x.upperBound),
                              y: clamp(y ?? rect.y, allowed.y.lowerBound, allowed.y.upperBound))
        guard target != rect.origin else { return }
        perform("Move Artboard") { $0.updateLayer(id) { ArtboardTools.translate(&$0, by: target - rect.origin) } }
    }

    func setArtboardBackground(_ id: LayerID, to background: Artboard.Background) {
        editArtboard(id, action: "Artboard Background", changesPosition: false) { board, doc in
            board.background = ArtboardTools.background(background, in: doc)
        }
    }

    /// Why a board can't be moved or resized (nil: it can).
    static func artboardLockReason(_ layer: Layer) -> String? {
        layer.locks.contains(.position) ? "The artboard position is locked." : nil
    }

    /// The board as pending edits leave it, or nil with a message when it can't be changed.
    private func editableArtboard(_ id: LayerID, changesPosition: Bool) -> Artboard? {
        endPendingToolEdits()
        if let reason = ToolID.artboard.unavailableReason(mode: document.colorMode, depth: document.bitDepth) {
            showMessage(reason)
            return nil
        }
        guard let layer = document.layer(id), let board = layer.artboard else { return nil }
        if changesPosition, let reason = Self.artboardLockReason(layer) {
            showMessage(reason)
            return nil
        }
        return board
    }

    private func editArtboard(_ id: LayerID, action: String, changesPosition: Bool,
                              _ edit: (inout Artboard, Document) -> Void) {
        guard let board = editableArtboard(id, changesPosition: changesPosition) else { return }
        var next = board
        edit(&next, document)
        guard next != board else { return }
        perform(action) { $0.updateLayer(id) { $0.artboard = next } }
    }
}
