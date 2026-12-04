// The type settings of the text being edited on the canvas, for the panel that shows and changes them.
import ChromaCore
import Foundation
import Observation

/// The character settings of some letters, or of what is typed next at a caret.
struct CharacterSettings: Equatable {
    /// What all of them share. Nil: mixed.
    var shared: TextRunStyle
    /// The first letter's, where a control with no value of its own starts.
    var first: TextRunStyle
}

extension TextContent {
    /// The paragraph settings and the base character settings alone, without the words or where they are.
    var style: TextContent {
        var result = withRuns([])
        result.string = ""
        result.origin = .zero
        result.boxSize = nil
        result.transform = .identity
        return result
    }

    func characterSettings(in range: NSRange) -> CharacterSettings {
        CharacterSettings(shared: characterStyle(in: range), first: typingStyle(at: range.location + min(range.length, 1)))
    }

    /// All the letters.
    var characterSettings: CharacterSettings { characterSettings(in: NSRange(location: 0, length: string.utf16.count)) }
}

/// The document isn't observed and the panels' row model follows commits, so the inline editor publishes the
/// settings of its uncommitted text here: the paragraph's, and the characters' at its selection or caret. A keystroke
/// inside one style changes none of them, so typing updates no panel.
@MainActor @Observable
final class EditedTypeStyle {
    static let shared = EditedTypeStyle()
    struct Entry: Equatable {
        fileprivate var layer: LayerID
        var text: TextContent
        var characters: CharacterSettings
    }
    /// By session: each document window has one editor at most.
    private var entries: [UUID: Entry] = [:]

    /// The settings of `layer` while it is being edited in `session`.
    func style(of layer: LayerID, in session: EditorSession) -> Entry? {
        entries[session.id].flatMap { $0.layer == layer ? $0 : nil }
    }

    func publish(_ text: TextContent, _ characters: CharacterSettings, of layer: LayerID, in session: EditorSession) {
        let entry = Entry(layer: layer, text: text.style, characters: characters)
        if entries[session.id] != entry { entries[session.id] = entry }
    }

    func clear(_ layer: LayerID, in session: EditorSession) {
        if entries[session.id]?.layer == layer { entries[session.id] = nil }
    }
}
