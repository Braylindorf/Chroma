// Confirm a changed destination or an original whose data the window could not import.
import AppKit
import ChromaIO

@MainActor
enum FileChangeWarning {
    enum Choice { case saveAs, replace, cancel }

    /// An export has no Save As to offer: its place was chosen a moment ago.
    static func ask(_ s: EditorSession, about url: URL, _ difference: FileRecord.Difference?,
                    omitted: String?, isSave: Bool) async -> Choice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch difference {
        case .missing:
            alert.messageText = "“\(url.lastPathComponent)” is no longer in “\(url.deletingLastPathComponent().lastPathComponent)”."
            alert.informativeText = "It was moved or deleted. You can \(isSave ? "save it there again or choose another place" : "still export it there")."
        case .changed:
            alert.messageText = "“\(url.lastPathComponent)” was changed outside this window."
            alert.informativeText = "If you replace it, the version that is there now will be lost."
        case nil:
            alert.messageText = "Replace the original “\(url.lastPathComponent)”?"
        }
        if let omitted {
            alert.informativeText = "Replacing this file will discard \(omitted). Choose a different name to keep the original."
        }
        var choices: [Choice] = [.replace, .cancel]
        if isSave {
            choices.insert(.saveAs, at: 0)
            alert.addButton(withTitle: "Save As…")
        }
        if !isSave, omitted != nil {
            choices = [.cancel, .replace]
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Replace")
        } else {
            alert.addButton(withTitle: difference == .missing ? (isSave ? "Save Again" : "Export") : "Replace")
            alert.addButton(withTitle: "Cancel")
        }
        let answer = await ShellAlerts.ask(alert, in: SessionWindows.shared.window(for: s)).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(answer) ? choices[answer] : .cancel
    }
}

extension EditorSession {
    var omittedPSDData: String? {
        guard !psdImportLosses.isEmpty else { return nil }
        let names = PSDImportLoss.allCases.filter(psdImportLosses.contains).map { loss in
            switch loss {
            case .notes: "document notes"
            case .layerComps: "layer comps"
            case .layerLinks: "layer links"
            case .layers: "some layer data"
            case .channels: "extra channels"
            case .paths: "some path settings"
            case .guides: "some guide settings"
            case .slices: "some slice settings"
            case .samplers: "some color samplers"
            case .photoMetadata: "some photo metadata"
            case .preview: "the embedded preview"
            case .layerSelection: "the saved layer selection"
            case .printSettings: "print settings"
            case .color: "some color information"
            case .documentSettings: "some document settings"
            }
        }
        return names.formatted(.list(type: .and))
    }

    /// Keep the approval tied to the source even if a different Save As finishes before the write.
    var protectedPSD: ProtectedPSD? {
        guard let url = fileURL, let omitted = omittedPSDData else { return nil }
        return ProtectedPSD(url: url, record: fileRecord, omitted: omitted)
    }
}

struct ProtectedPSD {
    let url: URL
    let record: FileRecord?
    let omitted: String

    func omissionsIfReplacing(_ target: URL, file: FileRecord) -> String? {
        guard file.exists, url.path == target.path || (file.place != nil && file.place == record?.place)
                || record?.isSameFile(as: file) == true else { return nil }
        return omitted
    }
}
