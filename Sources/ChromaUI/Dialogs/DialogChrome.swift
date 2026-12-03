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
                    .buttonStyle(ChromaButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(okTitle, action: onOK)
                    .buttonStyle(ChromaButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(because: okDisabledReason)
            }
        }
        .padding(Theme.space5)
        .frame(width: width)
        .background(Theme.surface)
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
@Observable
@MainActor
final class LayerPreview {
    struct Edit {
        var pixels: (inout RasterContent, IntSize, Selection?) throws -> Void
        var mask: ((inout LayerMask, IntSize, Selection?) throws -> Bool)? = nil
    }

    private(set) var error: String?
    var isEnabled = true
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var appliedVersion = -1
    @ObservationIgnored private var version = 0
    @ObservationIgnored private var layerID: LayerID?
    @ObservationIgnored private var started = false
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
        started = true
        return nil
    }

    /// Schedules a preview with new parameters.
    func update(_ session: EditorSession, delay: Duration = .milliseconds(120), _ edit: Edit) {
        guard started else { return }
        version += 1
        task?.cancel()
        guard isEnabled else { clear(session); return }
        let v = version
        task = Task { [weak self, weak session] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let session else { return }
            self.apply(session, edit, version: v)
        }
    }

    func setEnabled(_ on: Bool, _ session: EditorSession, _ edit: Edit) {
        isEnabled = on
        if on { update(session, delay: .zero, edit) } else { task?.cancel(); clear(session) }
    }

    private func clear(_ session: EditorSession) {
        session.updatePreview { _ in }
        appliedVersion = -1
        maskChanged = false
    }

    private func apply(_ session: EditorSession, _ edit: Edit, version v: Int) {
        guard let id = layerID, session.isPreviewing else { return }
        maskChanged = false
        do {
            try session.updatePreview { d in
                let size = d.size, sel = d.selection
                _ = try d.updateLayer(id) { layer in
                    if editsMask {
                        guard var mask = layer.mask, let editMask = edit.mask else {
                            throw FilterError.notEditable("Select a layer mask first.")
                        }
                        if try editMask(&mask, size, sel) {
                            layer.mask = mask
                            maskChanged = true
                        }
                    } else {
                        try layer.withPixels { try edit.pixels(&$0, size, sel) }
                    }
                }
            }
            error = nil
            appliedVersion = v
        } catch {
            self.error = "\(error)"
            clear(session)
        }
    }

    /// Applies the final parameters (if the preview is stale) and records one history step.
    func commit(_ session: EditorSession, name: String, _ edit: Edit) -> Bool {
        guard started, session.isPreviewing else { return false }
        task?.cancel()
        if appliedVersion != version || !isEnabled {
            isEnabled = true
            apply(session, edit, version: version)
        }
        guard error == nil else { return false }
        started = false
        session.endPreview(commit: editsMask && !maskChanged ? nil : name)
        return true
    }

    func cancel(_ session: EditorSession) {
        task?.cancel()
        guard started else { return }
        started = false
        session.endPreview(commit: nil)
    }
}
