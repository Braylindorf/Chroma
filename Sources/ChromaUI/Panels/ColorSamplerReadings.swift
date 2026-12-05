// The Info panel's colors, read at full resolution in the document's own color mode: the pixel at the pointer, and the
// square around each Color Sampler after a commit. Both read the merged image when Sample All Layers is on and
// otherwise the active layer.
import AppKit
import ChromaCore
import ChromaRender
import ChromaTools
import CryptoKit
import SwiftUI
import PrismColorApple

/// One color of the document in its own color mode: what the Info panel shows at the pointer and at each Color Sampler.
/// Every value comes from the same sample.
struct SamplerReading: Equatable, Sendable {
    struct Channel: Equatable, Sendable {
        var label: String
        var value: String
        /// Characters the channel's widest usual value takes.
        var width = 0

        /// The label and its value, filled out with digit-wide spaces so what follows keeps its place as digits change.
        var padded: String {
            label + "\u{A0}" + value + String(repeating: "\u{2007}", count: max(0, width - value.count))
        }
    }
    var channels: [Channel]
    /// The document color: numbers in the working profile (gray codes in Grayscale), shown through the document's
    /// profile like any stored color, or the sRGB preview of the inks in CMYK.
    var swatch: RGBA?
    var opacity: Float
    var lab: [Channel] = []
    /// "#RRGGBB" in RGB documents, for colors it can hold.
    var hex: String?

    var opacityText: String? { opacity < 0.999 ? "\(Int((opacity * 100).rounded()))%" : nil }

    static func describe(_ channels: [Channel]) -> String { channels.map { "\($0.label) \($0.value)" }.joined(separator: "  ") }
    static func padded(_ channels: [Channel]) -> String { channels.map(\.padded).joined(separator: "  ") }

    static let noPixels = "The active layer has no pixels to sample."

    /// False when only the active layer is sampled and it holds no pixels (a group, an adjustment, a fill).
    nonisolated static func hasSource(_ document: ChromaCore.Document, sampleAllLayers: Bool) -> Bool {
        sampleAllLayers || document.activeLayer.map { $0.raster != nil || $0.inkRaster != nil } ?? false
    }

    /// Reads every sampler of `document`, averaging a `size`-pixel square around each: the merged image when
    /// `sampleAllLayers` is on, otherwise the active layer's own pixels.
    nonisolated static func read(_ document: ChromaCore.Document, samplers: [ColorSampler], size: Int,
                                 sampleAllLayers: Bool = false) -> [UUID: SamplerReading] {
        let half = max(1, size | 1) / 2
        let reader = SampleReader()
        var out: [UUID: SamplerReading] = [:]
        for s in samplers {
            if Task.isCancelled { break }
            let area = IntRect(x: s.pixel.x - half, y: s.pixel.y - half, width: half * 2 + 1, height: half * 2 + 1)
            out[s.id] = reader.read(document, in: area, sampleAllLayers: sampleAllLayers)
        }
        return out
    }

    /// Straight native words in 0…65535.
    nonisolated fileprivate static func exact16(_ codes: SIMD4<Double>, mode: ColorMode, lab: LabConversion?) -> SamplerReading {
        let values = labChannels(codes / 65535, lab: lab)
        let channels: [Channel]
        if mode == .lab {
            channels = values
        } else {
            let names = mode == .grayscale ? ["Gray"] : ["R", "G", "B"]
            channels = names.enumerated().map { index, name in Channel(label: name, value: "\(Int(codes[index].rounded()))", width: 5) }
                + [Channel(label: "A", value: "\(Int(codes.w.rounded()))", width: 5)]
        }
        let color = RGBA(SIMD4<Float>(codes / 65535))
        return SamplerReading(channels: channels, swatch: color, opacity: color.a, lab: mode == .lab ? [] : values,
                              hex: hex(color, mode: mode))
    }

