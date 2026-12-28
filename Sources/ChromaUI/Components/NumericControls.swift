// Slider, numeric field, scrubbable label and the slider row that combines them. Every control reports live
// changes through its binding and calls `onCommit` once per gesture (release, Return, focus loss, or a pause
// after keyboard steps), so history gets one step per edit.
import AppKit
import ChromaCore
import SwiftUI

/// Maps a slider position (0…1) to a value. `power` gives fine control near the low end.
enum SliderScale: Equatable {
    case linear
    case power(Double)

    func value(at t: Double, in r: ClosedRange<Double>) -> Double {
        let t = clamp(t, 0, 1)
        switch self {
        case .linear: return r.lowerBound + t * (r.upperBound - r.lowerBound)
        case .power(let e): return r.lowerBound + pow(t, e) * (r.upperBound - r.lowerBound)
        }
    }
    func position(of v: Double, in r: ClosedRange<Double>) -> Double {
        let span = r.upperBound - r.lowerBound
        guard span > 0 else { return 0 }
        let t = clamp((v - r.lowerBound) / span, 0, 1)
        switch self {
        case .linear: return t
        case .power(let e): return pow(t, 1 / e)
        }
    }
}

/// Formats numbers for fields: fixed decimals, trailing zeros trimmed.
enum NumberText {
    static func format(_ v: Double, precision: Int) -> String {
        if precision <= 0 { return Int(exactly: v.rounded()).map(String.init) ?? String(format: "%.0f", v) }
        // C rounds halves to even and `quantize` away from zero. A field compares the two, so they have to agree.
        var s = String(format: "%.\(precision)f", quantize(v, precision: precision))
        while s.contains("."), s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        if s == "-0" { s = "0" }
        return s
    }
    static func parse(_ text: String) -> Double? {
        var t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        t = t.replacingOccurrences(of: "−", with: "-")
        while let last = t.last, !(last.isNumber || last == ".") { t.removeLast() }
        t = t.trimmingCharacters(in: .whitespaces)
        return Double(t)
    }
    static func quantize(_ v: Double, precision: Int) -> Double {
        let q = pow(10, Double(max(precision, 0)))
        return (v * q).rounded() / q
    }
}

extension Binding<Double> {
    /// A fraction as a percentage. The percentage shown when this was read sets exactly the fraction behind it, which
    /// multiplying and dividing can miss by the last bit.
    func inPercent() -> Binding<Double> {
        let fraction = wrappedValue
        return Binding(get: { wrappedValue * 100 }, set: { wrappedValue = $0 == fraction * 100 ? fraction : $0 / 100 })
    }
}

// MARK: - Slider

