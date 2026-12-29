// The rules menu items share: which need a document, which focused text takes first, and how a disabled
// item says why.
import SwiftUI

/// Menu items that act on the document in front. All of them are disabled when there is none to act on (see
/// `commandTarget`), whatever their own rules say, so put every item that needs a document inside one of these.
/// An item outside is app-wide or takes text.
struct DocumentItems<Content: View>: View {
    let session: EditorSession?
    @ViewBuilder let content: Content

    var body: some View {
        Group { content }.disabled(session == nil)
    }
}

extension View {
    /// A menu item that is disabled for a reason, which is its help tag.
    func disabledMenuItem(because reason: String?, help: String = "") -> some View {
        disabled(reason != nil).help(reason ?? help)
    }

    /// For an item in a menu that has its own help tag, even an empty one. SwiftUI takes the outermost tag off each item of
    /// such a menu, so this puts an empty one there to lose and the item keeps the tag that says why it is off.
    func keepsHelpInMenuWithHelp() -> some View { help("") }

    /// An item focused text takes before the document does (Cut, Copy, Paste, Select All). It acts on the text with
    /// or without a document. `reason` is why the document can't take it, and `textReason` why the text can't.
    func textEditingMenuItem(for session: EditorSession?, because reason: String? = nil,
                             inText textReason: KeyPath<TextActions, String?>? = nil) -> some View {
        let window = MenuWindowState.shared, editingText = window.isEditingText
        return disabled(session == nil && !editingText)
            .disabledMenuItem(because: editingText ? textReason.flatMap { window.textActions[keyPath: $0] } : reason)
    }
}
