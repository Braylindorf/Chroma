// Layer ▸ Layer Style…: effect list on the left, the selected effect's settings on the right, live on the
// canvas. OK records one "Layer Style" history step; Cancel, or going away without a button, restores.
import ChromaCore
import SwiftUI

struct LayerStyleDialog: View {
    @State private var editor: LayerStyleEditor
    @Environment(\.closeDialog) private var close

    init(session: EditorSession, layerID: LayerID) {
        // Peek at the route; `start()` (on appear) consumes it. Re-created views keep the first editor.
        _editor = State(initialValue: LayerStyleEditor(session: session, layerID: layerID,
                                                       route: LayerStyleRouting.pending[session.id]))
    }

    static let listWidth: CGFloat = 196
    static let bodyHeight: CGFloat = 520

    var body: some View {
        DialogFrame(title: "Layer Style", okDisabledReason: editor.layerExists ? nil : "That layer no longer exists.",
                    width: 760, onOK: ok, onCancel: cancel) {
            if editor.layerExists {
                HStack(alignment: .top, spacing: Theme.space4) {
                    LayerStyleEffectList(editor: editor)
                        .frame(width: Self.listWidth)
                    LayerStylePane(editor: editor)
                        .frame(maxWidth: .infinity)
                }
                .frame(height: Self.bodyHeight)
            } else {
                InlineError(text: "That layer no longer exists.")
            }
        } accessory: {
            Toggle("Preview", isOn: $editor.preview)
                .toggleStyle(.chroma)
                .help("Show the layer with these settings while the dialog is open")
                .disabled(because: editor.layerExists ? nil : "That layer no longer exists.")
        }
        .onAppear { editor.start() }
        .onDisappear { editor.cancel() }
    }

    private func ok() { editor.commit(); close() }
    private func cancel() { editor.cancel(); close() }
}

// MARK: - Effect list

/// Blending Options and the effects. One focus stop: ↑/↓ move, Space switches the selected effect.
struct LayerStyleEffectList: View {
    @Bindable var editor: LayerStyleEditor
    @FocusState private var focused: Bool

    var body: some View {
        let reasons = editor.reasons, page = editor.page(given: reasons)
        VStack(alignment: .leading, spacing: 0) {
            EffectListRow(title: LayerStylePage.blending.title, checkbox: nil,
                          isSelected: page == .blending) { editor.page = .blending }
            Rectangle().fill(Theme.line).frame(height: 1)
                .padding(.vertical, Theme.space1)
                .padding(.horizontal, Theme.space2)
            ForEach(LayerEffectKind.allCases) { k in
                EffectListRow(title: k.displayName,
                              checkbox: Binding(get: { editor.isEnabled(k) }, set: { on in
                                  editor.setEnabled(k, on)
                                  if on { editor.page = .effect(k) }
                              }),
                              isSelected: page == .effect(k)) { editor.page = .effect(k) }
                    .disabled(because: editor.problem(with: k, given: reasons))
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.space1)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .focusRing(focused)
        .onKeyPress(keys: [.upArrow, .downArrow, .space]) { press in
            switch press.key {
            case .upArrow: editor.movePage(by: -1)
            case .downArrow: editor.movePage(by: 1)
            default: editor.toggleSelected()
            }
            return .handled
        }
        .onAppear { focused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Effects")
    }
}

private struct EffectListRow: View {
    var title: String
    /// nil for Blending Options, which has no switch.
    var checkbox: Binding<Bool>?
    var isSelected: Bool
    var select: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: Theme.space2) {
            if let checkbox {
                EffectCheckbox(isOn: checkbox, name: title)
            } else {
                Color.clear.frame(width: 24, height: 16)
            }
            Text(title)
                .font(isSelected ? Theme.textHeading : Theme.textBody)
                .foregroundStyle(isEnabled ? Theme.fg : Theme.muted)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight + 4)
        .background(RoundedRectangle(cornerRadius: Theme.radiusSmall)
            .fill(isSelected ? Theme.selectedTint : (hovering && isEnabled ? Theme.hoverTint : .clear)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if isEnabled { select() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select() }
    }
}

/// The list's checkbox: same drawing as `ChromaCheckboxStyle`, but not a focus stop of its own
/// (the list is one stop; Space toggles the selected row).
private struct EffectCheckbox: View {
    @Binding var isOn: Bool
    var name: String
    @State private var hovering = false
    @Environment(\.disabledReason) private var disabledReason

    var body: some View {
        Toggle(name, isOn: $isOn)
            .toggleStyle(ListCheckboxStyle(hovering: hovering))
            .labelsHidden()
            .onHover { hovering = $0 }
            .accessibilityLabel(name)
            .help(disabledReason ?? (isOn ? "Turn \(name) off" : "Turn \(name) on"))
    }
}

private struct ListCheckboxStyle: ToggleStyle {
    var hovering: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        return ZStack {
            RoundedRectangle(cornerRadius: Theme.radiusSmall)
                .fill(on && isEnabled ? Theme.accent : (hovering && isEnabled ? Theme.hoverTint : Theme.surface))
            RoundedRectangle(cornerRadius: Theme.radiusSmall)
                .strokeBorder(on && isEnabled ? Color.clear : Theme.lineStrong, lineWidth: 1)
            ListCheckShape()
                .trim(from: 0, to: on ? 1 : 0)
                .stroke(isEnabled ? Theme.onAccent : Theme.muted, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                .padding(3.5)
                .animation(reduceMotion ? nil : Theme.ease(Theme.dur2), value: on)
        }
        .frame(width: 16, height: 16)
        .frame(width: 24, height: Theme.hitMin)   // hit area wider than the drawn box
        .contentShape(Rectangle())
        .onTapGesture { if isEnabled { configuration.isOn.toggle() } }
        .accessibilityElement()
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityAction { if isEnabled { configuration.isOn.toggle() } }
    }
}

nonisolated private struct ListCheckShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.midY + r.height * 0.05))
        p.addLine(to: CGPoint(x: r.minX + r.width * 0.36, y: r.maxY - r.height * 0.1))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + r.height * 0.12))
        return p
    }
}

// MARK: - Settings pane

struct LayerStylePane: View {
    @Bindable var editor: LayerStyleEditor

    var body: some View {
        let reasons = editor.reasons, page = editor.page(given: reasons)
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.space4) {
                    Text(page.title).font(Theme.textHeading).foregroundStyle(Theme.fg)
                        .accessibilityAddTraits(.isHeader)
                    switch page {
                    case .blending: BlendingOptionsEditor(editor: editor)
                    case .effect(let k): EffectSettingsEditor(editor: editor, kind: k)
                    }
                }
                .padding(.trailing, Theme.space3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(page)
            }
            .scrollIndicators(.automatic)
            if case .effect(let k) = page {
                Rectangle().fill(Theme.line).frame(height: 1)
                HStack(spacing: Theme.space2) {
                    Button("Make Default") { editor.makeDefault(k) }
                        .buttonStyle(ChromaButtonStyle(.ghost))
                        .help("New \(k.displayName) effects start with these settings")
                    Button("Reset to Default") { editor.resetToDefault(k) }
                        .buttonStyle(ChromaButtonStyle(.ghost))
                        .help("Go back to the saved default settings for \(k.displayName)")
                    Spacer()
                }
                .disabled(because: k == .patternOverlay ? editor.patternProblem(given: reasons) : editor.problem(with: k, given: reasons))
                .padding(.top, Theme.space2)
            }
        }
    }
}
