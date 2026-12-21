// HSB picker (saturation/brightness square, hue strip, alpha strip), color fields and color well.
import AppKit
import ChromaCore
import SwiftUI

// MARK: - Saturation/brightness square

/// Saturation (x) × brightness (y, up = brighter) for a fixed hue. Arrow keys move the marker.
struct SaturationBrightnessSquare: View {
    @Binding var hsb: HSBA
    /// How the values are shown: as the canvas of the document they belong to shows them.
    var colors: InterfaceColors = .sRGB
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var dragging = false
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geo in
            let s = geo.size
            ZStack(alignment: .topLeading) {
                if let image = PickerImages.square(colors, hue: hsb.h) {
                    Image(decorative: image, scale: 1).resizable().interpolation(.medium)
                } else {
                    Rectangle().fill(HSBA(h: hsb.h, s: 1, b: 1).rgba.swiftUIColor)
                    Rectangle().fill(LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .leading, endPoint: .trailing))
                    Rectangle().fill(LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom))
                }
                Circle()
                    .strokeBorder(.white, lineWidth: 2)
                    .background(Circle().strokeBorder(.black.opacity(0.5), lineWidth: 1).padding(-1))
                    .frame(width: 12, height: 12)
                    .offset(x: CGFloat(hsb.s) * s.width - 6, y: CGFloat(1 - hsb.b) * s.height - 6)
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if !dragging { dragging = true; onEditingChanged(true) }
                    hsb.s = clamp(Double(g.location.x / max(s.width, 1)), 0, 1)
                    hsb.b = clamp(1 - Double(g.location.y / max(s.height, 1)), 0, 1)
                }
                .onEnded { _ in dragging = false; onEditingChanged(false) })
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .focusRing(focused, radius: Theme.radiusSmall)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let d = press.modifiers.contains(.shift) ? 0.1 : 0.01
            switch press.key {
            case .leftArrow: hsb.s = clamp(hsb.s - d, 0, 1)
            case .rightArrow: hsb.s = clamp(hsb.s + d, 0, 1)
            case .upArrow: hsb.b = clamp(hsb.b + d, 0, 1)
            default: hsb.b = clamp(hsb.b - d, 0, 1)
            }
            onEditingChanged(false)
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel("Saturation and brightness")
        .accessibilityValue("Saturation \(Int(hsb.s * 100)) percent, brightness \(Int(hsb.b * 100)) percent")
    }
}

// MARK: - Strips

/// A thin gradient strip with a draggable marker (hue or alpha), horizontal or vertical.
struct ColorStrip: View {
    @Binding var value: Double   // 0…1
    var colors: [Color]
    /// Drawn instead of `colors` when given (a hue strip shown through the document's profile).
    var image: CGImage? = nil
    var checker = false
    var axis: Axis = .horizontal
    var thickness: CGFloat = 14
    var accessibilityName: String
    var accessibilityValue: String
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var dragging = false
    @FocusState private var focused: Bool

    var body: some View {
        let isVertical = axis == .vertical
        GeometryReader { geo in
            let span = isVertical ? geo.size.height : geo.size.width
            ZStack(alignment: isVertical ? .top : .leading) {
                if checker { Checkerboard(cell: 4) }
                if let image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.medium)
                } else {
                    LinearGradient(
                        colors: colors,
                        startPoint: isVertical ? .top : .leading,
                        endPoint: isVertical ? .bottom : .trailing
                    )
                }
                RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(.white, lineWidth: 2)
                    .background(RoundedRectangle(cornerRadius: 3).strokeBorder(.black.opacity(0.45), lineWidth: 1).padding(-1))
                    .frame(width: isVertical ? nil : 6, height: isVertical ? 6 : nil)
                    .offset(x: isVertical ? 0 : CGFloat(value) * max(span - 6, 0),
                            y: isVertical ? CGFloat(value) * max(span - 6, 0) : 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if !dragging { dragging = true; onEditingChanged(true) }
                    let coord = isVertical ? g.location.y : g.location.x
                    value = clamp(Double((coord - 3) / max(span - 6, 1)), 0, 1)
                }
                .onEnded { _ in dragging = false; onEditingChanged(false) })
        }
        .frame(width: isVertical ? thickness : nil, height: isVertical ? nil : thickness)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .focusRing(focused, radius: Theme.radiusSmall)
        .onKeyPress(keys: isVertical ? [.upArrow, .downArrow] : [.leftArrow, .rightArrow]) { press in
            let forward = isVertical ? (press.key == .downArrow) : (press.key == .rightArrow)
            let d = (forward ? 1.0 : -1.0) * (press.modifiers.contains(.shift) ? 0.1 : 0.01)
            value = clamp(value + d, 0, 1)
            onEditingChanged(false)
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { dir in
            value = clamp(value + (dir == .increment ? 0.01 : -0.01), 0, 1); onEditingChanged(false)
        }
    }
}

