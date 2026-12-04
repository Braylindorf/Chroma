// Session hooks for the Type tool and inline text editor.
import ChromaCore
import ChromaTools
import Foundation

/// Lets the Type tool read `textEditingLayerID` through its `ToolContext` and commit or cancel the edit.
extension EditorSession: TextEditingState {
    /// Ends the open inline editor (the canvas's, or one a test created), then clears `textEditingLayerID`.
    public func endTextEditing(commit: Bool) {
        if let canvas = canvasHost as? CanvasNSView, canvas.textEditor != nil {
            canvas.endTextEditing(commit: commit)
        } else if let editor = InlineTextEditorController.open(for: self) {
            editor.end(commit: commit)
        } else if let id = textEditingLayerID, committedDocument.layer(id) == nil,
                  case .text(let text, _)? = document.layer(id)?.content, text.string.isEmpty {
            // No editor ever opened (a session without a canvas, or a window closing first): drop the
            // never-committed empty layer, as the editor does when it ends empty.
            discardUncommittedLayer(id, fallbackActive: committedDocument.activeLayerID)
        }
        if textEditingLayerID != nil { textEditingLayerID = nil }
    }
}

extension EditorSession {
    /// Removes a layer that was never committed (a new, still-empty text layer) without a history step,
    /// making `fallbackActive` the active layer again.
    func discardUncommittedLayer(_ id: LayerID, fallbackActive: LayerID?) {
        guard document.layer(id) != nil else { return }
        modifyWithoutHistory { d in
            d.removeLayer(id)
            if d.activeLayerID == nil || d.activeLayerID == id {
                d.setActiveLayer(fallbackActive.flatMap { d.layer($0) != nil ? $0 : nil } ?? d.layers.last?.id)
            }
        }
        onInvalidate?(nil)
        invalidateOverlay()
    }

    /// Finishing an edit with no text deletes the committed text layer, in one history step. A document keeps at least
    /// one layer, so the only one gives way to an empty pixel layer, ready to paint on.
    func deleteEmptiedTextLayer(_ id: LayerID, fallbackActive: LayerID?) {
        perform("Delete Layer") { d in
            let isLast = Self.lastLayerDeletionReason(in: d, removing: [id]) != nil
            d.removeLayer(id)
            if isLast { d.layers = [.pixels(d.nextLayerName(), format: d.pixelFormat)] }
            if d.activeLayerID == nil { d.setActiveLayer(fallbackActive.flatMap { d.layer($0) != nil ? $0 : nil } ?? d.layers.last?.id) }
        }
    }

    /// A keystroke or box resize from the inline editor: re-renders the text layer and redraws only the
    /// tiles its pixels covered before or cover now (the compositor pads dirty rects for layer styles),
    /// instead of the whole document on every key.
    func updateTextLive(_ id: LayerID, _ text: TextContent) {
        if let reason = toolUnavailableReason(.text) { showMessage(reason); return }
        let before = document.layer(id)?.raster.flatMap(Self.footprint)
        let baseline = committedDocument.layer(id)?.raster
        let raster = TextRenderer.render(text, colorSpace: document.colorSpace, format: vectorRasterFormat(id), retaining: baseline)
        document.updateLayer(id) { $0.content = .text(text, rendered: raster) }
        if let dirty = before.union(Self.footprint(raster)) { invalidate(dirty) }
    }

    private static func footprint(_ raster: RasterContent) -> IntRect? {
        raster.surface.allocatedBounds?.offset(by: raster.offset)
    }

    /// Puts a layer back exactly as it was committed (Escape-style cancel of an edit).
    func restoreCommittedLayer(_ layer: Layer) {
        endPendingToolEdits()
        document.updateLayer(layer.id) { $0 = layer }
        onInvalidate?(nil)
    }
}

// MARK: Type settings from the Properties panel while editing

