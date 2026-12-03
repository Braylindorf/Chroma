// Color Samplers average the sample square after a commit, using native words,
// the full-resolution composite or merged inks.
import AppKit
import ChromaCore
import ChromaRender
import ChromaTools
import SwiftUI
import PrismColorApple

/// One sampler's values in the document's color mode.
struct SamplerReading: Equatable, Sendable {
    struct Channel: Equatable, Sendable {
        var label: String
        var value: String
    }
    var channels: [Channel]
    /// The averaged document color: numbers in the working profile (gray codes in Grayscale), shown through the
    /// document's profile like any stored color; nil when the stack can't be read.
    var swatch: RGBA?
    var opacity: Float
    var lab: [Channel] = []

    /// Reads every sampler of `document`, averaging a `size`-pixel square around each.
    nonisolated static func read(_ document: ChromaCore.Document, samplers: [ColorSampler], size: Int,
                                 sampleAllLayers: Bool = false) -> [UUID: SamplerReading] {
        let half = max(1, size | 1) / 2
        func area(_ s: ColorSampler) -> IntRect {
            IntRect(x: s.pixel.x - half, y: s.pixel.y - half, width: half * 2 + 1, height: half * 2 + 1)
                .intersection(document.bounds)
        }
        var out: [UUID: SamplerReading] = [:]
        let lab = labTransform(document)
        if document.colorMode == .cmyk {
            guard (try? document.validateInkStack()) != nil else { return [:] }
            for s in samplers {
                let rect = area(s)
                guard !rect.isEmpty else { continue }
                var ink = SIMD4<Float>.zero, alpha: Float = 0
                for y in rect.minY..<rect.maxY {
                    for x in rect.minX..<rect.maxX {
                        let sample = document.mergedInks(at: IntPoint(x: x, y: y))
                        ink += sample.ink
                        alpha += sample.alpha
                    }
                }
                let n = Float(rect.area)
                var mean = AssociatedInks()
                mean.ink = ink / n
                mean.alpha = alpha / n
                let straight = mean.straight
                let names = ["C", "M", "Y", "K"]
                out[s.id] = SamplerReading(
                    channels: (0..<4).map { Channel(label: names[$0], value: percent(straight[$0])) },
                    swatch: nil, opacity: mean.alpha, lab: labChannels(SIMD4<Double>(straight), lab: lab))
            }
            return out
        }
        let composite = sampleAllLayers && document.exact16BitEditingUnavailableReason != nil
        if !composite, let raster = document.activeLayer?.raster, raster.surface.format == .rgba16u {
            for sampler in samplers {
                if let codes = raster.meanExact16Pixel(in: area(sampler)) {
                    out[sampler.id] = exact16(codes, mode: document.colorMode, lab: lab)
                }
            }
            return out
        }
        let compositor = Compositor()
        if composite {
            for sampler in samplers {
                if Task.isCancelled { break }
                if let color = try? compositor.meanCompositeColor(document, in: area(sampler)) {
                    out[sampler.id] = exact16(SIMD4<Double>(color.simd) * 65535, mode: document.colorMode, lab: lab)
                }
            }
            return out
        }
        for s in samplers {
            let rect = area(s)
            // `samplePrecise` keeps 32-bit documents at Float32 (the readout shows four decimals).
            guard !rect.isEmpty, let sampled = try? compositor.samplePrecise(document, in: rect), !sampled.colors.isEmpty
            else { continue }
            let sum = sampled.colors.reduce(SIMD4<Float>.zero, +)
            let color = RGBA(premultiplied: sum / Float(sampled.colors.count))
            let values = labChannels(SIMD4<Double>(color.simd), lab: lab)
            let channels: [Channel]
            switch document.colorMode {
            case .grayscale, .bitmap:
                channels = [Channel(label: "K", value: percent(1 - color.r))]
            case .lab:
                channels = values
            default:
                let thirtyTwo = document.bitDepth == .thirtyTwo
                func value(_ v: Float) -> String {
                    thirtyTwo ? v.formatted(.number.precision(.fractionLength(4))) : "\(Int((clamp(v, 0, 1) * 255).rounded()))"
                }
                channels = [Channel(label: "R", value: value(color.r)), Channel(label: "G", value: value(color.g)),
                            Channel(label: "B", value: value(color.b))]
            }
            out[s.id] = SamplerReading(channels: channels, swatch: color, opacity: color.a,
                                       lab: document.colorMode == .lab ? [] : values)
        }
        return out
    }

    nonisolated static func exact16(_ codes: SIMD4<Double>, mode: ColorMode, lab: LabConversion?) -> SamplerReading {
        let values = labChannels(codes / 65535, lab: lab)
        let channels: [Channel]
        if mode == .lab {
            channels = values
        } else {
            let names = mode == .grayscale ? ["Gray"] : ["R", "G", "B"]
            channels = names.enumerated().map { index, name in Channel(label: name, value: "\(Int(codes[index].rounded()))") }
                + [Channel(label: "A", value: "\(Int(codes.w.rounded()))")]
        }
        return SamplerReading(channels: channels, swatch: RGBA(SIMD4<Float>(codes / 65535)),
                              opacity: Float(codes.w / 65535), lab: mode == .lab ? [] : values)
    }

