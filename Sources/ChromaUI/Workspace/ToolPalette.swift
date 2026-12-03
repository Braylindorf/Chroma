// The left tool palette: one slot per `ToolID.Group` showing the group's last-used tool, a flyout (long-press
// or right-click) listing the group, and the color chips.
import AppKit
import ChromaCore
import ChromaTools
import SwiftUI

struct ToolPalette: View {
    @Environment(AppModel.self) private var app
    @Environment(EditorSession.self) private var session

    /// Clusters separated by space.
    static let clusters: [[ToolID.Group]] = [
        [.move, .marquee, .lasso, .wand],
        [.crop, .eyedropper],
        [.healing, .brush, .stamp, .eraser, .fill, .retouch, .toning],
        [.pen, .pathSelection, .text, .shape],
        [.hand, .zoom],
    ]

    var body: some View {
        VStack(spacing: Theme.space2) {
            ScrollView(.vertical) {
                VStack(spacing: Theme.space3) {
                    ForEach(Array(Self.clusters.enumerated()), id: \.offset) { _, cluster in
                        VStack(spacing: 2) {
                            ForEach(cluster, id: \.self) { g in ToolSlot(group: g) }
                        }
                    }
                }
                .padding(.vertical, Theme.space2)
            }
            .scrollIndicators(.never)
            PaletteColorChips()
                .padding(.bottom, Theme.space3)
        }
        .frame(width: OptionMetrics.paletteWidth)
        .background(Theme.surface)
    }
}

private struct ToolSlot: View {
    let group: ToolID.Group
    @Environment(AppModel.self) private var app
    @Environment(EditorSession.self) private var session
    @State private var showsFlyout = false

    private var tools: [ToolID] { ToolID.tools(in: group) }

    /// The tool the slot shows: the active one when it's in this group, else the group's last-used tool.
    private var tool: ToolID {
        let last = app.activeToolID.group == group ? app.activeToolID : app.lastToolInGroup[group] ?? tools[0]
        return reason(last) == nil ? last : tools.first { reason($0) == nil } ?? last
    }

    private func reason(_ id: ToolID) -> String? {
        session.observedToolUnavailableReason(id)
    }

    var body: some View {
        let tool = tool
        let selected = app.activeToolID.group == group
        Button { session.setActiveTool(tool) } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: tool.symbol)
                    .font(.system(size: 15))
                    .frame(width: Theme.toolButton, height: Theme.toolButton)
                if tools.count > 1 {
                    // Corner mark: this slot has more tools.
                    Image(systemName: "arrowtriangle.right.fill")
                        .font(.system(size: 4))
                        .rotationEffect(.degrees(45))
                        .foregroundStyle(Theme.muted)
                        .padding(3)
                }
            }
        }
        .buttonStyle(ChromaIconButtonStyle(isSelected: selected, size: Theme.toolButton, isHighlighted: showsFlyout))
        .help("\(tool.displayName) (\(String(tool.shortcut).uppercased()))" + (tools.count > 1 ? " — hold or right-click for more tools" : ""))
        .accessibilityHint(Text("Shift-\(String(tool.shortcut).uppercased()) cycles the tools in this slot"), isEnabled: tools.count > 1)
        .disabled(because: reason(tool))
        .accessibilityLabel(tool.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: "Show more tools") { if tools.count > 1 { showsFlyout = true } }
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.35).onEnded { _ in if tools.count > 1 { showsFlyout = true } })
        .overlay { if tools.count > 1 { SecondaryClickCatcher { showsFlyout = true } } }
        .chromaPopover(isPresented: $showsFlyout, edge: .trailing) {
            ToolFlyout(tools: tools) { t in
                session.setActiveTool(t)
                showsFlyout = false
            }
        }
    }
}

