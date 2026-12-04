// Options-bar controls for the annotation-family tools, bound to `session.options` and to the Ruler's and
// Slice Select's observable state (written per gesture, never per event).
import ChromaCore
import ChromaTools
import SwiftUI

struct AnnotationFamilyControls: View {
    let tool: ToolID
    @Environment(EditorSession.self) private var session

    var body: some View {
        switch tool {
        case .colorSampler:
            SampleSizeMenu()
            SampleAllLayersToggle()
            OptionDivider()
            Button("Clear All") { session.clearColorSamplers() }
                .buttonStyle(OptionButtonStyle())
                .help("Delete every color sampler")
                .disabled(because: session.snapshot.colorSamplers.isEmpty ? "There are no color samplers." : nil)
        case .ruler:
            RulerControls()
        case .slice:
            SliceStyleControls()
        case .sliceSelect:
            SliceSelectControls()
        default:
            EmptyView()
        }
    }
}

struct SampleAllLayersToggle: View {
    var disabledReason: String?
    @Environment(EditorSession.self) private var session

    var body: some View {
        let sampleAllLayers = Binding(get: { session.options.paint.eyedropperSampleAllLayers },
                                      set: { session.options.paint.eyedropperSampleAllLayers = $0 })
        OptionToggle(title: "Sample All Layers",
                     isOn: disabledReason == nil ? sampleAllLayers : .constant(false),
                     help: disabledReason ?? "Sample the merged image instead of the active layer")
            .disabled(because: disabledReason)
    }
}

/// Sample Size for the Eyedropper and Color Sampler: one setting.
struct SampleSizeMenu: View {
    static let sizes = [1, 3, 5, 11, 31, 51, 101]
    @Environment(EditorSession.self) private var session

    var body: some View {
        let session = session
        OptionMenu(label: "Sample Size",
                   selection: Binding(get: { session.options.paint.eyedropperSampleSize },
                                      set: { session.options.paint.eyedropperSampleSize = $0 }),
                   options: Self.sizes, title: { $0 == 1 ? "Point Sample" : "\($0) by \($0) Average" },
                   help: "Area averaged for each sample", width: 140)
    }
}

/// A read-only measurement in the options bar ("W 120 px").
private struct OptionReadout: View {
    let label: String
    let value: String
    var body: some View {
        HStack(spacing: Theme.space1) {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
            Text(value).font(Theme.textData).foregroundStyle(Theme.fg).monospacedDigit()
                .frame(minWidth: 56, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct RulerControls: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let line = session.rulerTool?.readout.measurement
        let size = session.layerRows.document.size
        let diagonal = Int(Double(size.width * size.width + size.height * size.height).squareRoot())
        Group {
            OptionReadout(label: "X", value: line.map { length(Double($0.start.x), reference: size.width) } ?? "–")
            OptionReadout(label: "Y", value: line.map { length(Double($0.start.y), reference: size.height) } ?? "–")
            OptionReadout(label: "W", value: line.map { length($0.width, reference: size.width) } ?? "–")
            OptionReadout(label: "H", value: line.map { length($0.height, reference: size.height) } ?? "–")
            OptionReadout(label: "A", value: line.map { $0.angle.formatted(.number.precision(.fractionLength(1))) + "°" } ?? "–")
            OptionReadout(label: "L1", value: line.map { length($0.length, reference: diagonal) } ?? "–")
        }
        .help("The ruler's start (X, Y), extent (W, H), angle (A) and length (L1) in the ruler units")
        OptionDivider()
        let reason = session.straightenLayerUnavailableReason
        Button("Straighten Layer") { session.straightenActiveLayer() }
            .buttonStyle(OptionButtonStyle())
            .disabled(because: reason)
            .help(reason ?? "Rotate the active layer so the measured line is level")
        Button("Clear") { session.clearRuler() }
            .buttonStyle(OptionButtonStyle())
            .help("Remove the ruler line")
            .disabled(because: line == nil ? "There is no ruler line." : nil)
    }

    /// A document distance in the ruler unit (percent of `reference` pixels for Percent).
    private func length(_ px: Double, reference: Int) -> String {
        let unit = CanvasPreferences.shared.rulerUnit
        let value = unit.fromPixels(px, resolution: session.layerRows.document.resolution, reference: Double(reference))
        return value.formatted(.number.precision(.fractionLength(unit.precision))) + " " + unit.suffix
    }
}

private struct SliceStyleControls: View {
    @Environment(EditorSession.self) private var session

    private func bind<T>(_ kp: WritableKeyPath<AnnotationOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options.annotation[keyPath: kp] }, set: { session.options.annotation[keyPath: kp] = $0 })
    }

