// One live editor per Adjustment kind. Used by the Properties panel (adjustment layers) and by Image ▸
// Adjustments dialogs. The binding receives every live value; `onCommit` fires once per finished edit.
import ChromaCore
import ChromaRender
import SwiftUI

struct AdjustmentEditor: View {
    @Binding var adjustment: Adjustment
    /// The image going into the adjustment. Without one there is no histogram, Auto or point picker.
    var source: AdjustmentSource?
    var onCommit: () -> Void = {}
    @State var hueRange: HueSaturationRange?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            switch adjustment {
            case .brightnessContrast(let p):
                BrightnessContrastEditor(p: bind(p) { if case .brightnessContrast(let x) = $0 { x } else { nil } } wrap: { .brightnessContrast($0) }, onCommit: onCommit)
            case .levels(let p):
                LevelsEditor(params: bind(p) { if case .levels(let x) = $0 { x } else { nil } } wrap: { .levels($0) }, source: source, onCommit: onCommit)
            case .curves(let p):
                CurvesEditor(params: bind(p) { if case .curves(let x) = $0 { x } else { nil } } wrap: { .curves($0) }, source: source, onCommit: onCommit)
            case .exposure(let p):
                ExposureEditor(p: bind(p) { if case .exposure(let x) = $0 { x } else { nil } } wrap: { .exposure($0) }, onCommit: onCommit)
            case .vibrance(let p):
                VibranceEditor(p: bind(p) { if case .vibrance(let x) = $0 { x } else { nil } } wrap: { .vibrance($0) }, onCommit: onCommit)
            case .hueSaturation(let p):
                HueSaturationEditor(p: bind(p) { if case .hueSaturation(let x) = $0 { x } else { nil } } wrap: { .hueSaturation($0) },
                                    onCommit: onCommit, selectedRange: $hueRange)
            case .colorBalance(let p):
                ColorBalanceEditor(p: bind(p) { if case .colorBalance(let x) = $0 { x } else { nil } } wrap: { .colorBalance($0) }, onCommit: onCommit)
            case .blackAndWhite(let p):
                BlackWhiteEditor(p: bind(p) { if case .blackAndWhite(let x) = $0 { x } else { nil } } wrap: { .blackAndWhite($0) }, onCommit: onCommit)
            case .photoFilter(let p):
                PhotoFilterEditor(p: bind(p) { if case .photoFilter(let x) = $0 { x } else { nil } } wrap: { .photoFilter($0) }, onCommit: onCommit)
            case .channelMixer(let p):
                ChannelMixerEditor(p: bind(p) { if case .channelMixer(let x) = $0 { x } else { nil } } wrap: { .channelMixer($0) }, onCommit: onCommit)
            case .selectiveColor(let p):
                SelectiveColorEditor(p: bind(p) { if case .selectiveColor(let x) = $0 { x } else { nil } } wrap: { .selectiveColor($0) }, onCommit: onCommit)
            case .posterize(let levels):
                NumericSliderRow(label: "Levels", int: bind(levels) { if case .posterize(let x) = $0 { x } else { nil } } wrap: { .posterize(levels: $0) },
                                 range: 2...255, scale: .power(2), help: "How many steps each channel or ink keeps, 2 to 255",
                                 onCommit: onCommit)
                resetRow
            case .threshold(let level):
                HistogramView(histogram: source?.histogram, channel: .luminosity, neutral: false)
                    .frame(height: 72)
                    .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.stage))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                let b = bind(level) { if case .threshold(let x) = $0 { x } else { nil } } wrap: { .threshold(level: $0) }
                NumericSliderRow(label: "Threshold level",
                                 value: Binding(get: { Double(b.wrappedValue * 255).rounded() }, set: { b.wrappedValue = Float($0 / 255) }),
                                 range: 1...255, onCommit: onCommit)
                resetRow
            case .gradientMap(let p):
                GradientMapEditor(p: bind(p) { if case .gradientMap(let x) = $0 { x } else { nil } } wrap: { .gradientMap($0) }, onCommit: onCommit)
            case .invert:
                EmptyNote(text: "Invert has no settings.")
            case .desaturate:
                EmptyNote(text: "Desaturate has no settings.")
            }
        }
    }

    private var resetRow: some View {
        let initial = adjustment.kind.defaultValue
        return ResetRow(isDefault: adjustment == initial) { adjustment = initial; onCommit() }
    }

    /// A binding to one case's parameters that always reads the live value.
    private func bind<P>(_ fallback: P, _ extract: @escaping (Adjustment) -> P?, wrap: @escaping (P) -> Adjustment) -> Binding<P> {
        Binding(get: { extract(adjustment) ?? fallback }, set: { adjustment = wrap($0) })
    }
}

