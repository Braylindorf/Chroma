// The question File ▸ Save asks when its file isn't the one the window last read or wrote.
import AppKit

@MainActor
enum FileChangeWarning {
    enum Choice { case saveAs, replace, cancel }

    static func ask(_ s: EditorSession, about url: URL, _ difference: FileRecord.Difference) async -> Choice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch difference {
        case .missing:
            alert.messageText = "“\(url.lastPathComponent)” is no longer in “\(url.deletingLastPathComponent().lastPathComponent)”."
            alert.informativeText = "It was moved or deleted. You can save it there again or choose another place."
        case .changed:
            alert.messageText = "“\(url.lastPathComponent)” was changed outside this window."
            alert.informativeText = "If you replace it, the version that is there now will be lost."
        }
        alert.addButton(withTitle: "Save As…")
        alert.addButton(withTitle: difference == .missing ? "Save Again" : "Replace")
        alert.addButton(withTitle: "Cancel")
        switch await ShellAlerts.ask(alert, in: SessionWindows.shared.window(for: s)) {
        case .alertFirstButtonReturn: return .saveAs
        case .alertSecondButtonReturn: return .replace
        default: return .cancel
        }
    }
}