let hueColors: [Color] = stride(from: 0.0, through: 360.0, by: 30).map { HSBA(h: $0, s: 1, b: 1).rgba.opaqueColor }

/// The picker square and hue strip drawn through a document's profile, so every point shows the color its numbers
/// get on the canvas, as the chips beside them do. Plain sRGB keeps SwiftUI's gradients (nil), which draw those
/// numbers exactly. Images are small and cached by hue: a drag in the square reuses its image, and a hue drag
/// builds one square (`side × side` colors through the display conversion).
@MainActor enum PickerImages {
    static let side = 32
    static let hueSamples = 64
    private static var squares: [SquareKey: CGImage] = [:]
    private static var squareOrder: [SquareKey] = []
    private static var hueStrips: [HueKey: CGImage] = [:]

    private struct SquareKey: Hashable { var colors: InterfaceColors; var hue: Double }
    private struct HueKey: Hashable { var colors: InterfaceColors; var vertical: Bool }

    static func square(_ colors: InterfaceColors, hue: Double) -> CGImage? {
        guard !colors.isSRGB else { return nil }
        let key = SquareKey(colors: colors, hue: hue)
        if let image = squares[key] { return image }
        guard let image = makeSquare(colors, hue: hue) else { return nil }
        squares[key] = image
        squareOrder.append(key)
        // A few squares can be on screen at once (Color panel, a well's popover, the Color Picker).
        if squareOrder.count > 8 { squares[squareOrder.removeFirst()] = nil }
        return image
    }

    static func makeSquare(_ colors: InterfaceColors, hue: Double) -> CGImage? {
        let n = side
        var values = [RGBA]()
        values.reserveCapacity(n * n)
        for y in 0..<n {
            for x in 0..<n {
                values.append(HSBA(h: hue, s: (Double(x) + 0.5) / Double(n), b: 1 - (Double(y) + 0.5) / Double(n)).rgba)
            }
        }
        return colors.previewImage(values, width: n, height: n)
    }

    static func hueStrip(_ colors: InterfaceColors, vertical: Bool = false) -> CGImage? {
        guard !colors.isSRGB else { return nil }
        let key = HueKey(colors: colors, vertical: vertical)
        if let image = hueStrips[key] { return image }
        let n = hueSamples
        let values = (0..<n).map { HSBA(h: (Double($0) + 0.5) / Double(n) * 360, s: 1, b: 1).rgba }
        guard let image = colors.previewImage(values, width: vertical ? 1 : n, height: vertical ? n : 1) else { return nil }
        if hueStrips.count > 16 { hueStrips.removeAll() }
        hueStrips[key] = image
        return image
    }
}

// MARK: - HSB picker

/// Compact HSB picker: square, hue strip and optional alpha strip, shown through `documentColors`.
/// `color` receives live values; `onCommit` fires when a drag or key edit finishes.
struct HSBPicker: View {
    @Binding var color: RGBA
    var showsAlpha = true
    var squareHeight: CGFloat = 140
    var onCommit: () -> Void = {}
    @Environment(\.documentColors) private var colors
    @State private var hsb = HSBA(h: 0, s: 0, b: 0)