    /// A straight color of an 8-bit, half-float, 32-bit or Bitmap document.
    nonisolated fileprivate static func color(_ color: RGBA, document: ChromaCore.Document, lab: LabConversion?) -> SamplerReading {
        let values = labChannels(SIMD4<Double>(color.simd), lab: lab)
        let channels: [Channel]
        switch document.colorMode {
        case .grayscale, .bitmap:
            channels = [Channel(label: "K", value: percent(1 - color.r), width: 4)]
        case .lab:
            channels = values
        default:
            let thirtyTwo = document.bitDepth == .thirtyTwo
            func value(_ v: Float) -> String {
                thirtyTwo ? v.formatted(.number.precision(.fractionLength(4))) : "\(Int((clamp(v, 0, 1) * 255).rounded()))"
            }
            channels = zip(["R", "G", "B"], [color.r, color.g, color.b]).map {
                Channel(label: $0, value: value($1), width: thirtyTwo ? 6 : 3)
            }
        }
        return SamplerReading(channels: channels, swatch: color, opacity: color.a, lab: document.colorMode == .lab ? [] : values,
                              hex: hex(color, mode: document.colorMode))
    }

    /// Straight process inks in 0…1.
    nonisolated fileprivate static func inks(_ ink: SIMD4<Float>, alpha: Float, swatch: RGBA?, lab: LabConversion?) -> SamplerReading {
        SamplerReading(channels: ["C", "M", "Y", "K"].enumerated().map { Channel(label: $1, value: percent(ink[$0]), width: 4) },
                       swatch: swatch, opacity: alpha, lab: labChannels(SIMD4<Double>(ink), lab: lab))
    }

    nonisolated private static func hex(_ color: RGBA, mode: ColorMode) -> String? {
        guard mode == .rgb, [color.r, color.g, color.b].allSatisfy({ (0...1).contains($0) }) else { return nil }
        return "#" + color.hex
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
            return Channel(label: label, value: (rounded == 0 ? 0 : rounded).formatted(.number.precision(.fractionLength(0))),
                           width: index == 0 ? 3 : 4)
        }
    }

    nonisolated private static func percent(_ v: Float) -> String { "\(Int((clamp(v, 0, 1) * 100).rounded()))%" }
}

