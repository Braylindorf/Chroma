// Options-bar controls for the newer paint-family tools, bound to `session.options`.
import ChromaCore
import ChromaTools
import SwiftUI

struct PaintFamilyControls: View {
    let tool: ToolID
    @Environment(EditorSession.self) private var session

    var body: some View {
        switch tool {
        case .mixerBrush:
            mixerControls
        case .healingBrush:
            BrushControls(kp: \.paint.healingBrush, showsBlend: false)
            OptionMenu(label: "Mode", selection: bind(\.paint.healingBrushMode), options: HealingBrushMode.allCases,
                       title: { $0.rawValue.capitalized }, help: "Blend the donor into the destination or replace directly", width: 95)
            OptionToggle(title: "Aligned", isOn: bind(\.paint.healingBrushAligned), help: "Keep the source offset between strokes")
            OptionMenu(label: "Sample", selection: bind(\.paint.healingBrushSampleAllLayers), options: [false, true],
                       title: { $0 ? "All Layers" : "Current Layer" }, help: "Which layers supply the healing texture", width: 110)
            Text("⌥ Click to Set Source")
                .font(Theme.textLabel)
                .foregroundStyle(Theme.muted)
        case .redEye:
            ScrubField(label: "Pupil Size", value: bind(\.paint.redEyePupilSize), range: 0...1, scale: 100, unit: "%",
                       help: "Extent of the detected pupil to correct")
            ScrubField(label: "Darken Amount", value: bind(\.paint.redEyeDarkenAmount), range: 0...1, scale: 100, unit: "%",
                       help: "How much to darken the pupil")
        case .patternStamp:
            BrushControls(kp: \.paint.patternStamp)
            PatternStampPicker()
            OptionToggle(title: "Aligned", isOn: bind(\.paint.patternStampAligned), help: "Keep the tile fixed to the canvas origin")
        case .colorReplacement:
            BrushControls(kp: \.paint.colorReplacement.brush, showsOpacity: false, showsFlow: false, showsBlend: false)
            OptionMenu(label: "Mode", selection: bind(\.paint.colorReplacementMode),
                       options: [BlendMode.hue, .saturation, .color, .luminosity], title: \.displayName,
                       help: "Which attributes of the foreground color to apply", width: 105)
            sampledControls(\.paint.colorReplacement)
            OptionToggle(title: "Anti-alias", isOn: bind(\.paint.colorReplacementAntiAlias), help: "Soften color-match edges")
        case .backgroundEraser:
            BrushControls(kp: \.paint.backgroundEraser.brush, showsOpacity: false, showsFlow: false, showsBlend: false)
            sampledControls(\.paint.backgroundEraser)
            OptionToggle(title: "Protect Foreground Color", isOn: bind(\.paint.backgroundEraserProtectForeground),
                         help: "Keep pixels similar to the foreground swatch")
        case .magicEraser:
            ScrubField(label: "Tolerance", value: bind(\.paint.magicEraserTolerance), range: 0...255,
                       help: "How different a pixel can be and still erase (0–255)")
            OptionToggle(title: "Anti-alias", isOn: bind(\.paint.magicEraserAntiAlias), help: "Soften the edge of the erased area")
            OptionToggle(title: "Contiguous", isOn: bind(\.paint.magicEraserContiguous), help: "Erase only connected matching pixels")
            OptionToggle(title: "Sample All Layers", isOn: bind(\.paint.magicEraserSampleAllLayers),
                         help: "Match the merged image while erasing the active layer")
            ScrubField(label: "Opacity", value: bind(\.paint.magicEraserOpacity), range: 0...1, scale: 100, unit: "%",
                       help: "How much alpha to remove from matching pixels")
        default: EmptyView()
        }
    }