/// Aurora slider: 4pt track, accent fill from the origin, knob grows to 1.3× while held.
/// Keyboard: ←/→ (or ↓/↑) step, ⇧ for 10 steps.
struct ChromaSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var step: Double = 1
    var scale: SliderScale = .linear
    /// Optional gradient drawn in the track (hue, color balance…).
    var track: [Color]? = nil
    /// Drawn in the track instead, left to right (a color channel shown through the document's profile).
    var trackImage: CGImage? = nil
    var accessibilityName: String
    var onEditingChanged: (Bool) -> Void = { _ in }

    @State private var dragging = false
    @State private var hovering = false
    @State private var keyTask: Task<Void, Never>?
    @State private var keyEditing = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let knob: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width - knob, 1)
            let t = scale.position(of: value, in: range)
            let origin = scale.position(of: clamp(0, range.lowerBound, range.upperBound), in: range)
            let x = knob / 2 + CGFloat(t) * w
            let ox = knob / 2 + CGFloat(origin) * w
            ZStack(alignment: .leading) {
                Group {
                    if let trackImage {
                        // Ends where the knob's center stops, so the color under the knob is the one it gives.
                        Image(decorative: trackImage, scale: 1).resizable().interpolation(.medium)
                            .frame(height: 10)
                            .clipShape(Capsule())
                            .overlay(Capsule().strokeBorder(Theme.line, lineWidth: 1))
                    } else if let track {
                        Capsule().fill(LinearGradient(colors: track, startPoint: .leading, endPoint: .trailing))
                            .frame(height: 6)
                            .overlay(Capsule().strokeBorder(Theme.line, lineWidth: 1))
                    } else {
                        Capsule().fill(Theme.lineStrong).frame(height: 4)
                        Capsule().fill(isEnabled ? Theme.accent : Theme.muted.opacity(0.5))
                            .frame(width: abs(x - ox), height: 4)
                            .offset(x: min(x, ox))
                    }
                }
                .padding(.horizontal, trackImage != nil ? knob / 2 : (track == nil ? 0 : knob / 2 - 3))
                Circle()
                    .fill(isEnabled ? Theme.surface : Theme.stage)
                    .overlay(Circle().strokeBorder(hovering || dragging ? Theme.muted : Theme.lineStrong, lineWidth: 1))
                    .shadow(color: .black.opacity(isEnabled ? 0.18 : 0), radius: 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .scaleEffect(dragging && !reduceMotion ? 1.3 : 1)
                    .animation(Theme.ease(Theme.dur1), value: dragging)
                    .focusRing(focused, radius: knob / 2)
                    .offset(x: x - knob / 2)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard isEnabled else { return }
                        if !dragging { dragging = true; onEditingChanged(true) }
                        let nt = Double((g.location.x - knob / 2) / w)
                        value = clamp(scale.value(at: nt, in: range), range.lowerBound, range.upperBound)
                    }
                    .onEnded { _ in
                        guard dragging else { return }
                        dragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 20)
        .onHover { hovering = $0 }
        .focusable(isEnabled)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let up = press.key == .rightArrow || press.key == .upArrow
            nudge((up ? 1 : -1) * (press.modifiers.contains(.shift) ? 10 : 1))
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(NumberText.format(value, precision: 2))
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: nudge(1)
            case .decrement: nudge(-1)
            @unknown default: break
            }
        }
    }

    private func nudge(_ steps: Double) {
        guard isEnabled else { return }
        if !keyEditing { keyEditing = true; onEditingChanged(true) }
        value = clamp(value + steps * step, range.lowerBound, range.upperBound)
        keyTask?.cancel()
        keyTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            keyEditing = false
            onEditingChanged(false)
        }
    }
}

// MARK: - Numeric field

extension EnvironmentValues {
    /// What Escape does in a number field that has nothing to put back. A field handles Escape, so a window that
    /// closes on it sets this too.
    @Entry var numericFieldEscape: (() -> Void)?
}

/// Editable number with a unit inside the field. Errors show inside the field, which keeps its size.
/// ↑/↓ step (⇧ ×10). Typing applies live once the text parses; Return or leaving the field commits.
struct NumericField: View {
    @Binding var value: Double
    var range: ClosedRange<Double>
    var precision: Int = 0
    var unit: String = ""
    var step: Double = 1
    var width: CGFloat = 64
    /// Where the number sits in the field. Trailing (the default) lines up digits in panels; dialogs whose
    /// text fields read left-aligned (File ▸ New) pass `.leading`.
    var alignment: SwiftUI.TextAlignment = .trailing
    /// At `Theme.hitMin` the field takes the size and corners of the menus beside it in File ▸ New.
    var height: CGFloat = 22
    /// False waits for Return or for the person to leave the field, where a number passed on the way to another
    /// (10 in 100) would do harm.
    var appliesWhileTyping = true
    /// What becomes of an entered number, where only some will do (whole pixels, in inches). The field then shows that.
    var snap: ((Double) -> Double)? = nil
    /// True replaces half-entered text when something else changes the number (File ▸ New's templates and canvas).
    /// Otherwise the text would be put back when the person leaves the field.
    var followsOtherChanges = false
    var accessibilityName: String
    var onCommit: () -> Void = {}

