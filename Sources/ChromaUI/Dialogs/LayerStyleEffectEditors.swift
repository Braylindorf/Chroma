// The settings pane for Blending Options and each effect. Sizes are
// in px, percentages show as 0…100 and angles are in degrees.
import ChromaCore
import SwiftUI

private let labelWidth: CGFloat = 96

// MARK: - Rows

/// Label column + control(s), aligned across the pane.
private struct StyleRow<Content: View>: View {
    var label: String
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: Theme.space3) {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
                .frame(width: labelWidth, alignment: .leading)
            content
            Spacer(minLength: 0)
        }
        .frame(minHeight: Theme.hitMin)
    }
}

/// Label (drag to scrub) · slider · field with unit, on one line.
private struct StyleSlider: View {
    var label: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var precision = 0
    var unit = ""
    var scale: SliderScale = .linear
    /// What the value does, for the slider and the field.
    var help = ""
    var onCommit: () -> Void = {}

    var body: some View {
        let step = pow(10, -Double(precision))
        let q = Binding<Double>(get: { value }, set: {
            let v = NumberText.quantize($0, precision: precision)
            if v != value { value = v }
        })
        HStack(spacing: Theme.space3) {
            ScrubLabel(title: label, value: $value, range: range, perPoint: max((range.upperBound - range.lowerBound) / 300, step),
                       precision: precision, onCommit: onCommit)
                .frame(width: labelWidth, alignment: .leading)
            ChromaSlider(value: q, range: range, step: step, scale: scale, accessibilityName: label) { editing in
                if !editing { onCommit() }
            }
                .help(help)
            NumericField(value: q, range: range, precision: precision, unit: unit, step: step, width: 72, accessibilityName: label, onCommit: onCommit)
                .help(help)
        }
        .frame(minHeight: Theme.hitMin)
        .accessibilityElement(children: .contain)
    }
}

/// A group of rows under a small name ("Structure", "Quality").
private struct StyleGroup<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            Text(title).font(Theme.textLabel.weight(.semibold)).foregroundStyle(Theme.fg)
                .accessibilityAddTraits(.isHeader)
            content
        }
    }
}

private struct Check: View {
    var label: String
    @Binding var isOn: Bool
    var body: some View { Toggle(label, isOn: $isOn).toggleStyle(.chroma) }
}

// MARK: - Binding helpers

/// 0…1 fraction shown as 0…100 %.
private func percent(_ b: Binding<Double>) -> Binding<Double> { b.inPercent() }
private func percent(_ b: Binding<Float>) -> Binding<Double> {
    Binding(get: { Double(b.wrappedValue) * 100 }, set: { b.wrappedValue = Float($0 / 100) })
}

private func blendRow(_ mode: Binding<ChromaCore.BlendMode>, color: Binding<RGBA>? = nil, label: String = "Blend mode") -> some View {
    StyleRow(label: label) {
        BlendModePicker(mode: mode, label: label).fixedSize().frame(width: 160, alignment: .leading)
        if let color { ColorWell(label: label == "Blend mode" ? "Color" : "\(label) color", color: color, editsStoredColor: true) }
    }
}

private func contourRow(_ contour: Binding<EffectContour>, antiAliased: Binding<Bool>, label: String = "Contour") -> some View {
    StyleRow(label: label) {
        ContourPicker(label: label, contour: contour)
        Check(label: "Anti-aliased", isOn: antiAliased)
    }
}

// MARK: - Blending Options

struct BlendingOptionsEditor: View {
    @Bindable var editor: LayerStyleEditor
    var body: some View {
        let reasons = editor.reasons
        StyleGroup(title: "General Blending") {
            StyleRow(label: "Blend mode") {
                BlendModePicker(mode: $editor.blending.mode, includesPassThrough: editor.layerKind == .group)
                    .fixedSize().frame(width: 160, alignment: .leading)
                    .disabled(because: reasons.blendMode)
            }
            StyleSlider(label: "Opacity", value: $editor.blending.opacity, range: 0...100, unit: "%")
            StyleSlider(label: "Fill opacity", value: $editor.blending.fill, range: 0...100, unit: "%")
            Check(label: "Blend Clipped Layers as Group", isOn: $editor.blending.blendsClippedLayersAsGroup)
                .help("Apply this layer's blend mode and fill opacity to the layers clipped to it too. When off, they blend on their own.")
                .disabled(because: reasons.clippedLayers)
            Check(label: "Blend Interior Effects as Group", isOn: $editor.blending.blendsInteriorEffectsAsGroup)
                .help("Apply this layer's blend mode and fill opacity to its overlays, Satin and Inner Glow too. When off, they blend on their own.")
                .disabled(because: reasons.effects)
        }
        StyleGroup(title: "Mask Options") {
            Check(label: "Layer Mask Hides Effects", isOn: $editor.blending.layerMaskHidesEffects)
                .help("Clip the finished layer effects to the layer mask.")
                .disabled(because: reasons.layerMask)
            Check(label: "Vector Mask Hides Effects", isOn: $editor.blending.vectorMaskHidesEffects)
                .help("Clip the finished layer effects to the vector mask.")
                .disabled(because: reasons.vectorMask)
        }
        if let problem = reasons.effects {
            EmptyNote(text: problem)
        }
    }
}

