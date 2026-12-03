// History, Adjustments and Swatches panels.
import AppKit
import ChromaCore
import SwiftUI

// MARK: - History

public struct HistoryPanel: View {
    @Environment(EditorSession.self) private var session
    @FocusState private var focused: Bool
    public init() {}

    public var body: some View {
        let _ = session.historyRevision
        let history = session.history
        let current = history.currentIndex
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(history.entries.enumerated()), id: \.element.id) { i, e in
                        HistoryRow(name: e.name, index: i, isFirst: i == 0, isCurrent: i == current, isFuture: i > current) {
                            session.jumpToHistory(i)
                        }
                        // Rows compare by content, so a new step re-renders only the rows whose state changed.
                        .equatable()
                        .id(e.id)
                    }
                }
                .padding(.vertical, Theme.space1)
            }
            .onChange(of: current) { _, i in
                if let e = history.entries[safe: i] { proxy.scrollTo(e.id) }
            }
        }
        .background(Theme.surface)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .overlay(Rectangle().strokeBorder(Theme.fg, lineWidth: 2).opacity(focused ? 1 : 0).allowsHitTesting(false))
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            let n = clamp(current + (press.key == .upArrow ? -1 : 1), 0, history.entries.count - 1)
            if n != current { session.jumpToHistory(n) }
            return .handled
        }
        .accessibilityLabel("History")
    }
}

private struct HistoryRow: View, Equatable {
    var name: String
    var index: Int
    var isFirst: Bool
    var isCurrent: Bool
    var isFuture: Bool
    var action: () -> Void
    @State private var hovering = false

    static func == (a: Self, b: Self) -> Bool {
        a.name == b.name && a.index == b.index && a.isFirst == b.isFirst && a.isCurrent == b.isCurrent && a.isFuture == b.isFuture
    }

    var body: some View {
        HStack(spacing: Theme.space2) {
            Image(systemName: isFirst ? "photo" : "circle.fill")
                .font(.system(size: isFirst ? 12 : 5))
                .foregroundStyle(isCurrent ? Theme.accent : Theme.muted)
                .frame(width: 16)
            Text(name)
                .font(Theme.textBody)
                .foregroundStyle(isFuture ? Theme.muted : Theme.fg)
                .italic(isFuture)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight)
        .background(isCurrent ? Theme.selectedTint : (hovering ? Theme.hoverTint : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: action)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(isFuture ? "Undone. Choose to redo up to this step." : "Choose to go back to this step.")
        .accessibilityAction { action() }
    }
}

// MARK: - Adjustments

extension AdjustmentKind {
    /// Concise one-line label shown under each icon in the Adjustments panel (tooltips show `displayName`).
    var shortTitle: String {
        switch self {
        case .brightnessContrast: "Brightness"
        case .levels: "Levels"
        case .curves: "Curves"
        case .exposure: "Exposure"
        case .vibrance: "Vibrance"
        case .hueSaturation: "Hue/Sat"
        case .colorBalance: "Balance"
        case .blackAndWhite: "B&W"
        case .photoFilter: "Photo Filter"
        case .channelMixer: "Mixer"
        case .selectiveColor: "Selective"
        case .invert: "Invert"
        case .posterize: "Posterize"
        case .threshold: "Threshold"
        case .gradientMap: "Gradient Map"
        case .desaturate: "Desaturate"
        }
    }
}

public struct AdjustmentsPanel: View {
    @Environment(EditorSession.self) private var session
    public init() {}
    public var body: some View {
        let kinds = AdjustmentKind.menuSections.flatMap { $0 }.filter(\.supportsLayer)
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 68, maximum: 92), spacing: Theme.space1)],
                      alignment: .leading, spacing: Theme.space1) {
                ForEach(kinds) { k in
                    Button {
                        session.addAdjustmentLayer(k.defaultValue, clipToBelow: ClickModifiers.option)
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: k.symbol)
                                .font(.system(size: 15))
                                .foregroundStyle(Theme.fg)
                                .frame(height: 20)
                            Text(k.shortTitle)
                                .font(Theme.textCaption)
                                .foregroundStyle(Theme.muted)
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, Theme.space1)
                        .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(AdjustmentTileStyle())
                    .disabled(because: session.inkReason(.adjustmentLayer))
                    .help(session.inkReason(.adjustmentLayer) ?? "Add \(k.displayName) adjustment layer. Option-click to clip it.")
                    .accessibilityLabel("Add \(k.displayName) adjustment layer")
                }
            }
            .padding(Theme.space2)
        }
        .background(Theme.surface)
    }
}