    @State private var text = ""
    /// The text the field last put there, and whether a person has changed it since.
    @State private var shown = ""
    @State private var typed = false
    @State private var invalid = false
    /// The field changed the number and hasn't reported the end of that edit.
    @State private var edited = false
    @State private var keyTask: Task<Void, Never>?
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.numericFieldEscape) private var escape

    var body: some View {
        HStack(spacing: 2) {
            if invalid {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.danger)
                    .font(.system(size: 10))
                    .help("Enter a number from \(NumberText.format(range.lowerBound, precision: precision)) to \(NumberText.format(range.upperBound, precision: precision))")
            }
            TextField(accessibilityName, text: $text)
                .textFieldStyle(.plain)
                .font(isTall ? Theme.textBody : Theme.textData)
                .monospacedDigit()
                .multilineTextAlignment(alignment)
                .focused($focused)
                .onSubmit { finish() }
                .onChange(of: text) { _, t in liveParse(t) }
                .accessibilityLabel(accessibilityName)
            if !unit.isEmpty {
                Text(unit).font(Theme.textLabel).foregroundStyle(Theme.muted).fixedSize()
            }
        }
        .padding(.horizontal, isTall ? Theme.space2 : Theme.space1 + 2)
        .frame(width: width, height: height)
        .background(RoundedRectangle(cornerRadius: isTall ? Theme.radius : Theme.radiusSmall).fill(isEnabled ? Theme.stage : Theme.bg))
        .overlay(
            RoundedRectangle(cornerRadius: isTall ? Theme.radius : Theme.radiusSmall)
                .strokeBorder(invalid ? Theme.danger : (focused ? Theme.accent : Theme.line), lineWidth: focused || invalid ? 1.5 : 1)
        )
        .foregroundStyle(isEnabled ? Theme.fg : Theme.muted)
        .onAppear { show(value) }
        .onChange(of: value) { _, v in if !focused || isUntouched || (followsOtherChanges && !isEntered(v)) { show(v) } }
        .onChange(of: focused) { _, f in if !f { finish() } }
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            stepBy((press.key == .upArrow ? 1 : -1) * (press.modifiers.contains(.shift) ? 10 : 1))
            return .handled
        }
        .onExitCommand {
            if text == NumberText.format(value, precision: precision), !invalid { escape?(); return }
            show(value)
        }
        .accessibilityValue("\(text) \(unit)")
    }

    private func show(_ v: Double) {
        shown = NumberText.format(v, precision: precision)
        text = shown
        typed = false
        invalid = false
    }

    private var isUntouched: Bool { !typed && text == shown }

    /// Whether the text being typed already says `v`.
    private func isEntered(_ v: Double) -> Bool {
        NumberText.parse(text).map { NumberText.quantize($0, precision: precision) } == v
    }

    private var isTall: Bool { height >= Theme.hitMin }

    private func liveParse(_ t: String) {
        // The text also changes when the field shows a number set elsewhere, which can be finer than its text.
        if t != shown { typed = true }
        guard typed, focused, appliesWhileTyping else { return }
        if let v = NumberText.parse(t), range.contains(v) {
            invalid = false
            let q = entered(v)
            if q != value { write(q) }
        }
        // A bad value is reported when the person leaves the field; once shown, it clears as they fix it.
    }

    private func entered(_ v: Double) -> Double {
        let q = NumberText.quantize(v, precision: precision)
        return q == value ? q : snap?(q) ?? q
    }

    private func finish() {
        if isUntouched {
            // Something else may have changed the number since the field showed it.
            show(value)
            endEdit()
        } else if let v = NumberText.parse(text) {
            let q = entered(clamp(v, range.lowerBound, range.upperBound))
            if q != value { write(q) }
            show(q)
            endEdit()
        } else {
            invalid = true
        }
    }

    private func stepBy(_ steps: Double) {
        let base = NumberText.parse(text) ?? value
        let v = entered(clamp(base + steps * step, range.lowerBound, range.upperBound))
        write(v)
        show(v)
        keyTask?.cancel()
        keyTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            endEdit()
        }
    }

    private func write(_ v: Double) {
        value = v
        edited = true
    }

    private func endEdit() {
        keyTask?.cancel()
        guard edited else { return }
        edited = false
        onCommit()
    }
}

// MARK: - Scrubbable label

/// A label you can drag left/right to change its value (cursor shows ↔). Commits on release. A drag that comes back to the
/// number it started from puts back the exact value, which can be finer than the number.
struct ScrubLabel: View {
    var title: String
    /// What the help tag calls it, when the title is only a letter.
    var name: String?
    @Binding var value: Double
    var range: ClosedRange<Double>
    /// Value change per point dragged.
    var perPoint: Double
    var precision: Int
    var onCommit: () -> Void = {}
    /// The value a drag started from, with the binding it was read through: one that rounds or converts still knows the
    /// value behind that number.
    @State private var start: (value: Double, binding: Binding<Double>)?
    @State private var changed = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Text(title)
            .font(Theme.textLabel)
            .foregroundStyle(isEnabled ? (hovering || start != nil ? Theme.fg : Theme.muted) : Theme.muted.opacity(0.7))
            .lineLimit(1)
            .contentShape(Rectangle())
            .onHover { h in
                let now = h && isEnabled
                if now && !hovering { NSCursor.resizeLeftRight.push() } else if !now && hovering { NSCursor.pop() }
                hovering = now
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { g in
                        guard isEnabled else { return }
                        let start = start ?? (value, $value)
                        self.start = start
                        let fine = NSEvent.modifierFlags.contains(.option) ? 0.1 : (NSEvent.modifierFlags.contains(.shift) ? 10 : 1)
                        let v = number(start.value + Double(g.translation.width) * perPoint * fine)
                        if v != number(start.value) {
                            changed = true
                            if v != value { value = v }
                        } else if changed, value != start.value {
                            start.binding.wrappedValue = start.value
                        }
                    }
                    .onEnded { _ in
                        guard start != nil else { return }
                        start = nil
                        guard changed else { return }
                        changed = false
                        onCommit()
                    }
            )
            .help("Drag to change \(name ?? title.lowercased()). ⇧ for bigger steps, ⌥ for finer.")
    }

    private func number(_ v: Double) -> Double {
        NumberText.quantize(clamp(v, range.lowerBound, range.upperBound), precision: precision)
    }
}

