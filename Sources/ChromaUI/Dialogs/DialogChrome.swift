// Shared dialog frame (title, content, Cancel/OK), close action and live preview.
import ChromaCore
import ChromaRender
import Observation
import SwiftUI

/// Closes the current dialog (clears `session.activeDialog` and dismisses the sheet).
struct CloseDialogAction: Sendable {
    let action: @MainActor @Sendable () -> Void
    @MainActor func callAsFunction() { action() }
}

extension EnvironmentValues {
    @Entry var closeDialog = CloseDialogAction {}
}

/// Title, content, and a button row. Return = OK, Escape = Cancel.
struct DialogFrame<Content: View, Accessory: View>: View {
    var title: String
    var okTitle = "OK"
    var okHelp: String? = nil
    var cancelHelp: String? = nil
    /// When set, OK is disabled and this says why (shown as help on the button).
    var okDisabledReason: String? = nil
    var width: CGFloat = 380
    var onOK: () -> Void
    var onCancel: () -> Void
    @ViewBuilder var content: Content
    @ViewBuilder var accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            Text(title).font(Theme.textTitle).foregroundStyle(Theme.fg)
                .accessibilityAddTraits(.isHeader)
            content
            HStack(spacing: Theme.space2) {
                accessory
                Spacer()
                Button("Cancel", action: onCancel)
                    .dialogHelp(cancelHelp)
                    .buttonStyle(ChromaButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(okTitle, action: onOK)
                    .buttonStyle(ChromaButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .dialogHelp(okHelp)
                    .disabled(because: okDisabledReason)
            }
        }
        .padding(Theme.space5)
        .frame(width: width)
        .background(Theme.surface)
    }
}

private extension View {
    @ViewBuilder func dialogHelp(_ text: String?) -> some View {
        if let text { help(text) } else { self }
    }
}

extension DialogFrame where Accessory == EmptyView {
    init(title: String, okTitle: String = "OK", okDisabledReason: String? = nil, width: CGFloat = 380,
         onOK: @escaping () -> Void, onCancel: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.init(title: title, okTitle: okTitle, okDisabledReason: okDisabledReason, width: width,
                  onOK: onOK, onCancel: onCancel, content: content) { EmptyView() }
    }
}

/// A dialog with a single Close button (About, Keyboard Shortcuts, notices).
struct InfoDialogFrame<Content: View>: View {
    var title: String
    var width: CGFloat = 380
    @ViewBuilder var content: Content
    @Environment(\.closeDialog) private var close
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            Text(title).font(Theme.textTitle).foregroundStyle(Theme.fg).accessibilityAddTraits(.isHeader)
            content
            HStack {
                Spacer()
                Button("Close") { close() }
                    .buttonStyle(ChromaButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                Button("") { close() }.keyboardShortcut(.cancelAction).hidden().frame(width: 0)
            }
        }
        .padding(Theme.space5)
        .frame(width: width)
        .background(Theme.surface)
    }
}

/// Live preview of a destructive edit on the active layer or mask. Debounces parameter changes,
/// re-derives the canvas from the state before the dialog opened, and commits or discards on close.
/// The edit runs on a worker, so the dialog and every other window keep responding. Only the newest result reaches the
/// canvas.
@Observable
@MainActor
final class LayerPreview {
    struct Edit {
        var pixels: @Sendable (inout RasterContent, IntSize, Selection?) throws -> Void
        var mask: (@Sendable (inout LayerMask, IntSize, Selection?) throws -> Bool)? = nil
        /// The edit of a native CMYK layer.
        var inks: (@Sendable (inout CMYKRaster, IntSize, Selection?) throws -> Void)? = nil
    }

    private(set) var error: String?
    var isEnabled = true
    /// OK is working out the final result. The parameters it was given are the ones it records.
    private(set) var isCommitting = false
    /// The newest preview, or OK's final result.
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Edits being worked out: the newest, and replaced ones that haven't stopped yet.
    @ObservationIgnored private var running = 0
    @ObservationIgnored private var waiting: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var appliedVersion = -1
    @ObservationIgnored private var version = 0
    @ObservationIgnored private var layerID: LayerID?
    /// Which of the session's previews is this one, from `begin` until it ends. The session ends it when the dialog closes
    /// or another replaces it, and what is still on its way here must not reach that one's preview.
    @ObservationIgnored private var number: Int?
    @ObservationIgnored private var editsMask = false
    @ObservationIgnored private var maskChanged = false

    /// Starts previewing. Returns why the active layer can't be edited, if so.
    func begin(_ session: EditorSession) -> String? {
        editsMask = session.paintTarget == .mask
        if editsMask { session.endPendingToolEdits() }
        if let problem = editsMask ? session.maskEditReason() : session.pixelEditProblem { return problem }
        layerID = session.document.activeLayerID
        if editsMask, let id = layerID { session.beginMaskPreview(for: id) }
        else { session.beginPreview() }
        number = session.previewCount
        return nil
    }