    var body: some View {
        let hsbBinding = Binding<HSBA>(get: { hsb }, set: { hsb = $0; color = $0.rgba })
        VStack(spacing: Theme.space2) {
            SaturationBrightnessSquare(hsb: hsbBinding, colors: colors) { if !$0 { onCommit() } }
                .frame(height: squareHeight)
            ColorStrip(value: Binding(get: { hsb.h / 360 }, set: { hsbBinding.wrappedValue.h = $0 * 360 }),
                       colors: hueColors, image: PickerImages.hueStrip(colors), accessibilityName: "Hue",
                       accessibilityValue: "\(Int(hsb.h)) degrees") { if !$0 { onCommit() } }
            if showsAlpha {
                let opaque = colors.preview(HSBA(h: hsb.h, s: hsb.s, b: hsb.b).rgba)
                ColorStrip(value: Binding(get: { hsb.a }, set: { hsbBinding.wrappedValue.a = $0 }),
                           colors: [opaque.opacity(0), opaque], checker: true, accessibilityName: "Opacity",
                           accessibilityValue: "\(Int(hsb.a * 100)) percent") { if !$0 { onCommit() } }
            }
        }
        .onAppear { hsb = hsb.adopting(color) }
        .onChange(of: color) { _, c in if c != hsb.rgba { hsb = hsb.adopting(c) } }
    }
}

// MARK: - Color fields

/// RGB 0–255, HSB and hex fields for one color.
struct ColorFields: View {
    @Binding var color: RGBA
    var showsHSB = true
    var onCommit: () -> Void = {}

    var body: some View {
        let b = color.bytes
        let hsb = HSBA(color)
        VStack(alignment: .leading, spacing: Theme.space2) {
            HStack(spacing: Theme.space2) {
                channel("R", Double(b.r)) { v in var c = color; c.r = Float(v / 255); color = c }
                channel("G", Double(b.g)) { v in var c = color; c.g = Float(v / 255); color = c }
                channel("B", Double(b.b)) { v in var c = color; c.b = Float(v / 255); color = c }
            }
            if showsHSB {
                HStack(spacing: Theme.space2) {
                    field("H", hsb.h, 0...360, "°") { v in var n = hsb; n.h = v; color = n.rgba }
                    field("S", hsb.s * 100, 0...100, "%") { v in var n = hsb; n.s = v / 100; color = n.rgba }
                    field("B", hsb.b * 100, 0...100, "%") { v in var n = hsb; n.b = v / 100; color = n.rgba }
                }
            }
            HexField(color: $color, onCommit: onCommit)
        }
    }

    private func channel(_ name: String, _ v: Double, _ set: @escaping @MainActor @Sendable (Double) -> Void) -> some View {
        field(name, v, 0...255, "", set)
    }

    private func field(_ name: String, _ v: Double, _ range: ClosedRange<Double>, _ unit: String,
                       _ set: @escaping @MainActor @Sendable (Double) -> Void) -> some View {
        HStack(spacing: Theme.space1) {
            Text(name).font(Theme.textLabel).foregroundStyle(Theme.muted).frame(width: 10, alignment: .leading)
            NumericField(value: Binding(get: { v.rounded() }, set: set), range: range, precision: 0, unit: unit,
                         width: 52, accessibilityName: fullName(name), onCommit: onCommit)
        }
    }

    private func fullName(_ n: String) -> String {
        switch n { case "R": "Red"; case "G": "Green"; case "H": "Hue"; case "S": "Saturation"; default: showsHSB && n == "B" ? "Blue or brightness" : "Blue" }
    }
}

/// Six hex digits for the color's numbers, whatever space they are in. Return or leaving the field applies them.
struct HexField: View {
    @Binding var color: RGBA
    var onCommit: () -> Void = {}
    @State private var text = ""
    @State private var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.space2) {
            Text("Hex").font(Theme.textLabel).foregroundStyle(Theme.muted).fixedSize()
            HStack(spacing: 2) {
                Text("#").font(Theme.textData).foregroundStyle(Theme.muted)
                TextField("Hex", text: $text)
                    .textFieldStyle(.plain).font(Theme.textData)
                    .focused($focused)
                    .onSubmit(apply)
                    .help("The color as six hex digits, like 2F63C7")
                    .accessibilityLabel("Hex")
                if invalid {
                    Image(systemName: "exclamationmark.circle.fill").font(.system(size: 10)).foregroundStyle(Theme.danger)
                        .help("Use six hex digits, like 2F63C7")
                }
            }
            .padding(.horizontal, Theme.space1 + 2)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall)
                .strokeBorder(invalid ? Theme.danger : (focused ? Theme.accent : Theme.line), lineWidth: focused || invalid ? 1.5 : 1))
        }
        .onAppear { text = color.hex }
        .onChange(of: color) { _, c in if !focused { text = c.hex; invalid = false } }
        .onChange(of: focused) { _, f in if !f { apply() } }
    }

    private func apply() {
        guard let c = RGBA(hex: text) else { invalid = !text.isEmpty; return }
        invalid = false
        // The digits the color already has would only round it to 8 bits.
        if c.hex != color.hex { color = c.withAlpha(color.a) }
        text = color.hex
        onCommit()
    }
}

