// The controls in File ▸ New's settings column. Fields and menus share one box, so a row of them lines up.
import ChromaCore
import SwiftUI

/// A field-shaped button: the menus and the profile list in the settings column.
struct FieldButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.textBody)
            .foregroundStyle(isEnabled ? Theme.fg : Theme.muted)
            .padding(.horizontal, Theme.space2)
            .frame(maxWidth: .infinity)
            .frame(height: Theme.hitMin)
            .background(RoundedRectangle(cornerRadius: Theme.radius).fill(isEnabled ? Theme.stage : Theme.bg))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).fill(configuration.isPressed && isEnabled ? Theme.pressedTint : .clear))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius)
                .strokeBorder(hovering && isEnabled ? Theme.lineStrong : Theme.line, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius))
            .onHover { hovering = $0 }
    }
}

/// The text and chevrons inside a field-shaped menu.
struct FieldMenuLabel: View {
    let text: String

    var body: some View {
        HStack(spacing: Theme.space1) {
            Text(text).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.up.chevron.down").font(Theme.textCaption).foregroundStyle(Theme.muted)
                .accessibilityHidden(true)
        }
    }
}

/// A pop-up menu drawn as a field.
struct FieldMenu<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    /// What the closed menu shows, when that is shorter than the choice's title.
    var shortTitle: ((Value) -> String)? = nil

    var body: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.self) { Text(title($0)).tag($0) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            FieldMenuLabel(text: (shortTitle ?? title)(selection))
        }
        .menuStyle(.button)
        .buttonStyle(FieldButtonStyle())
        .menuIndicator(.hidden)
        // On the menu itself: an accessibility element around the title inside it hides both.
        .accessibilityLabel(label)
        .accessibilityValue(title(selection))
    }
}

/// The channel depths a color mode offers. Its tooltip lists them, or says why there is nothing to choose.
struct BitDepthMenu: View {
    let mode: ColorMode
    @Binding var depth: BitDepth

    var body: some View {
        let depths = mode.supportedDepths
        let reason = depths.count == 1 ? "\(mode.displayName) is always \(depth.displayName.lowercased())." : nil
        FieldMenu(label: "Bit depth", selection: $depth, options: depths, title: \.shortName)
            // One help tag: an outer one replaces any inside it, even when it is empty.
            .disabled(reason != nil)
            .help(reason ?? "Bits per channel. \(mode.displayName) offers \(depths.map(\.shortName).joined(separator: ", ")).")
    }
}

/// Portrait and landscape. Neither is on for a square, where there is nothing to turn.
struct OrientationControl: View {
    @Binding var width: Double
    @Binding var height: Double

    var body: some View {
        HStack(spacing: 2) {
            button(portrait: true)
            button(portrait: false)
        }
        .padding(2)
        .frame(height: Theme.hitMin)
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.stage))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.line, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Orientation")
    }

    private func button(portrait: Bool) -> some View {
        let on = portrait ? height > width : width > height
        let square = width == height
        let name = portrait ? "Portrait" : "Landscape"
        return Button {
            if !on { swap(&width, &height) }
        } label: {
            Image(systemName: portrait ? "rectangle.portrait" : "rectangle")
                .foregroundStyle(on ? Theme.accent : (square ? Theme.muted.opacity(0.6) : Theme.fg))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: Theme.radius - 2).fill(on ? Theme.selectedTint : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(TileButtonStyle())
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(on ? .isSelected : [])
        .disabled(because: square ? "A square has no orientation." : nil)
    }
}

/// The four backgrounds as swatches. Custom opens the color picker.
struct BackgroundSwatches: View {
    @Binding var background: NewDocumentBackground
    @Binding var custom: RGBA
    let colors: InterfaceColors
    @State private var picking = false

    var body: some View {
        HStack(spacing: Theme.space2) {
            ForEach(NewDocumentBackground.allCases) { choice in
                Button {
                    background = choice
                    if choice == .custom { picking = true }
                } label: { swatch(choice) }
                .buttonStyle(TileButtonStyle())
                .help(choice == .custom ? "Custom color…" : choice.label)
                .accessibilityLabel(choice == .custom ? "Custom color" : choice.label)
                .accessibilityAddTraits(choice == background ? .isSelected : [])
                .popover(isPresented: choice == .custom ? $picking : .constant(false), arrowEdge: .bottom) {
                    ColorWellPicker(label: "Custom background color",
                                    color: Binding(get: { custom }, set: { custom = $0; background = .custom }))
                        // No document yet: the color belongs to the mode and profile chosen here.
                        .environment(\.documentColors, colors)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Background")
    }

    private func swatch(_ choice: NewDocumentBackground) -> some View {
        let on = choice == background
        let inner = Theme.radius - 3
        return CanvasFill(background: choice, custom: custom, colors: colors, cell: 6)
            .overlay {
                if choice == .custom {
                    Image(systemName: "eyedropper").font(Theme.textLabel)
                        .foregroundStyle(custom.luma > 0.5 ? Color.black : .white)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: inner))
            .overlay(RoundedRectangle(cornerRadius: inner).strokeBorder(Theme.lineStrong, lineWidth: 1))
            .padding(3)
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(on ? Theme.accent : .clear, lineWidth: 2))
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .contentShape(Rectangle())
    }
}
