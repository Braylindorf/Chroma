// The rules menu items share: which need a document, which a focused text field takes first, and how a disabled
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
    func disabledMenuItem(because reason: String?) -> some View {
        disabled(reason != nil).help(reason ?? "")
    }

    /// An item a focused text field takes before the document does (Cut, Copy, Paste, Select All). It acts on the
    /// text with or without a document, and `reason` is why the document can't take it.
    func textEditingMenuItem(for session: EditorSession?, because reason: String? = nil) -> some View {
        let editingText = MenuWindowState.shared.isEditingText
        return disabled(session == nil && !editingText)
            .disabledMenuItem(because: editingText ? nil : reason)
    }
}