/// Reset footer shared by the simple editors.
private struct ResetRow: View {
    var isDefault: Bool
    var help = "Restore the default settings."
    var usesEarlierFormula = false
    var reset: () -> Void
    var body: some View {
        HStack {
            Spacer()
            Button("Reset", action: reset)
                .buttonStyle(ChromaButtonStyle(.ghost))
                .help(usesEarlierFormula ? "\(help) The layer then uses the current formula. Undo brings the earlier one back." : help)
                .disabled(because: isDefault ? "Already at the default settings." : nil)
        }
    }
}

// MARK: - Simple editors

private struct BrightnessContrastEditor: View {
    @Binding var p: BrightnessContrastParams
    var onCommit: () -> Void
    var body: some View {
        NumericSliderRow(label: "Brightness", float: $p.brightness, range: -150...150, onCommit: onCommit)
        NumericSliderRow(label: "Contrast", float: $p.contrast, range: -50...100, onCommit: onCommit)
        Toggle("Use legacy", isOn: Binding(get: { p.useLegacy }, set: { p.useLegacy = $0; onCommit() })).toggleStyle(.chroma)
        if p.usesEarlierFormula, !p.useLegacy {
            EarlierFormulaToggle(isOn: Binding(get: { p.usesEarlierFormula }, set: { p.usesEarlierFormula = $0; onCommit() }))
        }
        ResetRow(isDefault: p == BrightnessContrastParams(), usesEarlierFormula: p.usesEarlierFormula) { p = BrightnessContrastParams(); onCommit() }
    }
}

private struct ExposureEditor: View {
    @Binding var p: ExposureParams
    var onCommit: () -> Void
    var body: some View {
        NumericSliderRow(label: "Exposure", float: $p.exposure, range: -20...20, precision: 2, unit: "stops", onCommit: onCommit)
        NumericSliderRow(label: "Offset", float: $p.offset, range: -0.5...0.5, precision: 4, step: 0.001, onCommit: onCommit)
        NumericSliderRow(label: "Gamma correction", float: $p.gamma, range: 0.01...9.99, precision: 2, scale: .power(2), onCommit: onCommit)
        ResetRow(isDefault: p == ExposureParams()) { p = ExposureParams(); onCommit() }
    }
}

private struct VibranceEditor: View {
    @Binding var p: VibranceParams
    var onCommit: () -> Void
    var body: some View {
        NumericSliderRow(label: "Vibrance", float: $p.vibrance, range: -100...100, onCommit: onCommit)
        NumericSliderRow(label: "Saturation", float: $p.saturation, range: -100...100,
                         track: [RGBA(white: 0.5).opaqueColor, RGBA(r: 1, g: 0.2, b: 0.2).opaqueColor], onCommit: onCommit)
        if p.usesEarlierFormula {
            EarlierFormulaToggle(isOn: Binding(get: { p.usesEarlierFormula }, set: { p.usesEarlierFormula = $0; onCommit() }))
        }
        ResetRow(isDefault: p == VibranceParams(), usesEarlierFormula: p.usesEarlierFormula) { p = VibranceParams(); onCommit() }
    }
}

/// Shown only on layers from files drawn with the earlier formula.
private struct EarlierFormulaToggle: View {
    @Binding var isOn: Bool
    var body: some View {
        Toggle("Use earlier formula", isOn: $isOn)
            .toggleStyle(.chroma)
            .help("This layer keeps the look it had in an earlier version of Chroma. Turn this off to use the current formula.")
    }
}

private struct HueSaturationEditor: View {
    @Binding var p: HueSaturationParams
    var onCommit: () -> Void
    @Binding var selectedRange: HueSaturationRange?
    // A deferred slider commit belongs to the controls for that selection.
    @State private var sliderRevision = 0

    private var activeRange: HueSaturationRange? { p.colorize ? nil : selectedRange }