/// Reads colors at full resolution off the main actor. It keeps the profile conversions and the compositor between
/// reads, so use one at a time.
nonisolated final class SampleReader {
    private struct Conversions {
        let mode: ColorMode
        let working: String
        let press: SHA256.Digest?
        let lab: LabConversion?
        let inkPreview: InkColorTransform?

        init(_ document: ChromaCore.Document) {
            mode = document.colorMode
            working = document.colorProfile.digest
            press = document.cmykProfile?.digest
            lab = SamplerReading.labTransform(document)
            inkPreview = document.cmykProfile.flatMap { profile in
                (ColorProfile.sRGB.cgColorSpace.copyICCData() as Data?).flatMap {
                    try? InkColorTransform(sourceProfile: profile, destinationICC: $0)
                }
            }
        }

        func fits(_ document: ChromaCore.Document) -> Bool {
            mode == document.colorMode && working == document.colorProfile.digest && press == document.cmykProfile?.digest
        }
    }

    private let compositor = Compositor()
    private var conversions: Conversions?

    /// The mean color of `requested` within the canvas: of the merged image, or of the active layer's own pixels
    /// without its opacity, mask and effects. Nil outside the canvas and when the source can't be read.
    func read(_ document: ChromaCore.Document, in requested: IntRect, sampleAllLayers: Bool) -> SamplerReading? {
        let area = requested.intersection(document.bounds)
        guard !area.isEmpty else { return nil }
        if conversions?.fits(document) != true { conversions = Conversions(document) }
        let lab = conversions?.lab
        if document.colorMode == .cmyk {
            guard let mean = inks(document, in: area, sampleAllLayers: sampleAllLayers) else { return nil }
            let rgb = try? conversions?.inkPreview?.convert((0..<4).map { mean.ink[$0] })
            let swatch = rgb.map { RGBA(r: $0[0], g: $0[1], b: $0[2], a: mean.alpha) }
            return .inks(mean.ink, alpha: mean.alpha, swatch: swatch, lab: lab)
        }
        if !sampleAllLayers {
            guard let raster = document.activeLayer?.raster else { return nil }
            if let codes = raster.meanExact16Pixel(in: area) { return .exact16(codes, mode: document.colorMode, lab: lab) }
            var sum = SIMD4<Float>.zero
            area.forEachPixel { sum += raster.pixel(atDocument: $0) }
            return .color(RGBA(premultiplied: sum / Float(area.area)), document: document, lab: lab)
        }
        if document.exact16BitEditingUnavailableReason != nil {
            guard let color = try? compositor.meanCompositeColor(document, in: area) else { return nil }
            return .exact16(SIMD4<Double>(color.simd) * 65535, mode: document.colorMode, lab: lab)
        }
        // `samplePrecise` keeps 32-bit documents at Float32 (the readout shows four decimals).
        guard let sampled = try? compositor.samplePrecise(document, in: area), !sampled.colors.isEmpty else { return nil }
        let sum = sampled.colors.reduce(SIMD4<Float>.zero, +)
        return .color(RGBA(premultiplied: sum / Float(sampled.colors.count)), document: document, lab: lab)
    }

    /// Straight inks and coverage. One pixel of a layer keeps its stored recipe, even where it is transparent.
    private func inks(_ document: ChromaCore.Document, in area: IntRect, sampleAllLayers: Bool) -> (ink: SIMD4<Float>, alpha: Float)? {
        var sum = AssociatedInks()
        func add(_ sample: AssociatedInks) {
            sum.ink += sample.ink
            sum.alpha += sample.alpha
        }
        if sampleAllLayers {
            guard (try? document.validateInkStack()) != nil else { return nil }
            for y in area.minY..<area.maxY {
                for sample in document.mergedInkRow(at: IntPoint(x: area.x, y: y), width: area.width) { add(sample) }
            }
        } else {
            guard let raster = document.activeLayer?.inkRaster else { return nil }
            if area.area == 1 {
                let sample = raster.sample(at: area.origin), scale = 1 / Float(raster.format.maximum)
                return (SIMD4<Float>(sample.ink) * scale, Float(sample.alpha) * scale)
            }
            area.forEachPixel { add(AssociatedInks(raster.sample(at: $0), format: raster.format)) }
        }
        sum.ink /= Float(area.area)
        sum.alpha /= Float(area.area)
        return (sum.straight, sum.alpha)
    }
}

nonisolated private extension IntRect {
    func forEachPixel(_ body: (IntPoint) -> Void) {
        for y in minY..<maxY { for x in minX..<maxX { body(IntPoint(x: x, y: y)) } }
    }
}

/// The reading at the pointer. One read runs at a time, off the main actor, and only the newest position waits behind
/// it: a result for a position, document or setting that has been replaced is dropped. The position and its color are
/// published together, so the panel never shows one pixel's coordinates beside another's color.
@MainActor
@Observable
final class PointerReading {
    struct Key: Equatable {
        var revision: CompositeRevision
        var pixel: IntPoint
        var sampleAllLayers: Bool

        /// Nil while the pointer is off the canvas view.
        init?(_ session: EditorSession) {
            guard let location = session.pointerLocation else { return nil }
            revision = CompositeRevision(session)
            pixel = location.intPoint
            sampleAllLayers = session.options.paint.eyedropperSampleAllLayers
        }
    }

    struct Sample: Equatable, Sendable {
        var pixel: IntPoint
        var sampleAllLayers: Bool
        /// Nil outside the canvas, and when there is nothing to read.
        var reading: SamplerReading?
        var hasSource = true
    }