// MARK: - Effects

struct EffectSettingsEditor: View {
    @Bindable var editor: LayerStyleEditor
    var kind: LayerEffectKind

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space5) {
            switch kind {
            case .dropShadow: DropShadowEditor(editor: editor, e: editor.effect(\.dropShadow, DropShadowEffect()))
            case .innerShadow: InnerShadowEditor(editor: editor, e: editor.effect(\.innerShadow, InnerShadowEffect()))
            case .outerGlow: OuterGlowEditor(e: editor.effect(\.outerGlow, OuterGlowEffect()))
            case .innerGlow: InnerGlowEditor(e: editor.effect(\.innerGlow, InnerGlowEffect()))
            case .bevelEmboss: BevelEditor(editor: editor, e: editor.effect(\.bevelEmboss, BevelEmbossEffect()))
            case .satin: SatinEditor(e: editor.effect(\.satin, SatinEffect()))
            case .colorOverlay: ColorOverlayEditor(e: editor.effect(\.colorOverlay, ColorOverlayEffect()))
            case .gradientOverlay: GradientOverlayEditor(e: editor.effect(\.gradientOverlay, GradientOverlayEffect()))
            case .patternOverlay:
                if let overlay = editor.patternOverlay {
                    PatternOverlayEditor(e: overlay)
                } else if let reason = editor.patternProblem(given: editor.reasons) {
                    EmptyNote(text: reason)
                }
            case .stroke: StrokeEditor(e: editor.effect(\.stroke, StrokeEffect()))
            }
        }
    }
}

private struct DropShadowEditor: View {
    var editor: LayerStyleEditor
    @Binding var e: DropShadowEffect
    init(editor: LayerStyleEditor, e: Binding<DropShadowEffect>) { self.editor = editor; _e = e }
    var body: some View {
        StyleGroup(title: "Structure") {
            blendRow($e.blendMode, color: $e.color)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%")
            AngleRow(angle: editor.angle(local: $e.angle, useGlobal: e.useGlobalLight), labelWidth: labelWidth) {
                Check(label: "Use Global Light", isOn: $e.useGlobalLight)
            }
            StyleSlider(label: "Distance", value: $e.distance, range: 0...1000, unit: "px", scale: .power(2))
            StyleSlider(label: "Spread", value: percent($e.spread), range: 0...100, unit: "%")
            StyleSlider(label: "Size", value: $e.size, range: 0...250, unit: "px", scale: .power(1.5))
        }
        StyleGroup(title: "Quality") {
            contourRow($e.contour, antiAliased: $e.antiAliased)
            StyleSlider(label: "Noise", value: percent($e.noise), range: 0...100, unit: "%")
            Check(label: "Layer knocks out drop shadow", isOn: $e.layerKnocksOut)
        }
    }
}

private struct InnerShadowEditor: View {
    var editor: LayerStyleEditor
    @Binding var e: InnerShadowEffect
    init(editor: LayerStyleEditor, e: Binding<InnerShadowEffect>) { self.editor = editor; _e = e }
    var body: some View {
        StyleGroup(title: "Structure") {
            blendRow($e.blendMode, color: $e.color)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%")
            AngleRow(angle: editor.angle(local: $e.angle, useGlobal: e.useGlobalLight), labelWidth: labelWidth) {
                Check(label: "Use Global Light", isOn: $e.useGlobalLight)
            }
            StyleSlider(label: "Distance", value: $e.distance, range: 0...1000, unit: "px", scale: .power(2))
            StyleSlider(label: "Choke", value: percent($e.choke), range: 0...100, unit: "%")
            StyleSlider(label: "Size", value: $e.size, range: 0...250, unit: "px", scale: .power(1.5))
        }
        StyleGroup(title: "Quality") {
            contourRow($e.contour, antiAliased: $e.antiAliased)
            StyleSlider(label: "Noise", value: percent($e.noise), range: 0...100, unit: "%")
        }
    }
}

/// Solid color or gradient fill (glows, stroke). Remembers the gradient while switching back to color.
private struct ColorOrGradient: View {
    @Binding var color: RGBA
    @Binding var gradient: ColorGradient?
    var label = "Fill"
    @State private var lastGradient: ColorGradient?