    var body: some View {
        let colorizeReason = p.colorize ? "Turn off Colorize to edit a hue range." : nil
        ChromaMenuPicker(label: "Hue range", selection: Binding(get: { activeRange }, set: {
            guard !p.colorize, $0 != selectedRange else { return }
            finishSliderEdits()
            selectedRange = $0
        })) {
            Text("Master").tag(nil as HueSaturationRange?)
            ForEach(HueSaturationRange.allCases, id: \.self) { range in
                let name = range.rawValue.capitalized
                let edited = p[range] != HueSaturationRangeEdit(range)
                Text(edited ? "\(name) (edited)" : name).tag(Optional(range))
            }
        }
        .help(colorizeReason ?? "Choose which hues to adjust.")
        .disabled(because: colorizeReason)

        let hue = value(\.hue, \.hue)
        let rangeHue = activeRange.flatMap { p[$0].relativeBoundaries }.map { $0.x + ($0.y + $0.z) / 2 } ?? 0
        let hueTrack = stride(from: -180.0, through: 180.0, by: 30).map { HSBA(h: ($0 + 360).truncatingRemainder(dividingBy: 360), s: 1, b: 1).rgba.opaqueColor }
        let tint = HSBA(h: Double(hue.wrappedValue + rangeHue), s: 1, b: 1).rgba.opaqueColor
        let revision = sliderRevision
        let commitSliders = { if revision == sliderRevision { onCommit() } }
        VStack(alignment: .leading, spacing: Theme.space3) {
            NumericSliderRow(label: "Hue", float: hue, range: -180...180, unit: "°", track: hueTrack, onCommit: commitSliders)
                .help("Shift the hue of the selected colors.")
            NumericSliderRow(label: "Saturation", float: value(\.saturation, \.saturation), range: -100...100,
                             track: [RGBA(white: 0.5).opaqueColor, tint], onCommit: commitSliders)
                .help("Change the saturation of the selected colors.")
            NumericSliderRow(label: "Lightness", float: value(\.lightness, \.lightness), range: -100...100,
                             track: [RGBA.black.opaqueColor, tint, RGBA.white.opaqueColor], onCommit: commitSliders)
                .help("Darken or lighten the selected colors.")
        }
        .id(revision)

        Toggle("Colorize", isOn: Binding(get: { p.colorize }, set: {
            finishSliderEdits()
            p.colorize = $0
            onCommit()
        }))
        .toggleStyle(.chroma)
        .help("Tint the entire image with one hue.")
        if p.usesEarlierFormula {
            EarlierFormulaToggle(isOn: Binding(get: { p.usesEarlierFormula }, set: {
                finishSliderEdits()
                p.usesEarlierFormula = $0
                onCommit()
            }))
        }
        ResetRow(isDefault: p == HueSaturationParams(), help: "Reset Master and all hue ranges.",
                 usesEarlierFormula: p.usesEarlierFormula) {
            finishSliderEdits()
            p = HueSaturationParams()
            onCommit()
        }
    }

    private func value(_ master: WritableKeyPath<HueSaturationParams, Float>,
                       _ edit: WritableKeyPath<HueSaturationRangeEdit, Float>) -> Binding<Float> {
        let range = activeRange
        let revision = sliderRevision
        return Binding {
            if let range { return p[range][keyPath: edit] }
            return p[keyPath: master]
        } set: {
            guard revision == sliderRevision else { return }
            if let range { p[range][keyPath: edit] = $0 }
            else { p[keyPath: master] = $0 }
        }
    }

    private func finishSliderEdits() {
        onCommit()
        sliderRevision += 1
    }
}

private enum Tone: String, CaseIterable { case shadows, midtones, highlights }

private struct ColorBalanceEditor: View {
    @Binding var p: ColorBalanceParams
    var onCommit: () -> Void
    @State private var tone: Tone = .midtones
    var body: some View {
        let kp: WritableKeyPath<ColorBalanceParams, SIMD3<Float>> = switch tone {
        case .shadows: \.shadows
        case .midtones: \.midtones
        case .highlights: \.highlights
        }
        ChromaSegmented("Tone", selection: $tone, options: [(.shadows, "Shadows"), (.midtones, "Midtones"), (.highlights, "Highlights")])
            .help("Choose the tones the sliders change")
        NumericSliderRow(label: "Cyan – Red", float: $p[dynamicMember: kp.appending(path: \.x)], range: -100...100,
                         track: [RGBA(r: 0, g: 0.8, b: 0.8).opaqueColor, RGBA(r: 0.9, g: 0.2, b: 0.2).opaqueColor], onCommit: onCommit)
        NumericSliderRow(label: "Magenta – Green", float: $p[dynamicMember: kp.appending(path: \.y)], range: -100...100,
                         track: [RGBA(r: 0.85, g: 0.2, b: 0.8).opaqueColor, RGBA(r: 0.2, g: 0.75, b: 0.3).opaqueColor], onCommit: onCommit)
        NumericSliderRow(label: "Yellow – Blue", float: $p[dynamicMember: kp.appending(path: \.z)], range: -100...100,
                         track: [RGBA(r: 0.95, g: 0.85, b: 0.1).opaqueColor, RGBA(r: 0.2, g: 0.35, b: 0.95).opaqueColor], onCommit: onCommit)
        Toggle("Preserve luminosity", isOn: Binding(get: { p.preserveLuminosity }, set: { p.preserveLuminosity = $0; onCommit() })).toggleStyle(.chroma)
        ResetRow(isDefault: p == ColorBalanceParams()) { p = ColorBalanceParams(); onCommit() }
    }
}