    @ViewBuilder
    private var mixerControls: some View {
        let color = PaintTools.mixerBrushLoad(in: session)?.color(foreground: session.foregroundColor) ?? .clear
        BrushControls(kp: \.paint.mixerBrush.brush, showsOpacity: false, showsBlend: false)
        Menu {
            Button("Load Brush") { PaintTools.setMixerBrushLoad(in: session, clean: false) }
            Button("Clean Brush") { PaintTools.setMixerBrushLoad(in: session, clean: true) }
        } label: {
            // The load is document paint (gray codes in Grayscale), shown as the canvas shows it.
            RoundedRectangle(cornerRadius: Theme.radiusSmall)
                .fill(session.layerRows.document.profile.interface.stored.preview(color))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.lineStrong, lineWidth: 1))
                .frame(width: OptionMetrics.height - 4, height: OptionMetrics.height - 4)
        }
        .fixedSize()
        .accessibilityLabel("Current Brush Load")
        .accessibilityValue(color.a > 0 ? "#" + color.hex : "Empty")
        .help("Load or clean the brush. Option-click the canvas to load from the image.")
        OptionIconToggle(symbol: "paintbrush.pointed", title: "Load After Each Stroke", isOn: bind(\.paint.mixerBrush.loadAfterStroke),
                         help: "Reload the foreground color after each stroke")
        OptionIconToggle(symbol: "sparkles", title: "Clean After Each Stroke", isOn: bind(\.paint.mixerBrush.cleanAfterStroke),
                         help: "Clear the remaining paint before any automatic reload")
        OptionMenu(label: "Preset", selection: bind(\.paint.mixerBrush.preset), options: MixerBrushPreset.allCases,
                   title: \.displayName, help: "Choose a combination of Wet, Load and Mix", width: 140)
        ScrubField(label: "Wet", value: bind(\.paint.mixerBrush.wet), range: 0...1, scale: 100, unit: "%",
                   help: "How much color the brush picks up from the canvas")
        ScrubField(label: "Load", value: bind(\.paint.mixerBrush.load), range: 0...1, scale: 100, unit: "%",
                   help: "How much paint is available from the load")
        ScrubField(label: "Mix", value: bind(\.paint.mixerBrush.mix), range: 0...1, scale: 100, unit: "%",
                   help: "How much picked-up color mixes with the brush load")
        OptionToggle(title: "Sample All Layers", isOn: bind(\.paint.mixerBrush.sampleAllLayers),
                     help: "Pick up color from the visible image while painting the active layer")
    }

    @ViewBuilder
    private func sampledControls(_ kp: WritableKeyPath<ToolOptions, SampledBrushOptions>) -> some View {
        OptionMenu(label: "Sampling", selection: bind(kp.appending(path: \.sampling)), options: PaintSampling.allCases,
                   title: { switch $0 { case .continuous: "Continuous"; case .once: "Once"; case .backgroundSwatch: "Background Swatch" } },
                   help: "Sample at every dab, once per stroke, or from the background swatch", width: 125)
        OptionMenu(label: "Limits", selection: bind(kp.appending(path: \.limits)), options: PaintLimits.allCases,
                   title: { $0.rawValue.capitalized }, help: "Affect connected matches or every match under the brush", width: 115)
        ScrubField(label: "Tolerance", value: bind(kp.appending(path: \.tolerance)), range: 0...100, unit: "%",
                   help: "How different a pixel can be and still match")
    }

    private func bind<T>(_ kp: WritableKeyPath<ToolOptions, T>) -> Binding<T> {
        let session = session
        return Binding(get: { session.options[keyPath: kp] }, set: { session.options[keyPath: kp] = $0 })
    }
}

private struct PatternStampPicker: View {
    private let store = PatternPresetStore.shared

    var body: some View {
        let names = Dictionary(store.patterns.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        OptionMenu(label: "Pattern", selection: Binding(get: { store.selectedPattern?.id }, set: { store.selectedPatternID = $0 }),
                   options: store.patterns.map { Optional($0.id) }, title: { $0.flatMap { names[$0] } ?? "No Pattern" },
                   help: "Choose a preset from the Patterns panel", width: 120)
    }
}