    var body: some View {
        let useGradient = Binding<Bool>(
            get: { gradient != nil },
            set: { on in
                if on {
                    gradient = lastGradient ?? .twoColor(color, color.withAlpha(0), name: "Color to Transparent")
                } else {
                    lastGradient = gradient
                    gradient = nil
                }
            })
        StyleRow(label: label) {
            ChromaSegmented(label, selection: useGradient, options: [(false, "Color"), (true, "Gradient")])
                .frame(width: 160)
            if gradient == nil { ColorWell(label: "Color", color: $color, editsStoredColor: true) }
        }
        if let g = gradient {
            GradientEditor(gradient: Binding(get: { gradient ?? g }, set: { gradient = $0 }), editsStoredColors: true, onCommit: {})
                .padding(.leading, labelWidth + Theme.space3)
        }
    }
}

private struct OuterGlowEditor: View {
    @Binding var e: OuterGlowEffect
    var body: some View {
        StyleGroup(title: "Structure") {
            blendRow($e.blendMode)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%")
            StyleSlider(label: "Noise", value: percent($e.noise), range: 0...100, unit: "%")
            ColorOrGradient(color: $e.color, gradient: $e.gradient)
        }
        StyleGroup(title: "Elements") {
            StyleRow(label: "Technique") {
                ChromaSegmented("Technique", selection: $e.technique, options: [(.softer, "Softer"), (.precise, "Precise")])
                    .frame(width: 160)
            }
            StyleSlider(label: "Spread", value: percent($e.spread), range: 0...100, unit: "%")
            StyleSlider(label: "Size", value: $e.size, range: 0...250, unit: "px", scale: .power(1.5))
        }
        StyleGroup(title: "Quality") {
            contourRow($e.contour, antiAliased: $e.antiAliased)
            StyleSlider(label: "Range", value: percent($e.range), range: 1...100, unit: "%")
            StyleSlider(label: "Jitter", value: percent($e.jitter), range: 0...100, unit: "%")
        }
    }
}

private struct InnerGlowEditor: View {
    @Binding var e: InnerGlowEffect
    var body: some View {
        StyleGroup(title: "Structure") {
            blendRow($e.blendMode)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%")
            StyleSlider(label: "Noise", value: percent($e.noise), range: 0...100, unit: "%")
            ColorOrGradient(color: $e.color, gradient: $e.gradient)
        }
        StyleGroup(title: "Elements") {
            StyleRow(label: "Technique") {
                ChromaSegmented("Technique", selection: $e.technique, options: [(.softer, "Softer"), (.precise, "Precise")])
                    .frame(width: 160)
            }
            StyleRow(label: "Source") {
                ChromaSegmented("Source", selection: $e.source, options: [(.center, "Center"), (.edge, "Edge")])
                    .frame(width: 160)
            }
            StyleSlider(label: "Choke", value: percent($e.choke), range: 0...100, unit: "%")
            StyleSlider(label: "Size", value: $e.size, range: 0...250, unit: "px", scale: .power(1.5))
        }
        StyleGroup(title: "Quality") {
            contourRow($e.contour, antiAliased: $e.antiAliased)
            StyleSlider(label: "Range", value: percent($e.range), range: 1...100, unit: "%")
            StyleSlider(label: "Jitter", value: percent($e.jitter), range: 0...100, unit: "%")
        }
    }
}

extension BevelStyle {
    var displayName: String {
        switch self {
        case .outerBevel: "Outer Bevel"
        case .innerBevel: "Inner Bevel"
        case .emboss: "Emboss"
        case .pillowEmboss: "Pillow Emboss"
        case .strokeEmboss: "Stroke Emboss"
        }
    }
}

