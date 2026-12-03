import ChromaCore

extension EditorSession {
    /// Routes a transient preview straight to the canvas without touching the document or SwiftUI.
    public func setTransformPreview(_ preview: TransformPreview?) -> Bool {
        guard transformPreview?.revision != preview?.revision else { return true }
        transformPreview = preview
        if preview == nil { refreshFreeTransformState() }
        onTransformPreview?(preview)
        return true
    }
}