private struct BlackWhiteEditor: View {
    @Binding var p: BlackWhiteParams
    var onCommit: () -> Void
    var body: some View {
        let rows: [(String, WritableKeyPath<BlackWhiteParams, Float>, Double)] = [
            ("Reds", \.reds, 0), ("Yellows", \.yellows, 60), ("Greens", \.greens, 120),
            ("Cyans", \.cyans, 180), ("Blues", \.blues, 240), ("Magentas", \.magentas, 300),
        ]
        ForEach(rows, id: \.0) { row in
            NumericSliderRow(label: row.0, float: $p[dynamicMember: row.1], range: -200...300, unit: "%",
                             track: [RGBA.black.opaqueColor, HSBA(h: row.2, s: 0.8, b: 0.9).rgba.opaqueColor], onCommit: onCommit)
        }
        HStack {
            Toggle("Tint", isOn: Binding(get: { p.tint != nil },
                                         set: { p.tint = $0 ? RGBA(r: 0.88, g: 0.75, b: 0.55) : nil; onCommit() }))
                .toggleStyle(.chroma)
            Spacer()
            if p.tint != nil {
                ColorWell(label: "Tint color", color: Binding(get: { p.tint ?? .white }, set: { p.tint = $0 }), onCommit: onCommit)
            }
        }
        ResetRow(isDefault: p == BlackWhiteParams()) { p = BlackWhiteParams(); onCommit() }
    }
}

private struct PhotoFilterEditor: View {
    @Binding var p: PhotoFilterParams
    var onCommit: () -> Void
    static let filters: [(String, RGBA)] = [
        ("Warming (85)", RGBA(r: 0.925, g: 0.541, b: 0)),
        ("Warming (81)", RGBA(r: 0.922, g: 0.694, b: 0.075)),
        ("Cooling (80)", RGBA(r: 0, g: 0.427, b: 1)),
        ("Cooling (82)", RGBA(r: 0, g: 0.71, b: 1)),
        ("Sepia", RGBA(r: 0.675, g: 0.478, b: 0.2)),
        ("Underwater", RGBA(r: 0, g: 0.761, b: 0.694)),
    ]
    var body: some View {
        HStack {
            Menu("Filter") {
                ForEach(Self.filters, id: \.0) { f in Button(f.0) { p.color = f.1; onCommit() } }
            }
            .fixedSize()
            Spacer()
            ColorWell(label: "Filter color", color: $p.color, onCommit: onCommit)
        }
        NumericSliderRow(label: "Density", float: $p.density, range: 0...100, unit: "%", onCommit: onCommit)
        Toggle("Preserve luminosity", isOn: Binding(get: { p.preserveLuminosity }, set: { p.preserveLuminosity = $0; onCommit() })).toggleStyle(.chroma)
        ResetRow(isDefault: p == PhotoFilterParams()) { p = PhotoFilterParams(); onCommit() }
    }
}

private enum MixerOutput: String, CaseIterable { case red, green, blue }

