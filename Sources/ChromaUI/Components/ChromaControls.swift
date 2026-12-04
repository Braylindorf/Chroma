// Small shared controls and modifiers in Aurora's macOS dialect (see docs/architecture/ui.md).
import AppKit
import ChromaCore
import SwiftUI

// MARK: - Focus ring

/// Aurora focus ring: 2pt in the text color, 2pt outside the control.
struct FocusRing: ViewModifier {
    var isFocused: Bool
    var radius: CGFloat
    func body(content: Content) -> some View {
        content.overlay(
            RoundedRectangle(cornerRadius: radius + 2)
                .strokeBorder(Theme.fg, lineWidth: 2)
                .padding(-4)
                .opacity(isFocused ? 1 : 0)
                .allowsHitTesting(false)
        )
    }
}

extension KeyEquivalent {
    /// The Delete key above Return types U+007F. `.delete` is U+0008 and never matches it.
    static let backspace = KeyEquivalent("\u{7F}")
}

extension View {
    func focusRing(_ focused: Bool, radius: CGFloat = Theme.radius) -> some View {
        modifier(FocusRing(isFocused: focused, radius: radius))
    }

    /// Disables a control, or everything in a container, and says why in its help tag (Aurora: disabled controls say why).
    /// SwiftUI shows only the outermost help tag, even an empty one, so the tag is there only with a reason: without one
    /// the controls keep their own. Menu items ignore overlays; they take `disabledMenuItem(because:)`.
    func disabled(because reason: String?) -> some View {
        self.disabled(reason != nil)
            .overlay { if let reason { Color.clear.contentShape(Rectangle()).help(reason).accessibilityHidden(true) } }
            .accessibilityHint(Text(reason ?? ""), isEnabled: reason != nil)
            .transformEnvironment(\.disabledReason) { $0 = $0 ?? reason }
    }
}

extension EnvironmentValues {
    /// Why the controls here are disabled, from the outermost `disabled(because:)` that has a reason: the one whose help
    /// tag shows. A control that is several accessibility elements gives it to each of them.
    @Entry var disabledReason: String?
}

// MARK: - Current modifier keys

/// Modifier keys held during a click (SwiftUI buttons don't report them).
enum ClickModifiers {
    static var flags: NSEvent.ModifierFlags { NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask) }
    static var command: Bool { flags.contains(.command) }
    static var option: Bool { flags.contains(.option) }
    static var shift: Bool { flags.contains(.shift) }
}

// MARK: - Panel layout

/// A titled group inside a panel or dialog. Space does the grouping: no box.
struct PanelSection<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            if let title {
                Text(title).font(Theme.textHeading).foregroundStyle(Theme.fg)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A label/value row for read-only facts (Info, Properties readouts).
/// Equatable so an unchanged row skips its selectable-text overlay update when the panel re-renders.
struct FactRow: View, Equatable {
    var label: String
    var value: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space2) {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
            Spacer(minLength: Theme.space2)
            Text(value).font(Theme.textData).foregroundStyle(Theme.fg).monospacedDigit()
                .textSelection(.enabled)
        }
        .factElement(label, value: value)
    }
}

extension View {
    /// One readable element for a row. Combining its children would leave out selectable text.
    func factElement(_ label: String, value: String) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(label)
            .accessibilityValue(value)
    }
}

/// A quiet one-line message for empty or unavailable states.
struct EmptyNote: View {
    var text: String
    var body: some View {
        Text(text).font(Theme.textBody).foregroundStyle(Theme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// An inline problem message that sits in the place of the thing it's about.
struct InlineError: View {
    var text: String
    var body: some View {
        Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
            .font(Theme.textLabel)
            .foregroundStyle(Theme.danger)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Problem: \(text)")
    }
}

// MARK: - Segmented control

/// Segmented control whose highlight slides to the chosen option (200ms; jumps under reduced motion). Each segment
/// exposes the control's help, or the reason it is disabled.
struct ChromaSegmented<Value: Hashable>: View {
    var options: [(value: Value, label: String)]
    @Binding var selection: Value
    var accessibilityName: String
    private var helpText: String
    @Namespace private var ns
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.disabledReason) private var disabledReason
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ accessibilityName: String, selection: Binding<Value>, options: [(Value, String)]) {
        self.accessibilityName = accessibilityName
        helpText = "Choose the \(accessibilityName.lowercased())"
        self._selection = selection
        self.options = options.map { (value: $0.0, label: $0.1) }
    }

    /// Takes the place of SwiftUI's `help`, which would stop at the control and leave its segments without any.
    func help(_ text: String) -> Self {
        var control = self
        control.helpText = text
        return control
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, opt in
                let on = opt.value == selection
                Text(opt.label)
                    .font(Theme.textButton)
                    .lineLimit(1)
                    .foregroundStyle(isEnabled ? (on ? Theme.fg : Theme.muted) : Theme.muted.opacity(0.7))
                    .padding(.horizontal, Theme.space2)
                    .frame(maxWidth: .infinity, minHeight: Theme.hitMin - 6)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: Theme.radiusSmall)
                                .fill(isEnabled ? Theme.surface : Theme.stage)
                                .shadow(color: .black.opacity(0.12), radius: 1, y: 0.5)
                                .matchedGeometryEffect(id: "seg", in: ns)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { choose(opt.value) }
                    .accessibilityElement()
                    .accessibilityLabel(opt.label)
                    .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { choose(opt.value) }
                    .accessibilityHint(disabledReason ?? helpText)
            }
        }
        .padding(3)
        .frame(minHeight: Theme.hitMin)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
        .focusable(isEnabled)
        .focused($focused)
        .focusEffectDisabled()
        .focusRing(focused)
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityName)
        .help(helpText)
    }

    private func choose(_ v: Value) {
        guard isEnabled else { return }
        withAnimation(reduceMotion ? nil : Theme.ease(Theme.dur2)) { selection = v }
    }
    private func step(_ d: Int) {
        guard let i = options.firstIndex(where: { $0.value == selection }) else { return }
        choose(options[clamp(i + d, 0, options.count - 1)].value)
    }
}