    /// Reads on its own executor, which a slow read can hold without delaying anything else.
    private actor Worker {
        private let reader = SampleReader()

        func read(_ document: ChromaCore.Document, at pixel: IntPoint, sampleAllLayers: Bool) -> Sample {
            Sample(pixel: pixel, sampleAllLayers: sampleAllLayers,
                   reading: reader.read(document, in: IntRect(x: pixel.x, y: pixel.y, width: 1, height: 1),
                                        sampleAllLayers: sampleAllLayers),
                   hasSource: SamplerReading.hasSource(document, sampleAllLayers: sampleAllLayers))
        }
    }

    private(set) var shown: Sample?
    @ObservationIgnored private var wanted: Key?
    @ObservationIgnored private var worker: Worker?
    @ObservationIgnored private var reading = false

    func follow(_ key: Key?, in session: EditorSession) {
        guard key != wanted else { return }
        wanted = key
        guard let key else { publish(nil); return }
        guard session.document.bounds.contains(key.pixel) else {
            publish(Sample(pixel: key.pixel, sampleAllLayers: key.sampleAllLayers))
            return
        }
        guard !reading else { return }
        reading = true
        Task { [weak self, weak session] in await self?.readUntilCurrent(session) }
    }

    /// The panel went away: nothing is read, and the compositor's caches go with the worker.
    func stop() {
        wanted = nil
        worker = nil
        publish(nil)
    }

    private func readUntilCurrent(_ session: EditorSession?) async {
        defer { reading = false }
        while let key = wanted, let document = session?.document, document.bounds.contains(key.pixel) {
            let worker = worker ?? Worker()
            self.worker = worker
            let sample = await worker.read(document, at: key.pixel, sampleAllLayers: key.sampleAllLayers)
            if key == wanted {
                publish(sample)
                return
            }
        }
    }

    private func publish(_ sample: Sample?) {
        if shown != sample { shown = sample }
    }
}

/// The readings for one session, refreshed when the composite, the samplers, the Sample Size or Sample All Layers change.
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
            sampleAllLayers = session.options.paint.eyedropperSampleAllLayers
        }
    }

    private(set) var readings: [UUID: SamplerReading] = [:]
    /// False when the samplers read the active layer and it has no pixels.
    private(set) var hasSource = true
    @ObservationIgnored private var key: Key?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Schedules a read for the session's current state; a newer request discards an older result.
    func refresh(_ session: EditorSession) {
        let document = session.document
        let key = Key(session: session, samplers: document.colorSamplers)
        guard key != self.key else { return }
        self.key = key
        task?.cancel()
        let hasSource = SamplerReading.hasSource(document, sampleAllLayers: key.sampleAllLayers)
        if self.hasSource != hasSource { self.hasSource = hasSource }
        guard !key.samplers.isEmpty, hasSource else {
            if !readings.isEmpty { readings = [:] }
            return
        }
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
                    let channels = reading.map { $0.channels + $0.lab }
                    let waiting = readings.hasSource ? "…" : "–"
                    HStack(spacing: Theme.space2) {
                        Text("#\(index + 1)").font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .frame(minWidth: 24, alignment: .leading)
                        if let swatch = reading?.swatch {
                            ColorChip(swatch, colors: session.layerRows.document.profile.interface.stored).frame(width: 16, height: 16)
                        }
                        Text(channels.map(SamplerReading.padded) ?? waiting)
                            .font(Theme.textData).foregroundStyle(Theme.fg)
                            .accessibilityLabel(channels.map(SamplerReading.describe) ?? waiting)
                        Spacer(minLength: 0)
                        if let opacity = reading?.opacityText {
                            Text(opacity).font(Theme.textData).foregroundStyle(Theme.muted)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .help("Color Sampler \(index + 1) at \(sampler.pixel.x), \(sampler.pixel.y)")
                }
                if !readings.hasSource { EmptyNote(text: SamplerReading.noPixels) }
            }
            .task(id: key) { readings.refresh(session) }
        }
    }
}
