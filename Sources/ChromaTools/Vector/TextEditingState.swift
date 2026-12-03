// Lets the Type tool see the inline editor's state without widening `ToolContext`.
import ChromaCore

/// Implemented by contexts that host the inline text editor (the UI's `EditorSession`, via an
/// extension in `ChromaUI/TextEditing`). The Type tool casts its context to this to draw the box of
/// the layer being edited, and to commit or cancel the edit as its pending state.
@MainActor
public protocol TextEditingState: AnyObject {
    /// The text layer currently edited inline, if any.
    var textEditingLayerID: LayerID? { get }
    /// Ends inline editing: commits the typing as a history step, or discards it (Escape). No-op when idle.
    func endTextEditing(commit: Bool)
}

/// Hand-off from the Type tool to the inline editor: where to put the caret when editing starts.
@MainActor
public enum TextEditingHints {
    /// UTF-16 caret index for a layer that is about to be edited; the editor consumes it.
    public static var caretIndex: [LayerID: Int] = [:]

    /// Returns and clears the pending caret index for `id`.
    public static func takeCaretIndex(for id: LayerID) -> Int? {
        caretIndex.removeValue(forKey: id)
    }
}
