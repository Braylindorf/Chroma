// Type ▸ Create Work Path and Type ▸ Convert to Shape.
import ChromaCore
import ChromaTools
import Foundation

extension EditorSession {
    /// Why the command can't run on the document as it is, or nil. Every structural change asks for the menu, so the
    /// letters are read again only when the text changed. While type is edited the menu leaves them out: they change
    /// with every key, and the command reads them once the edit is committed.
    func typeConversionReason(_ conversion: TypeConversion) -> String? {
        conversion.unavailableReason(in: document) { text in
            guard textEditingLayerID == nil else { return nil }
            if let known = convertibleLetters, known.text == text { return known.letters }
            let letters = TypeConversion.Letters(text)
            convertibleLetters = (text, letters)
            return letters
        }
    }

    /// Commits the type being edited, then runs the command or shows why it can't.
    func convertType(to conversion: TypeConversion) {
        endPreviewIfNeeded()
        endPendingToolEdits()
        if let reason = typeConversionReason(conversion) { showMessage(reason); return }
        conversion.run(in: self)
    }
}
