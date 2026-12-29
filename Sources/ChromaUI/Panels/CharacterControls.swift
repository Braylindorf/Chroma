// The Character controls of Properties. Each shows the value its letters share, or that they are mixed, and sets it for
// all of them.
import AppKit
import ChromaCore
import SwiftUI

/// Label (drag to scrub) and number field on one line, with a slider underneath when it has a scale.
struct CharacterNumberRow: View {
    var label: String
    /// Nil: mixed.
    var value: Double?
    /// Where a drag or a step starts from when mixed.
    var first: Double
    var range: ClosedRange<Double>
    var precision = 0
    var unit: String
    var perPoint: Double
    var slider: SliderScale?
    var help: String
    var set: (Double) -> Void
    var onCommit: () -> Void

    var body: some View {
        let help = value == nil ? "Mixed. Enter a number to set them all." : help
        let exact = Binding(get: { value ?? first }, set: { set($0) })
        let number = Binding(get: { value ?? first }, set: { set(NumberText.quantize($0, precision: precision)) })
        let step = pow(10, -Double(precision))
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                ScrubLabel(title: label, value: exact, range: range, perPoint: perPoint, precision: precision, onCommit: onCommit)
                Spacer(minLength: Theme.space2)
                CharacterNumberField(label: label, value: value, first: first, range: range, precision: precision, unit: unit,
                                     step: step, set: set, onCommit: onCommit)
                    .help(help)
            }
            if let slider {
                ChromaSlider(value: number, range: range, step: step, scale: slider, accessibilityName: label) { if !$0 { onCommit() } }
                    .accessibilityValue(value.map { NumberText.format($0, precision: 2) } ?? "Mixed")
                    .help(help)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// A number field that is empty when mixed. It applies each number as it is typed, kept to its range, and nothing on
/// leaving: a click that takes the keyboard away may already have selected other letters, which `value` then belongs to.
private struct CharacterNumberField: View {
    var label: String
    var value: Double?
    var first: Double
    var range: ClosedRange<Double>
    var precision: Int
    var unit: String
    var step: Double
    var set: (Double) -> Void
    var onCommit: () -> Void

    @State private var text = ""
    @State private var keyTask: Task<Void, Never>?
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled

    private var shown: String { value.map { NumberText.format($0, precision: precision) } ?? "" }

    var body: some View {
        HStack(spacing: 2) {
            // A title would show in the empty field.
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(Theme.textData)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .onSubmit {
                    // From the digits themselves: a new text applies, and `value` can still be the one before them.
                    if let v = entered { text = NumberText.format(v, precision: precision) }
                    onCommit()
                }
                .onChange(of: text) { _, _ in if focused, let v = entered { set(v) } }
                .accessibilityLabel(label)
                .accessibilityValue(value == nil ? "Mixed" : "\(text) \(unit)")
            Text(unit).font(Theme.textLabel).foregroundStyle(Theme.muted).fixedSize()
        }
        .padding(.horizontal, Theme.space1 + 2)
        .frame(width: 64, height: 22)
        .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(isEnabled ? Theme.stage : Theme.bg))
        .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall)
            .strokeBorder(focused ? Theme.accent : Theme.line, lineWidth: focused ? 1.5 : 1))
        .foregroundStyle(isEnabled ? Theme.fg : Theme.muted)
        .onAppear { text = shown }
        .onChange(of: shown) { _, s in if !focused { text = s } }
        .onChange(of: focused) { _, f in if !f { text = shown; onCommit() } }
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            stepBy((press.key == .upArrow ? 1 : -1) * (press.modifiers.contains(.shift) ? 10 : 1))
            return .handled
        }
    }

    /// The number in the field, kept to the range. Nil: there is none.
    private var entered: Double? {
        NumberText.parse(text).map { NumberText.quantize(clamp($0, range.lowerBound, range.upperBound), precision: precision) }
    }

    private func stepBy(_ steps: Double) {
        let v = clamp((NumberText.parse(text) ?? value ?? first) + steps * step, range.lowerBound, range.upperBound)
        // The new digits apply as typed ones do.
        text = NumberText.format(v, precision: precision)
        keyTask?.cancel()
        keyTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { onCommit() }
        }
    }
}

/// A checkbox with a dash when mixed. Pressing it then turns it on for all.
struct CharacterToggle: View {
    var label: String
    /// Nil: mixed.
    var isOn: Bool?
    var help: String
    var set: (Bool) -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Toggle(label, isOn: Binding(get: { isOn ?? false }, set: { set($0) }))
            .toggleStyle(.chroma)
            .overlay(alignment: .leading) {
                if isOn == nil {
                    RoundedRectangle(cornerRadius: Theme.radiusSmall)
                        .fill(isEnabled ? Theme.accent : Theme.lineStrong)
                        .overlay { Capsule().fill(isEnabled ? Theme.onAccent : Theme.muted).frame(width: 8, height: 1.75) }
                        .frame(width: 16, height: 16)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .help(isOn == nil ? "Mixed. Click to turn it on for all." : help)
            .accessibilityValue(isOn.map { $0 ? "On" : "Off" } ?? "Mixed")
    }
}

/// Label and color well on one line. A picker opened for some letters leaves others alone, should they be selected
/// before it has closed.
struct CharacterColorRow: View {
    /// Nil: mixed.
    var color: RGBA?
    var first: RGBA
    /// What the picker is for, asked as it opens.
    var target: () -> EditedTypeTarget?
    var set: (RGBA, EditedTypeTarget?) -> Void
    var onCommit: () -> Void
    @State private var isOpen = false
    @State private var opened: EditedTypeTarget?

    var body: some View {
        HStack {
            Text("Color").font(Theme.textLabel).foregroundStyle(Theme.muted)
            Spacer()
            if color == nil { Text("Mixed").font(Theme.textLabel).foregroundStyle(Theme.muted).accessibilityHidden(true) }
            ColorWell(label: "Color", color: Binding(get: { color ?? first }, set: { set($0, opened) }), editsStoredColor: true,
                      isPresented: Binding(get: { isOpen }, set: { open in
                          if open { opened = target() }
                          isOpen = open
                      }), onCommit: onCommit)
                // The picker passes over the color it already shows, which a mixed selection doesn't all have.
                .onSubmit { if color == nil { set(first, opened); onCommit() } }
                .overlay {
                    if color == nil {
                        RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage)
                            .overlay { Capsule().fill(Theme.muted).frame(width: 10, height: 1.75) }
                            .overlay { RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.line, lineWidth: 1) }
                            .frame(width: 40, height: 22)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .help(color == nil ? "Mixed colors. Click to choose one for all." : "Text color. Click to change.")
                .accessibilityValue(color.map(colorDescription) ?? "Mixed")
        }
    }
}