private struct BevelEditor: View {
    var editor: LayerStyleEditor
    @Binding var e: BevelEmbossEffect
    init(editor: LayerStyleEditor, e: Binding<BevelEmbossEffect>) { self.editor = editor; _e = e }
    var body: some View {
        StyleGroup(title: "Structure") {
            StyleRow(label: "Style") {
                Picker("Style", selection: $e.style) {
                    ForEach(BevelStyle.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize().frame(width: 160, alignment: .leading)
                .help(e.style == .strokeEmboss ? "Stroke Emboss shapes the Stroke effect; add a stroke to see it." : "Bevel style")
            }
            StyleRow(label: "Technique") {
                ChromaSegmented("Technique", selection: $e.technique,
                                options: [(.smooth, "Smooth"), (.chiselHard, "Chisel Hard"), (.chiselSoft, "Chisel Soft")])
                    .frame(width: 260)
            }
            StyleSlider(label: "Depth", value: percent($e.depth), range: 1...1000, unit: "%", scale: .power(2))
            StyleRow(label: "Direction") {
                ChromaSegmented("Direction", selection: $e.direction, options: [(.up, "Up"), (.down, "Down")])
                    .frame(width: 160)
            }
            StyleSlider(label: "Size", value: $e.size, range: 0...250, unit: "px", scale: .power(1.5))
            StyleSlider(label: "Soften", value: $e.soften, range: 0...16, unit: "px")
        }
        StyleGroup(title: "Shading") {
            AngleRow(angle: editor.angle(local: $e.angle, useGlobal: e.useGlobalLight),
                     altitude: editor.altitude(local: $e.altitude, useGlobal: e.useGlobalLight), labelWidth: labelWidth) {
                Check(label: "Use Global Light", isOn: $e.useGlobalLight)
            }
            contourRow($e.glossContour, antiAliased: $e.antiAliased, label: "Gloss contour")
            blendRow($e.highlightMode, color: $e.highlightColor, label: "Highlight")
            StyleSlider(label: "Opacity", value: percent($e.highlightOpacity), range: 0...100, unit: "%")
            blendRow($e.shadowMode, color: $e.shadowColor, label: "Shadow")
            StyleSlider(label: "Opacity", value: percent($e.shadowOpacity), range: 0...100, unit: "%")
        }
    }
}

private struct SatinEditor: View {
    @Binding var e: SatinEffect
    var body: some View {
        StyleGroup(title: "Structure") {
            blendRow($e.blendMode, color: $e.color)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%")
            AngleRow(angle: $e.angle, labelWidth: labelWidth)
            StyleSlider(label: "Distance", value: $e.distance, range: 1...250, unit: "px", scale: .power(1.5))
            StyleSlider(label: "Size", value: $e.size, range: 0...250, unit: "px", scale: .power(1.5))
            contourRow($e.contour, antiAliased: $e.antiAliased)
            Check(label: "Invert", isOn: $e.invert)
        }
    }
}

private struct ColorOverlayEditor: View {
    @Binding var e: ColorOverlayEffect
    var body: some View {
        StyleGroup(title: "Color") {
            blendRow($e.blendMode, color: $e.color)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%")
        }
    }
}

private struct GradientOverlayEditor: View {
    @Binding var e: GradientOverlayEffect
    var body: some View {
        StyleGroup(title: "Gradient") {
            blendRow($e.blendMode)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%")
            StyleRow(label: "Gradient") {
                GradientEditor(gradient: $e.gradient, editsStoredColors: true, onCommit: {})
            }
            StyleRow(label: "") {
                Check(label: "Reverse", isOn: $e.reverse)
                Check(label: "Dither", isOn: $e.dither)
            }
            StyleRow(label: "Style") {
                GradientStylePicker("Style", selection: $e.style).frame(width: 160, alignment: .leading)
                Check(label: "Align with layer", isOn: $e.alignWithLayer)
            }
            AngleRow(angle: $e.angle, labelWidth: labelWidth)
            StyleSlider(label: "Scale", value: percent($e.scale), range: 10...150, unit: "%")
        }
    }
}

private struct PatternOverlayEditor: View {
    @Binding var e: PatternOverlayEffect
    @Environment(EditorSession.self) private var session
    var body: some View {
        StyleGroup(title: "Pattern") {
            blendRow($e.blendMode)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%", help: "How strongly the pattern covers the layer",
                        onCommit: session.finishPatternPreview)
            PatternFillControls(fill: $e.fill, labelWidth: labelWidth, indent: labelWidth + Theme.space3,
                                onCommit: session.finishPatternPreview) { scale in
                StyleSlider(label: "Scale", value: scale, range: PatternScale.range, unit: "%", scale: PatternScale.slider, help: PatternScale.help,
                            onCommit: session.finishPatternPreview)
            }
        }
    }
}

private struct StrokeEditor: View {
    @Binding var e: StrokeEffect
    var body: some View {
        StyleGroup(title: "Structure") {
            StyleSlider(label: "Size", value: $e.size, range: 1...250, unit: "px", scale: .power(1.5))
            StyleRow(label: "Position") {
                ChromaSegmented("Position", selection: $e.position,
                                options: [(.outside, "Outside"), (.inside, "Inside"), (.center, "Center")])
                    .frame(width: 220)
            }
            blendRow($e.blendMode)
            StyleSlider(label: "Opacity", value: percent($e.opacity), range: 0...100, unit: "%")
        }
        StyleGroup(title: "Fill") {
            ColorOrGradient(color: $e.color, gradient: $e.gradient, label: "Fill type")
            if e.gradient != nil {
                StyleRow(label: "Style") {
                    GradientStylePicker("Gradient style", selection: $e.gradientStyle).frame(width: 160, alignment: .leading)
                }
                AngleRow(angle: $e.gradientAngle, labelWidth: labelWidth)
            }
        }
    }
}
