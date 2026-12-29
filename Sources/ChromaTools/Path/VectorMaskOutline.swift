import ChromaCore
import CoreGraphics

/// Writes the active layer's vector mask for `PathEditingTool`, as `ShapeOutlineEditor` writes shape layers. The outline
/// is in document pixels, and an edited mask stores it that way. A drag shows the mask in the live document once it is
/// built off the main thread. Every edit ends in `write` or `cancel`.
@MainActor
final class VectorMaskOutlineEditor {
    private struct Edit {
        let layer: LayerID
        let original: VectorMask
        var revision: Int
        var draft: VectorPath
        /// The mask the layer holds, and the outline it was made from.
        var shown: VectorMask
        var shownDraft: VectorPath
    }

    private let preview = PreviewWorker<(mask: VectorMask, draft: VectorPath)?>("Chroma vector mask preview")
    private var edit: Edit?
    private weak var context: (any ToolContext)?

    /// Why the mask's outline can't change (nil: it can).
    static func reason(_ document: Document) -> String? {
        guard let layer = document.activeLayerID else { return "Select a layer first." }
        return document.vectorMaskOutlineReason(layer)
    }

    /// Starts an edit of the active layer's `vectorMaskPath`, or says why it can't change.
    func begin(_ ctx: any ToolContext) -> Bool {
        if let reason = Self.reason(ctx.document) { ctx.showMessage(reason); return false }
        guard let layer = ctx.document.activeLayerID, let mask = ctx.document.layer(layer)?.vectorMask,
              let outline = ctx.document.vectorMaskPath else { return false }
        edit = Edit(layer: layer, original: mask, revision: ctx.structureRevision, draft: outline, shown: mask, shownDraft: outline)
        context = ctx
        return true
    }

    func groupDisclosureDidChange(from previous: Int, to revision: Int) {
        if edit?.revision == previous { edit?.revision = revision }
    }

    /// Shows the edited mask when it is ready.
    func show(_ draft: VectorPath, _ ctx: any ToolContext) {
        guard let edit, edit.draft != draft else { return }
        self.edit?.draft = draft
        show(ctx) { draft }
    }

    /// Shows an outline worked out off the main thread.
    func show(_ ctx: any ToolContext, drawing make: @escaping @Sendable () -> VectorPath?) {
        guard let original = edit?.original else { return }
        preview.submit({
            guard let draft = make(), let mask = original.replacingOutline(with: draft) else { return nil }
            return (mask, draft)
        }, deliver: { [weak self] made, generation in
            if let made { self?.deliver(made.mask, of: made.draft, generation) }
        })
    }

    private func deliver(_ mask: VectorMask, of draft: VectorPath, _ generation: UInt64) {
        guard let edit, let ctx = context, preview.isLive(generation),
              edit.revision == ctx.structureRevision, holdsEdit(edit, ctx) else { return }
        put(mask, of: draft, edit, ctx)
    }

    private func holdsEdit(_ edit: Edit, _ ctx: any ToolContext) -> Bool {
        ctx.document.layer(edit.layer)?.vectorMask?.revision == edit.shown.revision
    }

    @discardableResult
    private func put(_ mask: VectorMask, of draft: VectorPath, _ edit: Edit, _ ctx: any ToolContext) -> Bool {
        do { try ctx.document.setVectorMask(mask, for: edit.layer) } catch { ctx.showMessage(error.localizedDescription); return false }
        self.edit?.shown = mask
        self.edit?.shownDraft = draft
        invalidate(edit.shown, mask, ctx)
        return true
    }

    /// Redraws what either mask covers. One that reveals everything outside its outline can change the whole canvas.
    private func invalidate(_ a: VectorMask, _ b: VectorMask, _ ctx: any ToolContext) {
        guard a.isEnabled || b.isEnabled else { return }
        let bounded = [a, b].allSatisfy { $0.affectsCoverage && !$0.isInverted }
        ctx.invalidate(bounded ? a.bounds.union(b.bounds) : nil)
    }

    /// Writes the finished outline. Returns false, with the layer as it was, when it can't be stored.
    func write(_ draft: VectorPath, _ ctx: any ToolContext) -> Bool {
        preview.cancel()
        guard let edit, holdsEdit(edit, ctx) else { cancel(ctx); return false }
        if edit.shownDraft != draft {
            guard let mask = edit.original.replacingOutline(with: draft) else {
                cancel(ctx)
                ctx.showMessage(ShapeOutlineEditor.unsupported)
                return false
            }
            guard put(mask, of: draft, edit, ctx) else { cancel(ctx); return false }
        }
        self.edit = nil
        return true
    }

    /// Puts back the mask the edit began with, or the current step's when that changed during the edit: a step recorded
    /// meanwhile holds the mask on show.
    func cancel(_ ctx: any ToolContext) {
        preview.cancel()
        guard let edit else { return }
        defer { self.edit = nil }
        guard edit.shown.revision != edit.original.revision, holdsEdit(edit, ctx) else { return }
        let mask = edit.revision == ctx.structureRevision ? edit.original
            : ctx.committedDocument.layer(edit.layer)?.vectorMask ?? edit.original
        ctx.document.updateLayer(edit.layer) { $0.vectorMask = mask }
        invalidate(edit.shown, mask, ctx)
    }
}
