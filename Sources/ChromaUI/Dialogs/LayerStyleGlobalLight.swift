// Layer ▸ Layer Style ▸ Global Light…: the document-wide light angle and altitude used by every effect with
// "Use Global Light". Live on the canvas; OK records one step.
import ChromaCore
import SwiftUI

/// The light while its dialog is open. Changes show on the canvas until `commit` records them or `cancel` takes them back.
@Observable
@MainActor
final class GlobalLightEditor {
    var light: GlobalLight { didSet { if light != oldValue, !ended { push() } } }
    @ObservationIgnored private weak var session: EditorSession?
    @ObservationIgnored private let opened: GlobalLight
    @ObservationIgnored private var pushed: GlobalLight?
    @ObservationIgnored private var ended = false

    init(_ session: EditorSession) {
        self.session = session
        opened = session.document.globalLight
        light = opened
    }

    private func push() {
        pushed = light
        session?.revertDialogEdits = { [weak self] in self?.cancel() }
        session?.setGlobalLight(light, commit: nil)
    }

    func commit() {
        guard !ended else { return }
        ended = true
        if light != opened { session?.setGlobalLight(light, commit: "Global Light") }
    }

    /// Cancel, and the dialog going away without a button. A sheet's content disappears only when its closing animation
    /// ends, so the light goes back, to the last commit, only if it is still the one this dialog set.
    func cancel() {
        guard !ended else { return }
        ended = true
        guard let session, let pushed, session.document.globalLight == pushed else { return }
        session.document.globalLight = session.committedDocument.globalLight
        session.invalidate(nil)
    }
}

struct GlobalLightDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var editor: GlobalLightEditor?

    var body: some View {
        let base = session.snapshot.globalLight
        // Reads the light live so a drag that sets angle and altitude in one event keeps both.
        let binding = Binding<GlobalLight>(get: { editor?.light ?? base }, set: { editor?.light = $0 })
        DialogFrame(title: "Global Light", width: 340, onOK: { editor?.commit(); close() }, onCancel: { editor?.cancel(); close() }) {
            HStack(alignment: .center, spacing: Theme.space4) {
                LightDial(angle: binding.angle, altitude: binding.altitude, diameter: 88, accessibilityName: "Light angle")
                VStack(alignment: .leading, spacing: Theme.space2) {
                    LabeledNumberField(label: "Angle", value: Binding(get: { binding.wrappedValue.angle },
                                                                      set: { binding.wrappedValue.angle = normalizedAngle($0) }),
                                       range: -180...180, unit: "°", width: 72)
                    LabeledNumberField(label: "Altitude", value: binding.altitude, range: 0...90, unit: "°", width: 72)
                }
            }
        }
        .onAppear { if editor == nil { editor = GlobalLightEditor(session) } }
        .onDisappear { editor?.cancel() }
    }
}