    var body: some View {
        OptionMenu(label: "Style", selection: bind(\.sliceStyle), options: SliceStyle.allCases, title: \.displayName,
                   help: "Constrain the new slice's shape", width: 150)
        switch session.options.annotation.sliceStyle {
        case .normal:
            EmptyView()
        case .fixedRatio:
            ScrubField(label: "W", value: bind(\.sliceWidth), range: 0.001...30000, precision: 2, help: "Width part of the ratio")
            ScrubField(label: "H", value: bind(\.sliceHeight), range: 0.001...30000, precision: 2, help: "Height part of the ratio")
        case .fixedSize:
            ScrubField(label: "W", value: bind(\.sliceFixedWidth), range: 1...30000, unit: "px", help: "Slice width")
            ScrubField(label: "H", value: bind(\.sliceFixedHeight), range: 1...30000, unit: "px", help: "Slice height")
        }
    }
}

private struct SliceSelectControls: View {
    @Environment(EditorSession.self) private var session
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let session = session
        let selection = session.sliceSelectTool?.selection
        let slice = session.selectedSlice
        let numbers = Slice.numbers(session.snapshot.slices)
        let none = slice == nil ? "Click a slice to select it." : nil
        Button("Delete") { if let slice { session.deleteSlice(slice.id) } }
            .buttonStyle(OptionButtonStyle())
            .help("Delete the selected slice (Delete)")
            .disabled(because: none)
        OptionDivider()
        HStack(spacing: Theme.space1) {
            Text("Name").font(Theme.textLabel).foregroundStyle(Theme.muted)
            TextField("Name", text: $name, prompt: Text(slice.map { Slice.defaultName(numbers[$0.id] ?? 0) } ?? ""))
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(Theme.textData)
                .focused($nameFocused)
                .onSubmit { commitName(); CanvasFocus.restore() }
                .padding(.horizontal, Theme.space1)
                .frame(width: 140, height: OptionMetrics.height - 4)
                .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .strokeBorder(nameFocused ? Theme.accent : Theme.line, lineWidth: nameFocused ? 2 : 1))
                .disabled(slice == nil)
                .accessibilityLabel("Slice name")
        }
        .help(none ?? "The name Export Slices gives this slice's file (empty: its number)")
        if let slice {
            edge("X", slice) { $0.x = $1 }
            edge("Y", slice) { $0.y = $1 }
            edge("W", slice) { $0.width = $1 }
            edge("H", slice) { $0.height = $1 }
        }
        Color.clear.frame(width: 0, height: 0)
            .onAppear { name = slice?.name ?? "" }
            .onChange(of: slice?.id) { _, _ in name = slice?.name ?? "" }
            .onChange(of: slice?.name) { _, value in if !nameFocused { name = value ?? "" } }
            .onChange(of: nameFocused) { _, focused in if !focused { commitName() } }
            .onChange(of: selection?.nameEditRequest) { _, _ in if slice != nil { nameFocused = true } }
    }

    /// An editable bound of the selected slice; each change is one history step.
    private func edge(_ label: String, _ slice: Slice, _ set: @escaping (inout IntRect, Int) -> Void) -> some View {
        let session = session
        let r = slice.rect
        let value: Int = switch label { case "X": r.x; case "Y": r.y; case "W": r.width; default: r.height }
        let isSize = label == "W" || label == "H"
        return IntScrubField(label: label, value: Binding(get: { value }, set: { v in
            var next = r
            set(&next, v)
            session.setSliceRect(slice.id, next)
        }), range: isSize ? 1...30000 : 0...30000, unit: "px", help: "The selected slice's \(isSize ? "size" : "position")")
    }

    private func commitName() {
        guard let slice = session.selectedSlice else { return }
        session.renameSlice(slice.id, to: name)
    }
}
