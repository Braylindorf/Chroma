// The Color panel: the square and hue strip or a slider for each number of a color model, and the recent colors.
import AppKit
import ChromaCore
import SwiftUI

/// Edits the foreground or background swatch. The numbers are the document's own (see `ColorModelConverter`). In a
/// CMYK document the CMYK sliders write the swatch's ink recipe, and the other views pick a color that is separated
/// into one; the chips show the recipe's press preview, and double-clicking one opens the exact-percent ink editor.
public struct ColorPanel: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app
    @State private var editing: ColorTarget = .foreground
    /// The numbers being edited and the swatch they gave. They stay the source while that swatch is in place, so
    /// rounding in the swatch never moves the other numbers.
    @State private var draft: Draft?

    private struct Draft: Equatable {
        var mode: ColorPanelMode
        var space: ColorModelConverter.Space
        var swatch: PaintSwatch
        var numbers: [Double]
    }

    public init() {}

    /// The draft while it still describes the swatch, otherwise the swatch's own numbers.
    private func current(_ models: ColorModelConverter) -> Draft {
        // The square edits the HSB numbers, so switching between the two views keeps them.
        let mode = app.colorPanel.mode == .square ? ColorPanelMode.hsb : app.colorPanel.mode
        let swatch = session.paintSwatch(editing)
        if let draft, draft.mode == mode, draft.swatch == swatch, draft.space == models.space { return draft }
        let numbers = try? models.numbers(of: swatch, in: mode, keeping: draft?.mode == mode ? draft?.numbers : nil)
        return Draft(mode: mode, space: models.space, swatch: swatch, numbers: numbers ?? [])
    }

    private func set(_ swatch: PaintSwatch, _ numbers: [Double], _ edited: Draft) {
        draft = Draft(mode: edited.mode, space: edited.space, swatch: swatch, numbers: numbers)
        session.setPaintSwatch(swatch, editing)
    }

    public var body: some View {
        let models = session.colorModels, now = current(models), mode = app.colorPanel.mode
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.space2) {
                    HStack(spacing: Theme.space2) {
                        ColorModeMenu()
                        Spacer(minLength: 0)
                        if [.rgb, .grayscale].contains(session.menuFacts.colorMode), case .color(let color) = now.swatch {
                            HexField(color: Binding(get: { color }, set: { session.setPaintSwatch(.color($0), editing) }))
                                .frame(maxWidth: 110)
                        }
                    }
                    HStack(alignment: .top, spacing: Theme.space3) {
                        ColorChips(editing: $editing)
                        if let reason = session.unavailableReason(mode) {
                            EmptyNote(text: reason)
                        } else if mode == .square {
                            square(now, models)
                        } else {
                            sliders(now, models)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: mode == .square ? .infinity : nil, alignment: .topLeading)
                    .frame(minHeight: 64, alignment: .topLeading)
                    if mode == .lab { clippedNote(models.clips(lab: now.numbers, to: now.swatch)) }
                    RecentColors(editing: editing)
                }
                .padding(Theme.space3)
                // The square takes the height that is left; a panel too short for its controls scrolls.
                .frame(minHeight: geo.size.height, alignment: .topLeading)
            }
        }
        .background(Theme.surface)
        .onSubmit { CanvasFocus.restore() }
        .onChange(of: now, initial: true) { _, now in draft = now }
    }

    // MARK: Square

    @ViewBuilder private func square(_ now: Draft, _ models: ColorModelConverter) -> some View {
        if now.numbers.count == 3 {
            let colors = models.space.interface
            let hsb = Binding<HSBA>(
                get: {
                    let n = current(models).numbers
                    return HSBA(h: n[0], s: n[1] / 100, b: n[2] / 100)
                },
                set: { value in
                    let edited = current(models), numbers = [value.h, value.s * 100, value.b * 100]
                    if let swatch = try? models.replacing(edited.swatch, with: numbers, in: .hsb) { set(swatch, numbers, edited) }
                })
            SaturationBrightnessSquare(hsb: hsb, colors: colors)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .help("Drag to change saturation and brightness.")
            ColorStrip(
                value: Binding(get: { hsb.wrappedValue.h / 360 }, set: { hsb.wrappedValue.h = $0 * 360 }),
                colors: hueColors,
                image: PickerImages.hueStrip(colors, vertical: true),
                axis: .vertical,
                thickness: 16,
                accessibilityName: "Hue",
                accessibilityValue: "\(Int(hsb.wrappedValue.h.rounded())) degrees"
            )
            .help("Drag to change the hue.")
        }
    }

    // MARK: Sliders

    private func sliders(_ now: Draft, _ models: ColorModelConverter) -> some View {
        let channels = now.mode.channels
        return VStack(spacing: Theme.space1) {
            if now.numbers.count == channels.count {
                ForEach(channels.indices, id: \.self) { i in
                    ColorChannelRow(channel: channels[i], gradient: models.gradient(i, of: now.numbers, in: now.mode),
                                    value: channel(i, models))
                }
            }
        }
    }

    private func channel(_ i: Int, _ models: ColorModelConverter) -> Binding<Double> {
        Binding(
            get: {
                let now = current(models)
                guard now.numbers.indices.contains(i) else { return 0 }
                return NumberText.quantize(now.numbers[i], precision: now.mode.channels[i].precision)
            },
            set: { value in
                let edited = current(models)
                guard edited.numbers.indices.contains(i) else { return }
                let precision = edited.mode.channels[i].precision
                let value = NumberText.quantize(value, precision: precision)
                // A field that is only passed through hands back the number it shows.
                guard value != NumberText.quantize(edited.numbers[i], precision: precision),
                      let swatch = try? models.changing(edited.swatch, channel: i, to: value, of: edited.numbers, in: edited.mode)
                else { return }
                var numbers = edited.numbers
                numbers[i] = value
                set(swatch, numbers, edited)
            })
    }

    /// Keeps its line while nothing is clipped, so the panel holds still during a drag.
    private func clippedNote(_ clipped: Bool) -> some View {
        Label("Clipped to this document’s colors.", systemImage: "exclamationmark.triangle")
            .font(Theme.textLabel)
            .foregroundStyle(Theme.muted)
            .lineLimit(1)
            .opacity(clipped ? 1 : 0)
            .accessibilityHidden(!clipped)
            .help(clipped ? "These Lab numbers are outside the document’s color profile, so the swatch holds a color it can show." : "")
    }
}

