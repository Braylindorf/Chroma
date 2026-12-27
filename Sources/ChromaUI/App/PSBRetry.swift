import AppKit
import ChromaIO

/// The original panel approved only the PSD. The PSB always needs its own name and approval.
@MainActor
enum PSBRetry {
    typealias Choose = @MainActor (EditorSession, URL, PSDSizeLimit, Bool, @escaping (DocumentFile?) -> Void) -> Void

    static func warning(url: URL, limit: PSDSizeLimit, exporting: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(url.lastPathComponent)” is too large for PSD."
        alert.informativeText = limit.localizedDescription
        alert.addButton(withTitle: exporting ? "Export as PSB…" : "Save as PSB…")
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    static func choose(_ s: EditorSession, url: URL, limit: PSDSizeLimit, exporting: Bool, finish: @escaping (DocumentFile?) -> Void) {
        let alert = warning(url: url, limit: limit, exporting: exporting)
        Task {
            let window = SessionWindows.shared.window(for: s)
            guard await ShellAlerts.ask(alert, in: window) == .alertFirstButtonReturn else { finish(nil); return }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [SaveFormat.psb.type]
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            panel.directoryURL = url.deletingLastPathComponent()
            panel.nameFieldStringValue = url.deletingPathExtension().appendingPathExtension("psb").lastPathComponent
            if exporting { panel.prompt = "Export" }
            let accept: (NSApplication.ModalResponse) -> Void = { response in
                let chosen = response == .OK ? panel.url.map(DocumentFile.init) : nil
                panel.orderOut(nil)
                finish(chosen)
            }
            if let window, window.attachedSheet == nil { panel.beginSheetModal(for: window, completionHandler: accept) }
            else { accept(panel.runModal()) }
        }
    }
}
