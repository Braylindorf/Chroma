import AppKit
import ChromaCore
import ChromaTools
import SwiftUI

/// Present the sheet immediately. Only its requested swatch can delay the numeric fields.
struct SampledInkDialog: View {
    let target: ColorTarget
    let format: CMYKFormat
    let profile: CMYKProfile
    let recipe: PaintInk
    @State private var sampled: CMYKSample?

    var body: some View {
        if let initial = sampled ?? recipe.immediate {
            InkColorDialog(target: target, format: format, profile: profile, initial: initial)
        } else {
            ProgressView("Sampling ink…").padding(Theme.space4).task {
                let value = await Task.detached(priority: .userInitiated) { recipe.resolved() }.value
                if !Task.isCancelled { sampled = value }
            }
        }
    }
}

/// Edits an ink recipe by its percentages, with the new ink beside the one it opened with. The colors and the sliders'
/// gradients are the Color panel's, from the document's own profile.
struct InkColorDialog: View {
    let target: ColorTarget
    let format: CMYKFormat
    let profile: CMYKProfile
    let initial: CMYKSample
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var changed: Draft?
    @State private var hex = ""
    @State private var feedback: String?

    /// The recipe and the percentages that gave it. A typed percentage stays as typed, and an untouched ink keeps its code.
    private struct Draft {
        var sample: CMYKSample
        var percents: [Double]

        init(_ sample: CMYKSample, _ format: CMYKFormat) {
            self.sample = sample
            percents = (0..<4).map { Double(sample.ink[$0]) * 100 / Double(format.maximum) }
        }
    }

    private var draft: Draft { changed ?? Draft(initial, format) }

    /// The four inks, with enough decimals to name every code the document stores.
    private var channels: [ColorPanelMode.Channel] {
        ColorPanelMode.cmyk.channels.map { channel in
            var channel = channel
            channel.precision = format == .cmyk8 ? 2 : 3
            return channel
        }
    }

    var body: some View {
        let draft = draft, models = session.colorModels
        DialogFrame(title: target == .foreground ? "Foreground Ink" : "Background Ink", width: 560, onOK: {
            session.setInk(self.draft.sample, target: target)
            close()
        }, onCancel: { close() }) {
            HStack(alignment: .top, spacing: Theme.space4) {
                chips(draft.sample)
                VStack(spacing: Theme.space2) {
                    ForEach(channels.indices, id: \.self) { i in
                        HStack(spacing: Theme.space2) {
                            ColorChannelRow(channel: channels[i], gradient: models.gradient(i, of: draft.percents, in: .cmyk),
                                            value: percent(i), fieldWidth: 72)
                            Text(String(draft.sample.ink[i])).font(Theme.textData).foregroundStyle(Theme.muted)
                                .frame(width: 44, alignment: .trailing)
                                .help("The code the document stores, 0 to \(format.maximum)")
                                .accessibilityLabel("\(channels[i].name) code \(draft.sample.ink[i])")
                        }
                    }
                    let total = (0..<4).reduce(0.0) { $0 + Double(draft.sample.ink[$1]) * 100 / Double(format.maximum) }
                    FactRow(label: "Total ink", value: total.formatted(.number.precision(.fractionLength(0...2))) + "%")
                }
            }
            HStack(spacing: Theme.space2) {
                Button("K-only black") { set(.black(format)) }
                    .help("Full black ink and no cyan, magenta or yellow")
                Button("Paper white") { set(.paper(format)) }
                    .help("No ink at all")
                Spacer()
                TextField("sRGB hex", text: $hex)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.textData)
                    .frame(width: 96)
                    .help("An sRGB color as six hex digits, like 2F63C7")
                    .accessibilityLabel("sRGB hex")
                Button("Convert sRGB") { convertRGB() }
                    .help("Separate the sRGB color into inks with this document’s profile")
                    .disabled(because: RGBA(hex: hex) == nil ? "Enter an sRGB hex color." : nil)
            }
            .buttonStyle(ChromaButtonStyle())
            if let feedback { Text(feedback).font(Theme.textLabel).foregroundStyle(Theme.muted) }
            Text(profile.name).font(Theme.textLabel).foregroundStyle(Theme.muted)
        }
    }

    // MARK: Chips

    /// The new ink above the one the dialog opened with, as the press preview shows them.
    @ViewBuilder private func chips(_ sample: CMYKSample) -> some View {
        if let colors = try? InkPreviewTransforms.for(profile).preview([sample, initial], format: format) {
            HStack(alignment: .top, spacing: Theme.space2) {
                VStack(spacing: 0) {
                    chip(colors[0])
                        .accessibilityElement()
                        .accessibilityAddTraits(.isImage)
                        .accessibilityLabel("New ink")
                        .accessibilityValue(colorDescription(colors[0]))
                        .help("The ink you get with OK")
                    Button { set(initial) } label: { chip(colors[1]).contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Current ink")
                        .accessibilityValue(colorDescription(colors[1]))
                        .help("Click to go back to the current ink")
                }
                .frame(width: 72)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusSmall))
                .overlay(RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.lineStrong, lineWidth: 1).allowsHitTesting(false))
                VStack(alignment: .leading, spacing: 0) {
                    Text("New").frame(height: 48)
                    Text("Current").frame(height: 48)
                }
                .font(Theme.textLabel).foregroundStyle(Theme.muted)
                .accessibilityHidden(true)
            }
        }
    }

    private func chip(_ color: RGBA) -> some View {
        ZStack {
            if color.a < 1 { Checkerboard() }
            Rectangle().fill(color.swiftUIColor)
        }
        .frame(height: 48)
    }

    // MARK: Editing

    private func set(_ sample: CMYKSample) {
        changed = Draft(sample, format)
        feedback = nil
    }

    private func percent(_ i: Int) -> Binding<Double> {
        let precision = channels[i].precision
        return Binding(
            get: { NumberText.quantize(draft.percents[i], precision: precision) },
            set: { value in
                var edited = draft
                let value = NumberText.quantize(clamp(value, 0, 100), precision: precision)
                // A field that is only passed through hands back the number it shows.
                guard value != NumberText.quantize(edited.percents[i], precision: precision) else { return }
                edited.percents[i] = value
                edited.sample.ink[i] = UInt16((value / 100 * Double(format.maximum)).rounded())
                changed = edited
                feedback = nil
            })
    }

    private func convertRGB() {
        guard let rgb = RGBA(hex: hex) else { return }
        do {
            let value = try profile.separating(rgb, from: .sRGB, format: format)
            set(value)
            let distance = try profile.gamutDistance(rgb, separated: value, format: format)
            feedback = (distance > 2 ? "Outside print gamut" : "Within print gamut")
                + " (round-trip ΔE76 " + distance.formatted(.number.precision(.fractionLength(2))) + ")"
        } catch { feedback = error.localizedDescription }
    }
}