// MARK: - Slider row

/// Label (drag to scrub) and numeric field on one line, slider underneath.
/// The binding receives every live value; `onCommit` fires once when an edit finishes.
struct NumericSliderRow: View {
    var label: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var precision: Int = 0
    var unit: String = ""
    var step: Double? = nil
    var scale: SliderScale = .linear
    var track: [Color]? = nil
    var fieldWidth: CGFloat = 64
    /// What the value does, for the slider and the field.
    var help = ""
    var accessibilityName: String? = nil
    var onCommit: () -> Void = {}

    var body: some View {
        let s = step ?? pow(10, -Double(precision))
        let quantized = Binding<Double>(
            get: { value },
            set: { value = NumberText.quantize($0, precision: precision) })
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                ScrubLabel(title: label, value: $value, range: range,
                           perPoint: max((range.upperBound - range.lowerBound) / 300, s), precision: precision, onCommit: onCommit)
                Spacer(minLength: Theme.space2)
                NumericField(value: quantized, range: range, precision: precision, unit: unit, step: s,
                             width: fieldWidth, accessibilityName: accessibilityName ?? label, onCommit: onCommit)
                    .help(help)
            }
            ChromaSlider(value: quantized, range: range, step: s, scale: scale, track: track,
                         accessibilityName: accessibilityName ?? label) { editing in if !editing { onCommit() } }
                .help(help)
        }
        .accessibilityElement(children: .contain)
    }
}

extension NumericSliderRow {
    /// Float-backed convenience (model parameters are Float).
    init(label: String, float: Binding<Float>, range: ClosedRange<Double>, precision: Int = 0, unit: String = "",
         step: Double? = nil, scale: SliderScale = .linear, track: [Color]? = nil, onCommit: @escaping () -> Void = {}) {
        self.init(label: label, value: Binding(get: { Double(float.wrappedValue) }, set: { float.wrappedValue = Float($0) }),
                  range: range, precision: precision, unit: unit, step: step, scale: scale, track: track, onCommit: onCommit)
    }
    /// Int-backed convenience.
    init(label: String, int: Binding<Int>, range: ClosedRange<Int>, unit: String = "", scale: SliderScale = .linear,
         help: String = "", onCommit: @escaping () -> Void = {}) {
        self.init(label: label, value: Binding(get: { Double(int.wrappedValue) }, set: { int.wrappedValue = Int($0.rounded()) }),
                  range: Double(range.lowerBound)...Double(range.upperBound), precision: 0, unit: unit, scale: scale, help: help, onCommit: onCommit)
    }
}

/// A labelled numeric field without a slider (dialogs: width, height, resolution).
struct LabeledNumberField: View {
    var label: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var precision: Int = 0
    var unit: String = ""
    var width: CGFloat = 96
    /// Less than 72 lets the label give up room in a narrow panel.
    var minLabelWidth: CGFloat = 72
    var help = ""
    var onCommit: () -> Void = {}
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space2) {
            ScrubLabel(title: label, value: $value, range: range,
                       perPoint: precision > 0 ? pow(10, -Double(precision)) : 1, precision: precision, onCommit: onCommit)
                .frame(minWidth: minLabelWidth, maxWidth: minLabelWidth < 72 ? 72 : nil, alignment: .leading)
            NumericField(value: $value, range: range, precision: precision, unit: unit,
                         step: precision > 0 ? pow(10, -Double(precision)) : 1, width: width, accessibilityName: label, onCommit: onCommit)
                .help(help)
        }
    }
}