// MARK: - Checkbox

/// Aurora checkbox: 16pt box (macOS density), 4pt corner, the check draws in.
struct ChromaCheckboxStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        return HStack(spacing: Theme.space2) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .fill(on && isEnabled ? Theme.accent : (hovering && isEnabled ? Theme.hoverTint : Theme.surface))
                RoundedRectangle(cornerRadius: Theme.radiusSmall)
                    .strokeBorder(on && isEnabled ? Color.clear : Theme.lineStrong, lineWidth: 1)
                CheckShape()
                    .trim(from: 0, to: on ? 1 : 0)
                    .stroke(isEnabled ? Theme.onAccent : Theme.muted, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                    .padding(3.5)
                    .animation(reduceMotion ? nil : Theme.ease(Theme.dur2), value: on)
            }
            .frame(width: 16, height: 16)
            .focusRing(focused, radius: Theme.radiusSmall)
            configuration.label
                .font(Theme.textBody)
                .foregroundStyle(isEnabled ? Theme.fg : Theme.muted)
        }
        .frame(minHeight: Theme.hitMin)
        .contentShape(Rectangle())
        .onTapGesture { if isEnabled { configuration.isOn.toggle() } }
        .onHover { hovering = $0 }
        .focusable(isEnabled)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.space) { configuration.isOn.toggle(); return .handled }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityAction { configuration.isOn.toggle() }
    }
}

nonisolated private struct CheckShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.midY + r.height * 0.05))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY - r.height * 0.1))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + r.height * 0.12))
        return p
    }
}

extension ToggleStyle where Self == ChromaCheckboxStyle {
    static var chroma: ChromaCheckboxStyle { ChromaCheckboxStyle() }
}

// MARK: - Menu-style picker

/// A compact labelled menu picker: the name stays visible before the value.
struct ChromaMenuPicker<Value: Hashable, Items: View>: View {
    var label: String
    @Binding var selection: Value
    @ViewBuilder var items: Items
    var body: some View {
        LabeledContent {
            Picker(label, selection: $selection) { items }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize(horizontal: false, vertical: true)
        } label: {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
        }
    }
}

// MARK: - Drafts for live edits

/// Holds a local draft of a model value while a control drags, so the control stays live even though
/// the session only publishes structure changes on commit. `apply(value, commit)` pushes each change;
/// `commit` records one history step (skipped when nothing changed).
struct Drafting<Value: Equatable, Content: View>: View {
    var source: Value
    /// What the value belongs to (e.g. a layer id). A change drops any draft, like recreating the view,
    /// without rebuilding the controls.
    var identity: AnyHashable? = nil
    /// Runs as an edit starts, with the value it starts from and the edited one. Something else may have to finish
    /// first and change the source; return its new value and the edit made to that, or nil to go on as is.
    var begin: ((_ before: Value, _ edited: Value) -> (source: Value, edited: Value)?)? = nil
    var apply: (Value, _ commit: Bool) -> Void
    @ViewBuilder var content: (Binding<Value>, _ commit: @escaping () -> Void) -> Content
    @State private var draft: Value?
    @State private var committed: Value?

    var body: some View {
        let binding = Binding<Value>(
            get: { draft ?? source },
            set: { v in
                guard v != (draft ?? source) else { return }
                var v = v
                if committed == nil {
                    let before = draft ?? source
                    let rebased = begin?(before, v)
                    committed = rebased?.source ?? before
                    v = rebased?.edited ?? v
                }
                draft = v
                apply(v, false)
            })
        content(binding) {
            guard let d = draft, let c = committed else { return }
            committed = nil
            // Back where it started: nothing to record, and nothing to hold against a later change from elsewhere.
            if d == c { draft = nil } else { apply(d, true) }
        }
        .onChange(of: source) { _, new in
            // External change (undo, another panel, commit landed): adopt it.
            if committed == nil || new == draft { draft = nil; committed = nil }
        }
        .onChange(of: identity) { _, _ in draft = nil; committed = nil }
    }
}
