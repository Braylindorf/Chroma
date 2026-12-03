// Layer ▸ Layer Style ▸ Global Light…: the document-wide light angle and altitude used by every effect with
// "Use Global Light". Live on the canvas; OK records one step.
import ChromaCore
import SwiftUI

struct GlobalLightDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var light: GlobalLight?
    @State private var original: GlobalLight?

    var body: some View {
        let base = session.snapshot.globalLight
        // Reads `light` live so a drag that sets angle and altitude in one event keeps both.
        let binding = Binding<GlobalLight>(get: { light ?? base }, set: { new in
            guard new != (light ?? base) else { return }
            light = new
            session.setGlobalLight(new, commit: nil)
        })
        DialogFrame(title: "Global Light", width: 340, onOK: ok, onCancel: cancel) {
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
        .onAppear {
            if original == nil { original = session.snapshot.globalLight }
        }
    }

    private func ok() {
        if let light, light != original { session.setGlobalLight(light, commit: "Global Light") }
        close()
    }

    private func cancel() {
        if let original, light != nil { session.setGlobalLight(original, commit: nil) }
        close()
    }
}