private struct ChannelMixerEditor: View {
    @Binding var p: ChannelMixerParams
    var onCommit: () -> Void
    @State private var output: MixerOutput = .red
    var body: some View {
        let chosen: WritableKeyPath<ChannelMixerParams, SIMD4<Float>> = switch output {
        case .red: \.red
        case .green: \.green
        case .blue: \.blue
        }
        let kp = p.monochrome ? \ChannelMixerParams.red : chosen
        if !p.monochrome {
            ChromaSegmented("Output channel", selection: $output, options: [(.red, "Red"), (.green, "Green"), (.blue, "Blue")])
                .help("Choose the channel the sliders mix")
        } else {
            Text("Output: Gray").font(Theme.textLabel).foregroundStyle(Theme.muted)
        }
        NumericSliderRow(label: "Red", float: $p[dynamicMember: kp.appending(path: \.x)], range: -200...200, unit: "%", onCommit: onCommit)
        NumericSliderRow(label: "Green", float: $p[dynamicMember: kp.appending(path: \.y)], range: -200...200, unit: "%", onCommit: onCommit)
        NumericSliderRow(label: "Blue", float: $p[dynamicMember: kp.appending(path: \.z)], range: -200...200, unit: "%", onCommit: onCommit)
        let row = p[keyPath: kp]
        let total = Int((row.x + row.y + row.z).rounded())
        HStack {
            Text("Total").font(Theme.textLabel).foregroundStyle(Theme.muted)
            Spacer()
            Text("\(total)%").font(Theme.textData).foregroundStyle(total > 100 ? Theme.danger : Theme.fg)
                .help(total > 100 ? "Over 100% can clip highlights." : "")
        }
        NumericSliderRow(label: "Constant", float: $p[dynamicMember: kp.appending(path: \.w)], range: -200...200, unit: "%", onCommit: onCommit)
        Toggle("Monochrome", isOn: Binding(get: { p.monochrome }, set: { p.monochrome = $0; onCommit() })).toggleStyle(.chroma)
        ResetRow(isDefault: p == ChannelMixerParams()) { p = ChannelMixerParams(); onCommit() }
    }
}

private struct SelectiveColorEditor: View {
    @Binding var p: SelectiveColorParams
    var onCommit: () -> Void
    @State private var range: SelectiveColorRange = .reds
    var body: some View {
        let v = Binding<SIMD4<Float>>(get: { p.ranges[range] ?? .zero }, set: { p.ranges[range] = $0 })
        ChromaMenuPicker(label: "Colors", selection: $range) {
            ForEach(SelectiveColorRange.allCases, id: \.self) { r in Text(r.rawValue.capitalized).tag(r) }
        }
        NumericSliderRow(label: "Cyan", float: v.x, range: -100...100, unit: "%", onCommit: onCommit)
        NumericSliderRow(label: "Magenta", float: v.y, range: -100...100, unit: "%", onCommit: onCommit)
        NumericSliderRow(label: "Yellow", float: v.z, range: -100...100, unit: "%", onCommit: onCommit)
        NumericSliderRow(label: "Black", float: v.w, range: -100...100, unit: "%", onCommit: onCommit)
        ChromaSegmented("Method", selection: Binding(get: { p.absolute }, set: { p.absolute = $0; onCommit() }),
                        options: [(false, "Relative"), (true, "Absolute")])
            .help("Relative changes the ink that is there. Absolute adds the amount itself.")
        if p.usesEarlierFormula {
            EarlierFormulaToggle(isOn: Binding(get: { p.usesEarlierFormula }, set: { p.usesEarlierFormula = $0; onCommit() }))
        }
        ResetRow(isDefault: p == SelectiveColorParams(), usesEarlierFormula: p.usesEarlierFormula) { p = SelectiveColorParams(); onCommit() }
    }
}

private struct GradientMapEditor: View {
    @Binding var p: GradientMapParams
    var onCommit: () -> Void
    var body: some View {
        GradientEditor(gradient: $p.gradient, onCommit: onCommit)
        Toggle("Reverse", isOn: Binding(get: { p.reverse }, set: { p.reverse = $0; onCommit() })).toggleStyle(.chroma)
        Toggle("Dither", isOn: Binding(get: { p.dither }, set: { p.dither = $0; onCommit() })).toggleStyle(.chroma)
        ResetRow(isDefault: p == GradientMapParams()) { p = GradientMapParams(); onCommit() }
    }
}

// MARK: - Icons

extension AdjustmentKind {
    /// Whether the editor draws the histogram of the image going in.
    var showsHistogram: Bool { [.levels, .curves, .threshold].contains(self) }

    /// SF Symbol for the Adjustments panel and layer rows.
    var symbol: String {
        switch self {
        case .brightnessContrast: "sun.max"
        case .levels: "chart.bar.xaxis"
        case .curves: "point.topleft.down.to.point.bottomright.curvepath"
        case .exposure: "plusminus.circle"
        case .vibrance: "triangle.lefthalf.filled"
        case .hueSaturation: "drop.halffull"
        case .colorBalance: "scalemass"
        case .blackAndWhite: "circle.righthalf.filled"
        case .photoFilter: "camera.filters"
        case .channelMixer: "slider.horizontal.3"
        case .selectiveColor: "paintpalette"
        case .invert: "circle.lefthalf.striped.horizontal.inverse"
        case .posterize: "square.stack.3d.down.right"
        case .threshold: "circle.lefthalf.filled.righthalf.striped.horizontal"
        case .gradientMap: "square.bottomhalf.filled"
        case .desaturate: "drop"
        }
    }
}