/// One number of a color: its letter, a slider drawn with the colors it gives, and the exact number.
struct ColorChannelRow: View {
    var channel: ColorPanelMode.Channel
    var gradient: CGImage?
    @Binding var value: Double
    var fieldWidth: CGFloat = 52

    var body: some View {
        HStack(spacing: Theme.space2) {
            Text(channel.symbol).font(Theme.textLabel).foregroundStyle(Theme.muted).frame(width: 10, alignment: .leading)
                .accessibilityHidden(true)
            ChromaSlider(value: $value, range: channel.range, trackImage: gradient, accessibilityName: channel.name)
                .help("Drag to change \(description).")
            NumericField(value: $value, range: channel.range, precision: channel.precision, unit: channel.unit, width: fieldWidth,
                         accessibilityName: channel.name)
                .help("\(channel.name), \(NumberText.format(channel.range.lowerBound, precision: 0)) to "
                      + "\(NumberText.format(channel.range.upperBound, precision: 0)). ↑ and ↓ step, ⇧ for bigger steps.")
        }
    }

    private var description: String { channel.name.count == 1 ? channel.name : channel.name.lowercased() }
}

// MARK: - Mode menu

struct ColorModeMenu: View {
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app

    var body: some View {
        let preferences = app.colorPanel
        Menu {
            ForEach(ColorPanelMode.allCases) { mode in
                Toggle(mode.title, isOn: Binding(get: { preferences.mode == mode }, set: { if $0 { preferences.mode = mode } }))
                    .disabledMenuItem(because: session.unavailableReason(mode))
                    .keepsHelpInMenuWithHelp()
                if mode == .square { Divider() }
            }
        } label: {
            Text(preferences.mode.title).font(Theme.textLabel)
        }
        .menuStyle(.button)
        .controlSize(.small)
        .fixedSize()
        .help("Choose how to edit the color: by eye in the square, or with exact numbers.")
        .accessibilityLabel("Color mode")
        .accessibilityValue(preferences.mode.title)
    }
}

// MARK: - Recent colors

private struct RecentColors: View {
    var editing: ColorTarget
    @Environment(EditorSession.self) private var session
    @Environment(AppModel.self) private var app

    var body: some View {
        let recents = app.colorPanel.recents
        HStack(spacing: 2) {
            if recents.isEmpty {
                Text("Colors you use appear here.").font(Theme.textLabel).foregroundStyle(Theme.muted)
            }
            ForEach(recents, id: \.hex) { color in
                Button {
                    let other: ColorTarget = editing == .foreground ? .background : .foreground
                    session.setPaintSwatch(recent: color, ClickModifiers.option ? other : editing)
                } label: {
                    ColorChip(color).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 18)
                .help("Recent color #\(color.hex). Click to use it, or ⌥-click to set the other swatch.")
                .accessibilityLabel("Recent color #\(color.hex)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 18)
    }
}

// MARK: - Chips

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