/// A place in the text being edited: the words, and the selection or caret in them.
struct EditedTypeTarget: Equatable {
    var layer: LayerID
    var string: String
    var selection: NSRange
}

extension EditorSession {
    /// Sets the text being edited like `style`, in the open edit: it commits, cancels and undoes with the typing.
    func restyleEditedText(_ style: TextContent) { InlineTextEditorController.open(for: self)?.restyle(style) }

    /// Sets character attributes of the letters selected in the open edit, or of what is typed next at its caret.
    /// With a `target`, only while those letters are still the selected ones.
    func restyleEditedCharacter(_ change: TextRunStyle, of target: EditedTypeTarget? = nil) {
        guard let editor = InlineTextEditorController.open(for: self), target == nil || target == editor.target else { return }
        editor.restyleCharacter(change)
    }

    /// What character settings go to now. A picker that stays open notes it, since it can hand over its last value
    /// after a click has selected something else.
    var editedTypeTarget: EditedTypeTarget? { InlineTextEditorController.open(for: self)?.target }

    /// A control finished its change: the next one is a new step.
    func finishRestylingEditedText() { InlineTextEditorController.open(for: self)?.finishRestyling() }

    /// Return in a field of the panel.
    func focusEditedText() {
        guard let view = InlineTextEditorController.open(for: self)?.view else { return }
        view.window?.makeFirstResponder(view)
    }
}

// MARK: Point ↔ paragraph text

extension EditorSession {
    /// The text layer Type ▸ Convert acts on: the one being edited, else the active layer when it's text.
    var convertibleTextLayer: (id: LayerID, isParagraph: Bool)? {
        let doc = snapshot
        guard let id = textEditingLayerID ?? doc.activeLayerID, let layer = doc.layer(id),
              case .text(let t, _) = layer.content else { return nil }
        return (id, t.boxSize != nil)
    }

    /// Why Convert isn't available, or nil when it is.
    var convertTextUnavailableReason: String? {
        if let reason = observedToolUnavailableReason(.text) { return reason }
        guard let target = convertibleTextLayer else { return "Select a text layer to convert it" }
        if snapshot.layer(target.id)?.locks.contains(.pixels) == true { return "The text layer is locked" }
        return nil
    }

    /// Type ▸ Convert to Paragraph Text / Convert to Point Text. Point text gets a box that fits its lines;
    /// paragraph text turns each soft wrap into a line break, so the lines read as they did. If the layer
    /// is being edited, the edit is committed first and editing resumes afterwards.
    func toggleParagraphText() {
        endPendingToolEdits()
        guard let target = convertibleTextLayer else { return }
        if let reason = convertTextUnavailableReason { showMessage(reason + "."); return }
        let id = target.id
        let wasEditing = textEditingLayerID == id
        let canvas = canvasHost as? CanvasNSView
        var caret = canvas?.textEditor?.layerID == id ? canvas?.textEditor?.caretIndex : nil
        if wasEditing {
            canvas?.endTextEditing(commit: true)
            textEditingLayerID = nil
        }
        // Committing an emptied layer deletes it.
        guard let layer = document.layer(id), case .text(let text, _) = layer.content else { return }
        let converted = text.boxSize == nil ? TextBoxGeometry.toParagraph(text) : TextBoxGeometry.toPoint(text)
        if let c = caret, text.boxSize != nil { caret = TextBoxGeometry.pointCaretIndex(c, in: text) }
        let name = text.boxSize == nil ? "Convert to Paragraph Text" : "Convert to Point Text"
        let raster = TextRenderer.render(converted, colorSpace: document.colorSpace, format: vectorRasterFormat(id), retaining: layer.raster)
        perform(name) { d in d.updateLayer(id) { $0.content = .text(converted, rendered: raster) } }
        invalidateOverlay()
        if wasEditing {
            if let caret { TextEditingHints.caretIndex[id] = caret }
            beginTextEditing(layerID: id)
        }
    }
}
