// The type settings of the text being edited on the canvas, for the panel that shows and changes them.
import ChromaCore
import Foundation
import Observation

extension TextContent {
    /// The character and paragraph settings alone, without the words or where they are.
    var style: TextContent { TextContent().styled(as: self) }

    /// The same words in the same place, set like `other`.
    func styled(as other: TextContent) -> TextContent {
        var t = other
        t.string = string
        t.origin = origin
        t.boxSize = boxSize
        t.transform = transform
        return t
    }
}

/// The document isn't observed and the panels' row model follows commits, so the inline editor publishes the
/// settings of its uncommitted text here. A keystroke changes none of them, so typing updates no panel.
@MainActor @Observable
final class EditedTypeStyle {
    static let shared = EditedTypeStyle()
    private struct Entry: Equatable { var layer: LayerID; var style: TextContent }
    /// By session: each document window has one editor at most.
    private var entries: [UUID: Entry] = [:]

    /// The settings of `layer` while it is being edited in `session`.
    func style(of layer: LayerID, in session: EditorSession) -> TextContent? {
        entries[session.id].flatMap { $0.layer == layer ? $0.style : nil }
    }

    func publish(_ text: TextContent, of layer: LayerID, in session: EditorSession) {
        let entry = Entry(layer: layer, style: text.style)
        if entries[session.id] != entry { entries[session.id] = entry }
    }

    func clear(_ layer: LayerID, in session: EditorSession) {
        if entries[session.id]?.layer == layer { entries[session.id] = nil }
    }
}
