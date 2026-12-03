// History, Adjustments, Color and Swatches panels.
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

// MARK: - Color

/// Square, hue strip and recent colors for the foreground or background swatch. In a CMYK document the same
/// controls pick a color that is separated through the document's profile into the swatch's ink recipe; the
/// chips show that recipe's press preview, and double-clicking one opens the exact-percent ink editor.
public struct ColorPanel: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @State private var editing: ColorTarget = .foreground
    @State private var hsb = HSBA(h: 0, s: 0, b: 0)
    /// The recipe this panel last separated, so its press preview doesn't move the square's handle.
    @State private var separated: CMYKSample?
    public init() {}

    /// Paint swatches are ink recipes in a CMYK document's pixel target, RGB colors everywhere else.
    private var inkMode: Bool { session.menuFacts.colorMode == .cmyk && session.paintTarget == .pixels }

    private func color(_ t: ColorTarget) -> RGBA {
        if inkMode, let inks = session.inkSwatches { return t == .foreground ? inks.foregroundRGB : inks.backgroundRGB }
        return t == .foreground ? app.foregroundColor : app.backgroundColor
    }

    private func setColor(_ c: RGBA, _ t: ColorTarget) {
        if inkMode {
            separated = session.setInk(separating: c, target: t)
        } else if t == .foreground {
            app.foregroundColor = c
        } else {
            app.backgroundColor = c
        }
    }

    private func adoptSwatch() { hsb = hsb.adopting(color(editing)) }

    public var body: some View {
        // In CMYK the square picks sRGB colors that are separated into inks (`.sRGB` there).
        let colors = session.layerRows.document.profile.interface
        let hsbBinding = Binding<HSBA>(get: { hsb }, set: { hsb = $0; setColor($0.rgba, editing) })
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: Theme.space2) {
                HStack(alignment: .top, spacing: Theme.space2) {
                    ColorChips(editing: $editing)
                    SaturationBrightnessSquare(hsb: hsbBinding, colors: colors)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    ColorStrip(
                        value: Binding(get: { hsb.h / 360 }, set: { hsbBinding.wrappedValue.h = $0 * 360 }),
                        colors: hueColors,
                        image: PickerImages.hueStrip(colors, vertical: true),
                        axis: .vertical,
                        thickness: 16,
                        accessibilityName: "Hue",
                        accessibilityValue: "\(Int(hsb.h)) degrees"
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(minHeight: 64)
            }
            .padding(Theme.space3)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .background(Theme.surface)
        .onAppear(perform: adoptSwatch)
        .onChange(of: editing) { _, _ in separated = nil; adoptSwatch() }
        .onChange(of: inkMode) { _, _ in separated = nil; adoptSwatch() }
        .onChange(of: app.foregroundColor) { _, c in
            if !inkMode, editing == .foreground, c != hsb.rgba { adoptSwatch() }
        }
        .onChange(of: app.backgroundColor) { _, c in
            if !inkMode, editing == .background, c != hsb.rgba { adoptSwatch() }
        }
        .onChange(of: session.inkSwatches) { _, inks in
            guard inkMode, let inks else { return }
            if (editing == .foreground ? inks.foreground : inks.background) != separated { adoptSwatch() }
        }
    }
}

/// Foreground/background chips with swap and reset. Click a chip to edit it here; double-click opens the Color Picker.
struct ColorChips: View {
    @Binding var editing: ColorTarget
    @Environment(AppModel.self) private var app
    @Environment(EditorSession.self) private var session

    var body: some View {
        ZStack(alignment: .topLeading) {
            chip(.background).offset(x: 18, y: 18)
            chip(.foreground)
            Button { session.swapPaintColors() } label: { Image(systemName: "arrow.left.arrow.right").font(.system(size: 9)) }
                .buttonStyle(ChromaIconButtonStyle(size: 18))
                .offset(x: 37, y: -2)
                .help("Swap colors (X)").accessibilityLabel("Swap foreground and background colors")
            Button { session.resetPaintColors() } label: { Image(systemName: "circle.lefthalf.filled").font(.system(size: 9)) }
                .buttonStyle(ChromaIconButtonStyle(size: 18))
                .offset(x: -2, y: 37)
                .help("Default colors (D)").accessibilityLabel("Reset to black and white")
        }
        .frame(width: 56, height: 56, alignment: .topLeading)
    }

    private func chip(_ t: ColorTarget) -> some View {
        let c = t == .foreground ? session.activeInkSwatches?.foregroundRGB ?? app.foregroundColor : session.activeInkSwatches?.backgroundRGB ?? app.backgroundColor
        return Button {
            editing = t
        } label: {
            ColorChip(c, radius: Theme.radiusSmall, colors: session.layerRows.document.profile.interface)
                .frame(width: 32, height: 32)
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall + 2).strokeBorder(Theme.accent, lineWidth: 2).padding(-3)
                    .opacity(editing == t ? 1 : 0))
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { session.activeDialog = .colorPicker(t) })
        .help(t == .foreground ? "Foreground color. Double-click for the Color Picker." : "Background color. Double-click for the Color Picker.")
        .accessibilityLabel(t == .foreground ? "Foreground color" : "Background color")
        .accessibilityValue(colorDescription(c))
        .accessibilityAction(named: "Open Color Picker") { session.activeDialog = .colorPicker(t) }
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