    nonisolated static func labTransform(_ document: ChromaCore.Document) -> LabConversion? {
        guard document.colorMode != .bitmap else { return nil }
        let profile = document.cmykProfile?.appleProfile ?? document.colorProfile.apple
        return try? LabConversion(profile: profile, direction: .deviceToLab,
                                  options: InkConversionSettings(compensateBlack: false).options())
    }

    nonisolated static func labChannels(_ sample: SIMD4<Double>, lab: LabConversion?) -> [Channel] {
        guard let value = try? lab?.convert(sample) else { return [] }
        return ["L", "a", "b"].enumerated().map { index, label in
            let rounded = value[index].rounded()
            return Channel(label: label, value: (rounded == 0 ? 0 : rounded).formatted(.number.precision(.fractionLength(0))))
        }
    }

    /// Uses native working samples at the pointer, including exact words and native ink values.
    nonisolated static func pointerLab(_ document: ChromaCore.Document, at point: IntPoint, fallback: RGBA?) -> [Channel] {
        guard document.bounds.contains(point), let lab = labTransform(document) else { return [] }
        let sample: SIMD4<Double>
        if document.colorMode == .cmyk {
            sample = SIMD4<Double>(document.mergedInks(at: point).straight)
        } else if let raster = document.activeLayer?.raster {
            if let words = raster.exact16Pixel(at: point) {
                sample = SIMD4<Double>(words) / 65535
            } else {
                sample = SIMD4<Double>(RGBA(premultiplied: raster.pixel(atDocument: point)).simd)
            }
        } else if let fallback {
            sample = SIMD4<Double>(fallback.simd)
        } else {
            return []
        }
        return labChannels(sample, lab: lab)
    }

    nonisolated private static func percent(_ v: Float) -> String { "\(Int((clamp(v, 0, 1) * 100).rounded()))%" }
}

/// The readings for one session, refreshed when the composite, the samplers or the Sample Size change.
@MainActor
@Observable
final class ColorSamplerReadings {
    private static let table = NSMapTable<EditorSession, ColorSamplerReadings>.weakToStrongObjects()

    static func `for`(_ session: EditorSession) -> ColorSamplerReadings {
        if let existing = table.object(forKey: session) { return existing }
        let readings = ColorSamplerReadings()
        table.setObject(readings, forKey: session)
        return readings
    }

    struct Key: Equatable {
        var revision: CompositeRevision
        var samplers: [ColorSampler]
        var size: Int
        var sampleAllLayers: Bool

        init(session: EditorSession, samplers: [ColorSampler]) {
            revision = CompositeRevision(session)
            self.samplers = samplers
            size = session.options.paint.eyedropperSampleSize
            sampleAllLayers = session.menuFacts.exact16Reason != nil && session.options.paint.eyedropperSampleAllLayers
        }
    }

    private(set) var readings: [UUID: SamplerReading] = [:]
    @ObservationIgnored private var key: Key?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Schedules a read for the session's current state; a newer request discards an older result.
    func refresh(_ session: EditorSession) {
        let document = session.document
        let key = Key(session: session, samplers: document.colorSamplers)
        guard key != self.key else { return }
        self.key = key
        task?.cancel()
        guard !key.samplers.isEmpty else { readings = [:]; return }
        task = Task { [weak self] in
            let work = Task.detached(priority: .utility) {
                SamplerReading.read(document, samplers: key.samplers, size: key.size, sampleAllLayers: key.sampleAllLayers)
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, self.key == key else { return }
            if self.readings != result { self.readings = result }
        }
    }

    /// Waits for the scheduled read (tests).
    func settle() async { await task?.value }
}

/// Info panel: one row per Color Sampler, numbered as on the canvas.
struct ColorSamplerSection: View {
    @Environment(EditorSession.self) private var session

    var body: some View {
        let samplers = session.snapshot.colorSamplers
        if !samplers.isEmpty {
            let readings = ColorSamplerReadings.for(session)
            let key = ColorSamplerReadings.Key(session: session, samplers: samplers)
            PanelSection(title: "Color Samplers") {
                ForEach(Array(samplers.enumerated()), id: \.element.id) { index, sampler in
                    let reading = readings.readings[sampler.id]
                    HStack(spacing: Theme.space2) {
                        Text("#\(index + 1)").font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .frame(minWidth: 24, alignment: .leading)
                        if let swatch = reading?.swatch {
                            ColorChip(swatch, colors: session.layerRows.document.profile.interface.stored).frame(width: 16, height: 16)
                        }
                        Text(reading.map { ($0.channels + $0.lab).map { "\($0.label) \($0.value)" }.joined(separator: "  ") } ?? "…")
                            .font(Theme.textData).foregroundStyle(Theme.fg)
                        Spacer(minLength: 0)
                        if let reading, reading.opacity < 0.999 {
                            Text("\(Int((reading.opacity * 100).rounded()))%").font(Theme.textData).foregroundStyle(Theme.muted)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .help("Color Sampler \(index + 1) at \(sampler.pixel.x), \(sampler.pixel.y)")
                }
            }
            .task(id: key) { readings.refresh(session) }
        }
    }
}
