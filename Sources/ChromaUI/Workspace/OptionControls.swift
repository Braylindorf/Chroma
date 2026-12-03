// Compact controls for the options bar: scrub-able numeric fields, toggles, menus and segmented choices. All
// keep their size across states and show keyboard focus.
import AppKit
import SwiftUI

/// A numeric field whose label scrubs the value when dragged sideways (Shift = coarser, ⌥ = one step
/// per point), and accepts typed values. ↑/↓ step the value while the field has focus.
struct ScrubField: View {
    let label: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    /// Displayed value = stored value × `scale` (e.g. 100 for 0…1 percentages).
    var scale: Double = 1
    var unit: String = ""
    var precision: Int = 0
    var help: String
    var commitsOnDragEnd = false
    var fieldWidth = OptionMetrics.fieldWidth

    @State private var text = ""
    /// Whether the person has typed since the last number was applied.
    @State private var typed = false
    @State private var dragStart: Double?
    @FocusState private var focused: Bool

    private var displayRange: ClosedRange<Double> { range.lowerBound * scale...range.upperBound * scale }
    private var step: Double { precision == 0 ? 1 : pow(10, -Double(precision)) }

    var body: some View {
        HStack(spacing: Theme.space1) {
            Text(label)
                .font(Theme.textLabel)
                .foregroundStyle(Theme.muted)
                .frame(minHeight: OptionMetrics.height)
                .contentShape(Rectangle())
                .pointerStyle(.columnResize)
                .gesture(scrub)
                .accessibilityHidden(true)
            TextField(label, text: $text)
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(Theme.textData)
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .onSubmit { commitText(); CanvasFocus.restore() }
                .onKeyPress(.upArrow) { nudge(+1); return .handled }
                .onKeyPress(.downArrow) { nudge(-1); return .handled }
                .padding(.horizontal, Theme.space1)
                .frame(width: fieldWidth, height: OptionMetrics.height - 4)
                .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .strokeBorder(focused ? Theme.accent : Theme.line, lineWidth: focused ? 2 : 1))
                .accessibilityLabel(label)
                .accessibilityValue(format(value) + unit)
                .accessibilityAdjustableAction { dir in nudge(dir == .increment ? 1 : -1) }
            if !unit.isEmpty {
                Text(unit).font(Theme.textLabel).foregroundStyle(Theme.muted)
            }
        }
        .help(help)
        .onAppear { text = format(value) }
        .onChange(of: value) { _, v in if !focused { text = format(v) } }
        .onChange(of: text) { _, t in if focused, t != format(value) { typed = true } }
        .onChange(of: focused) { _, f in if !f { commitText() } }
        // The field went before it was left, with what it edits. The number was for that.
        .onDisappear { if typed { commitText() } }
    }

    private var scrub: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { g in
                if dragStart == nil { dragStart = value * scale }
                let span = displayRange.upperBound - displayRange.lowerBound
                // ~300 pt covers the whole range, never finer than one display step per point.
                var perPoint = max(span / 300, step)
                if NSEvent.modifierFlags.contains(.shift) { perPoint *= 10 }
                if NSEvent.modifierFlags.contains(.option) { perPoint = step }
                let v = (dragStart ?? 0) + Double(g.translation.width) * perPoint
                if commitsOnDragEnd {
                    text = format(bounded(v) / scale)
                } else {
                    set(display: v)
                }
            }
            .onEnded { _ in
                if commitsOnDragEnd, let v = Double(text) { set(display: v) }
                dragStart = nil
            }
    }

    private func nudge(_ dir: Double) {
        let mult = NSEvent.modifierFlags.contains(.shift) ? 10.0 : 1
        set(display: value * scale + dir * step * mult)
    }

    private func set(display v: Double) {
        value = bounded(v) / scale
        text = format(value)
    }

    private func bounded(_ v: Double) -> Double {
        let rounded = (v / step).rounded() * step
        return min(max(rounded, displayRange.lowerBound), displayRange.upperBound)
    }

    private func commitText() {
        typed = false
        let cleaned = text.replacingOccurrences(of: unit, with: "").trimmingCharacters(in: .whitespaces)
        if let v = Double(cleaned), v.isFinite { set(display: v) } else { text = format(value) }
    }

    private func format(_ v: Double) -> String {
        String(format: "%.\(precision)f", v * scale)
    }
}

/// Integer convenience over `ScrubField`.
struct IntScrubField: View {
    let label: String
    @Binding var value: Int
    var range: ClosedRange<Int>
    var unit: String = ""
    var help: String
    var commitsOnDragEnd = false
    var body: some View {
        ScrubField(label: label,
                   value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }),
                   range: Double(range.lowerBound)...Double(range.upperBound), unit: unit, help: help, commitsOnDragEnd: commitsOnDragEnd)
    }
}

/// A checkbox-style toggle with a short label.
struct OptionToggle: View {
    let title: String
    @Binding var isOn: Bool
    var help: String
    var body: some View {
        Toggle(title, isOn: $isOn)
            .toggleStyle(.checkbox)
            .font(Theme.textLabel)
            .foregroundStyle(Theme.fg)
            .controlSize(.small)
            .help(help)
    }
}

/// An icon toggle button (pressure toggles, airbrush).
struct OptionIconToggle: View {
    let symbol: String
    let title: String
    @Binding var isOn: Bool
    var help: String
    var body: some View {
        Button { isOn.toggle() } label: {
            Image(systemName: symbol).font(.system(size: 13))
        }
        .buttonStyle(ChromaIconButtonStyle(isSelected: isOn, size: OptionMetrics.height))
        .help(help + (isOn ? " (on)" : " (off)"))
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A labelled pop-up menu.
struct OptionMenu<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    var sections: [[Value]]? = nil
    var reason: ((Value) -> String?)? = nil
    var help: String
    var width: CGFloat = 110

    var body: some View {
        HStack(spacing: Theme.space1) {
            if !label.isEmpty { Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted) }
            Picker(label, selection: $selection) {
                if let sections {
                    ForEach(Array(sections.enumerated()), id: \.offset) { i, section in
                        if i > 0 { Divider() }
                        ForEach(section, id: \.self) { optionLabel($0).tag($0) }
                    }
                } else {
                    ForEach(options, id: \.self) { optionLabel($0).tag($0) }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: width)
        }
        .help(help)
    }

    @ViewBuilder private func optionLabel(_ value: Value) -> some View {
        if let reason = reason?(value) {
            Text(title(value)).disabledMenuItem(because: reason)
        } else {
            Text(title(value))
        }
    }
}

/// A row of icon choices (selection mode, alignment, gradient style).
struct OptionSegments<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let symbol: (Value) -> String
    let title: (Value) -> String
    var help: String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { v in
                Button { selection = v } label: { Image(systemName: symbol(v)).font(.system(size: 12)) }
                    .buttonStyle(ChromaIconButtonStyle(isSelected: selection == v, size: OptionMetrics.height))
                    .help(title(v))
                    .accessibilityLabel(title(v))
                    .accessibilityAddTraits(selection == v ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(help)
    }
}

/// A thin vertical separator between option clusters.
struct OptionDivider: View {
    var body: some View {
        Rectangle().fill(Theme.line).frame(width: 1, height: OptionMetrics.height - 4).padding(.horizontal, Theme.space1)
    }
}
