// The question a save or an export asks when it would replace another file than the one the person had in mind.
import AppKit

@MainActor
enum FileChangeWarning {
    enum Choice { case saveAs, replace, cancel }

    /// An export has no Save As to offer: its place was chosen a moment ago.
    static func ask(_ s: EditorSession, about url: URL, _ difference: FileRecord.Difference, isSave: Bool) async -> Choice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch difference {
        case .missing:
            alert.messageText = "“\(url.lastPathComponent)” is no longer in “\(url.deletingLastPathComponent().lastPathComponent)”."
            alert.informativeText = "It was moved or deleted. You can \(isSave ? "save it there again or choose another place" : "still export it there")."
        case .changed:
            alert.messageText = "“\(url.lastPathComponent)” was changed outside this window."
            alert.informativeText = "If you replace it, the version that is there now will be lost."
        }
        var choices: [Choice] = [.replace, .cancel]
        if isSave {
            choices.insert(.saveAs, at: 0)
            alert.addButton(withTitle: "Save As…")
        }
        alert.addButton(withTitle: difference == .changed ? "Replace" : isSave ? "Save Again" : "Export")
        alert.addButton(withTitle: "Cancel")
        let answer = await ShellAlerts.ask(alert, in: SessionWindows.shared.window(for: s)).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(answer) ? choices[answer] : .cancel
    }
}
