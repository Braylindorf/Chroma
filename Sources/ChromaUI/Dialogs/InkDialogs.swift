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

struct InkColorDialog: View {
    let target: ColorTarget
    let format: CMYKFormat
    let profile: CMYKProfile
    let initial: CMYKSample
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var changed: CMYKSample?
    @State private var hex = ""
    @State private var feedback: String?

    private var sample: CMYKSample { changed ?? initial }
    private static let channels = ["Cyan", "Magenta", "Yellow", "Black"]

    var body: some View {
        DialogFrame(title: target == .foreground ? "Foreground Ink" : "Background Ink", onOK: {
            session.setInk(sample, target: target)
            close()
        }, onCancel: { close() }) {
            ForEach(0..<4) { c in
                LabeledContent(Self.channels[c]) {
                    TextField("Percent", value: Binding(
                        get: { Double(sample.ink[c]) * 100 / Double(format.maximum) },
                        set: { value in
                            guard value.isFinite else { return }
                            var updated = sample
                            updated.ink[c] = UInt16((clamp(value, 0, 100) / 100 * Double(format.maximum)).rounded())
                            changed = updated
                            feedback = nil
                        }), format: .number.precision(.fractionLength(0...4)))
                        .multilineTextAlignment(.trailing)
                    Text("%")
                    Text(String(sample.ink[c])).font(Theme.textData).foregroundStyle(Theme.muted)
                }
            }
            let total = (0..<4).reduce(0.0) { $0 + Double(sample.ink[$1]) * 100 / Double(format.maximum) }
            FactRow(label: "Total ink", value: total.formatted(.number.precision(.fractionLength(0...2))) + "%")
            HStack {
                Button("K-only black") { changed = .black(format); feedback = nil }
                Button("Paper white") { changed = .paper(format); feedback = nil }
            }
            HStack {
                TextField("sRGB hex", text: $hex)
                Button("Convert sRGB") { convertRGB() }
                    .disabled(because: RGBA(hex: hex) == nil ? "Enter an sRGB hex color." : nil)
            }
            if let feedback { Text(feedback).font(Theme.textLabel).foregroundStyle(Theme.muted) }
            Text(profile.name).font(Theme.textLabel).foregroundStyle(Theme.muted)
        }
    }

    private func convertRGB() {
        guard let rgb = RGBA(hex: hex) else { return }
        do {
            let value = try profile.separating(rgb, from: .sRGB, format: format)
            changed = value
            let distance = try profile.gamutDistance(rgb, separated: value, format: format)
            feedback = (distance > 2 ? "Outside print gamut" : "Within print gamut")
                + " (round-trip ΔE76 " + distance.formatted(.number.precision(.fractionLength(2))) + ")"
        } catch { feedback = error.localizedDescription }
    }
}

struct InkPosterizeDialog: View {
    @Environment(EditorSession.self) private var session
    @Environment(\.closeDialog) private var close
    @State private var levels = 4
    var body: some View {
        DialogFrame(title: "Posterize", okDisabledReason: session.pixelEditProblem, onOK: {
            session.applyAdjustment(.posterize(levels: levels))
            close()
        }, onCancel: { close() }) {
            Stepper("Levels per plate  \(levels)", value: $levels, in: 2...255)
        }
    }
}