    /// Why the dialog's controls are off while OK is working.
    var commitReason: String? { isCommitting ? "Applying the changes…" : nil }
    var okDisabledReason: String? { error ?? commitReason }

    private func isCurrent(in session: EditorSession) -> Bool { session.isPreviewing && number == session.previewCount }

    /// Schedules a preview with new parameters.
    func update(_ session: EditorSession, delay: Duration = .milliseconds(120), _ edit: Edit) {
        guard isCurrent(in: session), !isCommitting else { return }
        version += 1
        task?.cancel()
        guard isEnabled else {
            // A failure belongs to the old parameters. OK will evaluate the new ones.
            error = nil
            clear(session)
            return
        }
        let v = version
        task = Task { [weak self, weak session] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let session, let result = await self.result(session, edit) else { return }
            self.install(session, version: v, result)
        }
    }

    /// Works out the edit, or returns nil when a newer value, Cancel or OK came in the meantime. An edit can't always stop
    /// when it is replaced. One may go on beside the newest. More would take its memory and slow it down, so it waits.
    private func result(_ session: EditorSession, _ edit: Edit) async -> Result<Layer, any Error>? {
        while running > 1, !Task.isCancelled {
            waiting?.resume()
            await withCheckedContinuation { waiting = $0 }
        }
        guard !Task.isCancelled, let work = work(session, edit) else { return nil }
        running += 1
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        running -= 1
        waiting?.resume()
        waiting = nil
        return Task.isCancelled ? nil : result
    }

    /// Starts the edit of the layer as it was before the dialog, away from the main thread.
    private func work(_ session: EditorSession, _ edit: Edit) -> Task<Layer, any Error>? {
        let base = session.committedDocument, editsMask = editsMask
        guard let id = layerID, let original = base.layer(id) else { return nil }
        let size = base.size, selection = base.selection
        return Task.detached(priority: .userInitiated) {
            var layer = original
            if editsMask {
                guard var mask = layer.mask, let editMask = edit.mask else {
                    throw FilterError.notEditable("Select a layer mask first.")
                }
                if try editMask(&mask, size, selection) { layer.mask = mask }
            } else if let inks = edit.inks, layer.inkRaster != nil {
                try layer.withInks { try inks(&$0, size, selection) }
            } else {
                try layer.withPixels { try edit.pixels(&$0, size, selection) }
            }
            return layer
        }
    }

    func setEnabled(_ on: Bool, _ session: EditorSession, _ edit: Edit) {
        guard !isCommitting else { return }
        isEnabled = on
        if on { update(session, delay: .zero, edit) } else { task?.cancel(); clear(session) }
    }

    private func clear(_ session: EditorSession) {
        if isCurrent(in: session) { session.updatePreview { _ in } }
        appliedVersion = -1
        maskChanged = false
    }

    /// Shows the state before the dialog with the target layer as `result` has it.
    private func install(_ session: EditorSession, version v: Int, _ result: Result<Layer, any Error>) {
        guard let id = layerID, isCurrent(in: session) else { return }
        maskChanged = false
        do {
            let next = try result.get()
            session.updatePreview { d in
                d.updateLayer(id) { layer in
                    if editsMask { maskChanged = next.mask?.revision != layer.mask?.revision }
                    layer = next
                }
            }
            error = nil
            appliedVersion = v
        } catch {
            self.error = "\(error)"
            clear(session)
        }
    }

    /// Records the final parameters as one history step and calls `done`: at once when their result is on the canvas, else
    /// when the worker has it. `done` isn't called when they can't be applied, or the preview ended in the meantime.
    func commit(_ session: EditorSession, name: String, _ edit: Edit, done: @escaping @MainActor () -> Void) {
        guard isCurrent(in: session), !isCommitting else { return }
        task?.cancel()
        if appliedVersion == version, isEnabled { return record(session, name: name, done) }
        isEnabled = true
        isCommitting = true
        task = Task {
            let result = await result(session, edit)
            isCommitting = false
            guard let result, isCurrent(in: session) else { return }
            install(session, version: version, result)
            record(session, name: name, done)
        }
    }

    private func record(_ session: EditorSession, name: String, _ done: () -> Void) {
        guard error == nil else { return }
        number = nil
        session.endPreview(commit: editsMask && !maskChanged ? nil : name)
        done()
    }

    func cancel(_ session: EditorSession) {
        task?.cancel()
        if isCurrent(in: session) { session.endPreview(commit: nil) }
        number = nil
    }
}
