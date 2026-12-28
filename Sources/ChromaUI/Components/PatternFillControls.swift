import ChromaCore
import SwiftUI

/// The settings of a pattern that repeats over a layer, as rows for the caller to space: a Pattern Fill layer's in
/// Properties and a Pattern Overlay's in Layer Style.
struct PatternFillControls<ScaleRow: View>: View {
    @Binding var fill: PatternFill
    var labelWidth: CGFloat
    /// How far the rows without a label start from the left.
    var indent: CGFloat = 0
    var onCommit: () -> Void = {}
    /// The Scale slider and field in the caller's layout, from the percentage.
    @ViewBuilder var scaleRow: (Binding<Double>) -> ScaleRow
    @Environment(EditorSession.self) private var session

    var body: some View {
        HStack(spacing: Theme.space3) {
            Text("Pattern").font(Theme.textLabel).foregroundStyle(Theme.muted)
                .frame(width: labelWidth, alignment: .leading)
            picker
        }
        AngleRow(angle: $fill.angle.whole(shows: normalizedAngle), labelWidth: labelWidth, help: "Turn the pattern", onCommit: onCommit)
        scaleRow($fill.scale.inPercent().whole())
        HStack(spacing: Theme.space4) {
            offset("X", $fill.offset.x, help: "How far the pattern starts from the left edge of the canvas")
            offset("Y", $fill.offset.y, help: "How far the pattern starts from the top edge of the canvas")
        }
        .padding(.leading, indent)
        Toggle("Link with layer", isOn: $fill.linkWithLayer.committing(onCommit))
            .toggleStyle(.chroma)
            .help("Move and transform the pattern with the layer")
            .padding(.leading, indent)
        Button("Snap to origin") {
            fill.offset = .zero
            onCommit()
        }
        .buttonStyle(ChromaButtonStyle())
        .help("Start the pattern at the top left corner of the canvas")
        .disabled(because: fill.offset == .zero ? "The pattern starts at the top left corner of the canvas." : nil)
        .padding(.leading, indent)
    }

    private var picker: some View {
        let store = session.patternStore, colors = session.layerRows.document.profile.interface.stored
        return PatternPicker(store: store, name: fill.pattern.name, thumbnail: store.thumbnail(for: fill, colors: colors),
                             colors: colors, help: "Choose the pattern that fills the layer", problem: EditorSession.fillLayerReason) { preset in
            // The controls show the pixels the document keeps, not the preset's.
            let chosen = session.document.constrainPatternFill(PatternFill(pattern: preset))
            guard chosen.isValid else { session.showMessage(EditorSession.unusableFillPattern(preset)); return }
            fill = PatternFill(storage: chosen.storage, placement: fill.placement)
            onCommit()
        }
    }

    private func offset(_ label: String, _ value: Binding<Double>, help: String) -> some View {
        // As far as the pattern already goes: moves and resizing can take it past the canvas sizes.
        let shown = value.wrappedValue.rounded()
        return FrameField(label: label, name: label, owner: "Pattern", help: help, value: value.whole(),
                          range: min(-maxDocumentSide, shown)...max(maxDocumentSide, shown), perPoint: 1, precision: 0, unit: .pixels, step: 1, onCommit: onCommit)
    }
}

/// What the Scale row says and takes in both places.
enum PatternScale {
    static let range: ClosedRange<Double> = 1...1000
    static let slider = SliderScale.power(3)
    static let help = "The pattern's size against its original"
}

extension Binding {
    func committing(_ commit: @escaping () -> Void) -> Binding {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0; commit() })
    }
}

extension Binding<Double> {
    /// A number the controls show whole. Entering the one they show leaves the fraction behind it alone, and the one shown
    /// when this was read brings that fraction back.
    func whole(shows: @escaping (Double) -> Double = { $0 }) -> Binding<Double> {
        let exact = wrappedValue
        return Binding(get: { shows(wrappedValue.rounded()) }, set: { v in
            if v != shows(wrappedValue.rounded()) { wrappedValue = v == shows(exact.rounded()) ? exact : v }
        })
    }
}