/// Calm adjustment tile: tints on hover/press and keeps its footprint (Aurora tile rule).
private struct AdjustmentTileStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: Theme.radius)
                    .fill(configuration.isPressed ? Theme.pressedTint : (hovering ? Theme.hoverTint : .clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            .onHover { hovering = $0 }
    }
}

// MARK: - Swatches

public struct SwatchesPanel: View {
    @Environment(EditorSession.self) private var session: EditorSession?
    @Environment(AppModel.self) private var app
    public init() {}
    /// Swatches are sRGB colors (see `InterfaceColors`): an RGB document converts one into its working profile,
    /// Grayscale makes it a gray code when painting, and CMYK separates it into an ink recipe.
    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.space2) {
                SwatchGrid(colors: app.swatches, size: 22, onDelete: { i in app.swatches.remove(at: i) }) { c in
                    use(c, target: ClickModifiers.option ? .background : .foreground)
                } trailing: {
                    Button { app.swatches.append(foregroundSwatch) } label: { Image(systemName: "plus").font(.system(size: 11, weight: .semibold)) }
                        .buttonStyle(ChromaIconButtonStyle(size: 22))
                        .help("Add the foreground color as a swatch")
                        .accessibilityLabel("Add foreground color to swatches")
                }
                if app.swatches.isEmpty { EmptyNote(text: "No swatches. Press + to add the foreground color.") }
            }
            .padding(Theme.space3)
        }
        .background(Theme.surface)
    }

    private var inkMode: Bool { session?.menuFacts.colorMode == .cmyk && session?.paintTarget == .pixels }

    private func use(_ swatch: RGBA, target: ColorTarget) {
        if inkMode, let session {
            session.setInk(separating: swatch, target: target)
            return
        }
        let value = session?.layerRows.document.profile.interface.fromSwatch(swatch) ?? swatch
        if target == .background { app.backgroundColor = value } else { app.foregroundColor = value }
    }

    /// The foreground color as an sRGB swatch (an ink recipe's preview in CMYK).
    private var foregroundSwatch: RGBA {
        if inkMode, let inks = session?.activeInkSwatches { return inks.foregroundRGB }
        return session?.layerRows.document.profile.interface.toSwatch(app.foregroundColor) ?? app.foregroundColor
    }
}

/// Grid of color swatches. Click sets a color (callers check ⌥); context menu deletes when allowed.
struct SwatchGrid<Trailing: View>: View {
    var colors: [RGBA]
    var size: CGFloat
    var onDelete: ((Int) -> Void)? = nil
    var onPick: (RGBA) -> Void
    @ViewBuilder var trailing: Trailing

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: size, maximum: size), spacing: Theme.space1)], alignment: .leading, spacing: Theme.space1) {
            ForEach(Array(colors.enumerated()), id: \.offset) { i, c in
                Button { onPick(c) } label: {
                    ColorChip(c, radius: Theme.radiusSmall).frame(width: size - 4, height: size - 4)
                }
                .buttonStyle(ChromaIconButtonStyle(size: size))
                .help("#\(c.hex). Click for foreground, ⌥-click for background.")
                .accessibilityLabel("Swatch #\(c.hex)")
                .contextMenu {
                    if let onDelete { Button("Delete Swatch") { onDelete(i) } }
                }
            }
            trailing
        }
    }
}

extension SwatchGrid where Trailing == EmptyView {
    init(colors: [RGBA], size: CGFloat, onDelete: ((Int) -> Void)? = nil, onPick: @escaping (RGBA) -> Void) {
        self.init(colors: colors, size: size, onDelete: onDelete, onPick: onPick) { EmptyView() }
    }
}