// MARK: - Color well

/// A color chip button that opens a compact picker in a popover. The chip and picker show the color through
/// `documentColors`, so they match what the document paints with these numbers.
struct ColorWell: View {
    var label: String
    @Binding var color: RGBA
    var showsAlpha = false
    var editsStoredColor = false
    /// The swatch's size; a square fits the options bar.
    var chipSize = CGSize(width: 40, height: 22)
    /// Lets the host open the picker (for example from a menu's Other… item). Nil keeps it internal.
    var isPresented: Binding<Bool>? = nil
    var onCommit: () -> Void = {}
    @State private var openState = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.documentColors) private var colors

    private var open: Binding<Bool> { isPresented ?? $openState }

    var body: some View {
        let colors = colors
        Button { open.wrappedValue = true } label: {
            ColorChip(isEnabled ? color : color.withAlpha(0.35), colors: colors)
                .frame(width: chipSize.width, height: chipSize.height)
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(hovering && isEnabled ? Theme.muted : .clear, lineWidth: 1))
        }
        .buttonStyle(ChromaIconButtonStyle(size: Theme.hitMin))
        .frame(width: chipSize.width + 4)
        .onHover { hovering = $0 }
        .help("\(label): #\(color.hex). Click to change.")
        .accessibilityLabel(label)
        .accessibilityValue(colorDescription(color))
        .popover(isPresented: open, arrowEdge: .bottom) {
            ColorWellPicker(label: label, color: $color, showsAlpha: showsAlpha, editsStoredColor: editsStoredColor, onCommit: onCommit)
                .environment(\.documentColors, colors)
        }
    }
}

/// What a color well opens: the square, the strips and the fields under the color's name.
struct ColorWellPicker: View {
    let label: String
    @Binding var color: RGBA
    var showsAlpha = false
    var editsStoredColor = false
    var onCommit: () -> Void = {}

    var body: some View {
        StoredColorPicker(color: $color, enabled: editsStoredColor) { value in
            VStack(alignment: .leading, spacing: Theme.space3) {
                Text(label).font(Theme.textHeading)
                HSBPicker(color: value, showsAlpha: showsAlpha, squareHeight: 150, onCommit: onCommit)
                ColorFields(color: value, showsHSB: false, onCommit: onCommit)
            }
        }
        .padding(Theme.space3)
        .frame(width: 236)
        .onDisappear(perform: onCommit)
    }
}

/// Keeps an sRGB draft while the picker writes gray codes to a managed Grayscale document.
struct StoredColorPicker<Content: View>: View {
    @Binding var color: RGBA
    var enabled = true
    @ViewBuilder var content: (Binding<RGBA>) -> Content

    @Environment(\.documentColors) private var colors
    @State private var draft: RGBA?
    @State private var encoded: RGBA?

    var body: some View {
        if enabled, case .grayStored = colors {
            content(Binding(get: { draft ?? colors.pickerValue(color) }, set: { value in
                let previous = draft ?? colors.pickerValue(color)
                guard value != previous else { return }
                let next = value.withAlpha(previous.a) == previous ? color.withAlpha(value.a) : colors.grayCode(value)
                draft = value
                encoded = next
                color = next
            }))
            .environment(\.documentColors, colors.entering)
            .onChange(of: color) { _, value in if value != encoded { draft = nil } }
            .onChange(of: colors) { _, _ in draft = nil; encoded = nil }
        } else {
            content($color)
        }
    }
}

/// Label + color well on one line.
struct ColorWellRow: View {
    var label: String
    @Binding var color: RGBA
    var showsAlpha = false
    var editsStoredColor = false
    var onCommit: () -> Void = {}
    var body: some View {
        HStack {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
            Spacer()
            ColorWell(label: label, color: $color, showsAlpha: showsAlpha, editsStoredColor: editsStoredColor, onCommit: onCommit)
        }
    }
}
