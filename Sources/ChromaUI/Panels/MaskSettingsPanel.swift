import ChromaCore
import Observation
import SwiftUI

@Observable
final class MaskSettingsPanelState {
    let vector: Bool
    var layer: LayerID?
    var settings = MaskAdjustments()
    var reason: String?
    @ObservationIgnored var edit: ((MaskAdjustmentField, Double, LayerID, Bool) -> Void)?

    init(vector: Bool) { self.vector = vector }
}

struct MaskSettingsPanel: View {
    let state: MaskSettingsPanelState

    var body: some View {
        VStack(spacing: Theme.space2) {
            row(.density, range: 0...100, unit: "%",
                help: "Set how strongly the mask hides the layer.")
            row(.feather, range: 0...1000, unit: "px", scale: .power(2),
                help: "Soften the mask edge in document pixels.")
        }
        .id(state.layer)
    }

    private func row(_ field: MaskAdjustmentField, range: ClosedRange<Double>, unit: String,
                     scale: SliderScale = .linear, help: String) -> some View {
        let layer = state.layer
        let binding = Binding(get: { field.value(in: state.settings) }, set: { value in
            guard let layer, state.layer == layer, state.reason == nil else { return }
            state.settings = field.replacing(in: state.settings, with: value)
            state.edit?(field, value, layer, false)
        })
        return NumericSliderRow(label: field.label, value: binding, range: range, precision: 1, unit: unit,
                                step: 1, scale: scale, help: state.reason ?? help,
                                accessibilityName: "\(state.vector ? "Vector mask" : "Layer mask") \(field.label.lowercased())") {
            guard let layer, state.layer == layer, state.reason == nil else { return }
            state.edit?(field, field.value(in: state.settings), layer, true)
        }
        .disabled(because: state.reason)
    }
}