struct ToolFlyout: View {
    let tools: [ToolID]
    let choose: (ToolID) -> Void
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(tools) { t in
                Button { choose(t) } label: {
                    HStack(spacing: Theme.space2) {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                            .opacity(app.activeToolID == t ? 1 : 0)
                            .frame(width: 12)
                        Image(systemName: t.symbol).frame(width: 18)
                        Text(t.displayName).font(Theme.textBody)
                        Spacer(minLength: Theme.space4)
                        Text(String(t.shortcut).uppercased()).font(Theme.textData).foregroundStyle(Theme.muted)
                    }
                    .padding(.horizontal, Theme.space2)
                    .frame(minWidth: 220, minHeight: Theme.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(FlyoutRowStyle())
                .disabled(because: session.observedToolUnavailableReason(t))
            }
        }
        .padding(Theme.space1)
    }
}

struct FlyoutRowStyle: ButtonStyle {
    var isHighlighted = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? Theme.fg : Theme.muted)
            .background(RoundedRectangle(cornerRadius: Theme.radius)
                .fill(configuration.isPressed ? Theme.pressedTint : isHighlighted ? Theme.selectedTint
                    : hovering && isEnabled ? Theme.hoverTint : .clear))
            .onHover { hovering = $0 }
    }
}

/// Foreground / background chips, swap (X) and reset (D).
private struct PaletteColorChips: View {
    @Environment(AppModel.self) private var app
    @Environment(EditorSession.self) private var session
    private let chip: CGFloat = 22

    var body: some View {
        VStack(spacing: Theme.space1) {
            ZStack(alignment: .topLeading) {
                chipButton(session.activeInkSwatches?.backgroundRGB ?? app.backgroundColor, "Background color", .background)
                    .offset(x: 10, y: 10)
                chipButton(session.activeInkSwatches?.foregroundRGB ?? app.foregroundColor, "Foreground color", .foreground)
            }
            .frame(width: chip + 10, height: chip + 10, alignment: .topLeading)
            HStack(spacing: 0) {
                Button { session.resetPaintColors() } label: { Image(systemName: "circle.lefthalf.filled").font(.system(size: 10)) }
                    .buttonStyle(ChromaIconButtonStyle(size: 18))
                    .help("Default colors: black and white (D)")
                    .accessibilityLabel("Default colors")
                Button { session.swapPaintColors() } label: { Image(systemName: "arrow.left.arrow.right").font(.system(size: 10)) }
                    .buttonStyle(ChromaIconButtonStyle(size: 18))
                    .help("Swap foreground and background (X)")
                    .accessibilityLabel("Swap colors")
            }
        }
    }

    private func chipButton(_ c: RGBA, _ label: String, _ target: ColorTarget) -> some View {
        Button { session.activeDialog = .colorPicker(target) } label: {
            RoundedRectangle(cornerRadius: Theme.radiusSmall)
                .fill(session.layerRows.document.profile.interface.preview(c))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.surface, lineWidth: 2))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.lineStrong, lineWidth: 1))
                .frame(width: chip, height: chip)
        }
        .buttonStyle(ChipPressStyle())
        .help("\(label) #\(c.hex) — click to choose")
        .accessibilityLabel(label)
        .accessibilityValue("#" + c.hex)
    }
}

/// Opens a slot's flyout on a right-click or Control-click, the same flyout a long press opens. It takes only
/// those clicks: every other event passes through to the button underneath.
private struct SecondaryClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> CatcherView { CatcherView(action: action) }
    func updateNSView(_ view: CatcherView, context: Context) { view.action = action }

    final class CatcherView: NSView {
        var action: () -> Void
        init(action: @escaping () -> Void) {
            self.action = action
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        private static func isSecondary(_ event: NSEvent?) -> Bool {
            guard let event else { return false }
            return event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            Self.isSecondary(NSApp.currentEvent) ? super.hitTest(point) : nil
        }
        override func rightMouseDown(with event: NSEvent) { action() }
        override func mouseDown(with event: NSEvent) { action() }
        override func menu(for event: NSEvent) -> NSMenu? { nil }
    }
}

/// Swatches are icon-like controls: shrink to 90% on press.
private struct ChipPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.9 : 1)
            .animation(Theme.ease(Theme.dur1), value: configuration.isPressed)
    }
}
