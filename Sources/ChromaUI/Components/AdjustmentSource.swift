// The image going into an adjustment: its histogram, and the colors picked from it.
import ChromaCore
import ChromaRender
import ChromaTools
import Observation
import SwiftUI

/// What an adjustment editor knows about the pixels it changes. An adjustment layer reads the image below it without
/// the layer itself. A dialog reads the layer or mask it edits as it was before the dialog opened. So neither the
/// histogram nor a picked color depends on the settings being edited.
@Observable
@MainActor
final class AdjustmentSource {
    enum Target: Equatable {
        case below(LayerID)
        /// The active layer's pixels, or its mask when that is the paint target.
        case activeLayer
    }

    /// A color to make black, gray or white.
    struct Pick: Equatable, Sendable {
        var point: TonePoint
        var color: SIMD3<Float>
    }

    private(set) var histogram: Histogram?
    /// Why the histogram couldn't be read.
    private(set) var problem: String?
    /// The point the next click on the image sets.
    private(set) var picking: TonePoint?
    /// Counts the picks made, so an editor that watches it sees every one. A pick can arrive before the interface has
    /// caught up with the one before it.
    private(set) var pickCount = 0

    /// Picks the editor hasn't applied yet, in the order of their clicks.
    @ObservationIgnored private var picks: [Pick] = []
    @ObservationIgnored private let target: Target
    @ObservationIgnored private var picker: CanvasPicker?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var revision: CompositeRevision?
    @ObservationIgnored private var worker: Worker?
    @ObservationIgnored private var lastPick: Task<Void, Never>?

    init(_ target: Target) { self.target = target }

    /// A grayscale image has one channel, so there is no gray to balance.
    func isOneChannel(in session: EditorSession) -> Bool {
        [.grayscale, .bitmap].contains(session.menuFacts.colorMode) || (target == .activeLayer && session.paintTarget == .mask)
    }

    // MARK: Histogram

    /// Reads the histogram again once the document stops changing. Nothing is read twice for one state of it.
    func refresh(_ session: EditorSession, debounce: Duration = .milliseconds(200)) {
        let current = CompositeRevision(session)
        guard current != revision else { return }
        revision = current
        reading?.cancel()
        reading = Task { [weak self, weak session] in
            if self?.histogram != nil { try? await Task.sleep(for: debounce) }
            guard !Task.isCancelled, let self, let session, let input = input(in: session) else { return }
            let worker = self.worker ?? Worker()
            self.worker = worker
            let result = await Result { try await worker.histogram(of: input) }
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let new):
                if new != histogram { histogram = new }
                if problem != nil { problem = nil }
            case .failure(let error):
                histogram = nil
                problem = "Couldn’t read the image: \(error)"
            }
        }
    }

    nonisolated fileprivate enum Input: Sendable {
        case composite(ChromaCore.Document)
        case pixels(RasterContent, in: ChromaCore.Document)
        case mask(LayerMask, canvas: IntRect)

        var canvas: IntRect {
            switch self {
            case .composite(let document), .pixels(_, let document): document.bounds
            case .mask(_, let canvas): canvas
            }
        }
    }

    private func input(in session: EditorSession) -> Input? {
        switch target {
        case .below(let layer): return session.document.inputOfAdjustment(layer).map(Input.composite)
        case .activeLayer:
            let document = session.committedDocument
            guard let layer = document.activeLayer else { return nil }
            if session.paintTarget == .mask { return layer.mask.map { .mask($0, canvas: document.bounds) } }
            guard let raster = layer.raster, let content = document.contentOfLayer(layer.id) else { return nil }
            return .pixels(raster, in: content)
        }
    }

    // MARK: Picking

    /// Turns the picker for `point` on, or off when it is on.
    func togglePicker(_ point: TonePoint, in session: EditorSession) {
        let wasOn = picking == point
        picker?.end()
        guard !wasOn else { return }
        picker = CanvasPicker(on: session) { [weak self, weak session] event in
            guard let self, let session, event.phase == .began else { return }
            pick(point, at: event.pixel, in: session)
        } onEnd: { [weak self] in
            self?.picker = nil
            self?.picking = nil
        }
        picking = point
    }

    /// The editor went away.
    func stop() {
        picker?.end()
        reading?.cancel()
        reading = nil
        revision = nil
        worker = nil
    }

    /// The editor applies each pick once.
    func takePicks() -> [Pick] {
        defer { picks = [] }
        return picks
    }

    private func pick(_ point: TonePoint, at pixel: IntPoint, in session: EditorSession) {
        guard session.document.bounds.contains(pixel) else {
            session.showMessage("Click inside the image to pick a color.")
            return
        }
        // Recording a change finishes the edits that tools hold, and a pick must leave them alone.
        session.finishReleasedPaint()
        if let tool = ToolID.allCases.first(where: { $0 != .crop && session.pendingTool(for: $0) != nil }) {
            session.showMessage("Finish or cancel the \(tool.displayName) edit before picking a color.")
            return
        }
        guard let input = input(in: session) else {
            session.showMessage(SamplerReading.noPixels)
            return
        }
        let half = clamp(session.options.paint.eyedropperSampleSize, 1, 101) / 2
        let area = IntRect(x: pixel.x - half, y: pixel.y - half, width: half * 2 + 1, height: half * 2 + 1)
        let worker = self.worker ?? Worker()
        self.worker = worker
        let started = picker, previous = lastPick
        lastPick = Task { [weak self, weak session] in
            await previous?.value
            let result = await Result { try await worker.color(of: input, in: area, at: pixel) }
            // The picker the click belonged to may have ended while the color was read.
            guard let self, let session, let started, picker === started else { return }
            switch result {
            case .success(let color?):
                picks.append(Pick(point: point, color: color))
                pickCount += 1
            case .success(nil): session.showMessage("That pixel is transparent. Click one with color.")
            case .failure(let error): session.showMessage("Couldn’t read that color: \(error)")
            }
        }
    }
}

/// Reads off the main actor, one thing at a time, with its own caches.
private actor Worker {
    private lazy var compositor = Compositor()
    private lazy var histograms = HistogramReader()

    func histogram(of input: AdjustmentSource.Input) throws -> Histogram {
        switch input {
        case .composite(let document), .pixels(_, let document):
            return try histograms.read(document, maxDimension: CompositeSampler.previewSide)
        case .mask(let mask, let canvas):
            let counts = mask.counts(in: canvas)
            // Histogram uses 32-bit bins. Keep the same scale for every level so the plot and Auto
            // see the same proportions, even when most of a large canvas lies outside the mask.
            let peak = counts.max() ?? 0
            let bins: [UInt32]
            if peak > Int(UInt32.max) {
                let scale = Double(UInt32.max) / Double(peak)
                bins = counts.map { UInt32((Double($0) * scale).rounded()) }
            } else {
                bins = counts.map { UInt32($0) }
            }
            return Histogram(red: bins, green: bins, blue: bins, luminosity: bins, pixelCount: canvas.area)
        }
    }

    /// The straight color at `pixel`, averaged over `area` by coverage at the source's own precision. Nil where the
    /// pixel itself is fully transparent.
    func color(of input: AdjustmentSource.Input, in area: IntRect, at pixel: IntPoint) throws -> SIMD3<Float>? {
        let area = area.intersection(input.canvas)
        switch input {
        case .composite(let document):
            let sampled = try compositor.samplePrecise(document, in: area)
            let center = (pixel.y - sampled.region.y) * sampled.region.width + pixel.x - sampled.region.x
            guard sampled.colors.indices.contains(center), sampled.colors[center].w > 0 else { return nil }
            return Self.mean(sampled.colors)
        case .pixels(let raster, _):
            func color(_ point: IntPoint) -> SIMD4<Double> {
                guard let words = raster.meanExact16Pixel(in: IntRect(origin: point, size: IntSize(width: 1, height: 1))) else {
                    return SIMD4<Double>(raster.pixel(atDocument: point))
                }
                let straight = words / 65535
                return SIMD4(straight.x * straight.w, straight.y * straight.w, straight.z * straight.w, straight.w)
            }
            guard color(pixel).w > 0 else { return nil }
            var colors: [SIMD4<Double>] = []
            for y in area.minY..<area.maxY { for x in area.minX..<area.maxX { colors.append(color(IntPoint(x: x, y: y))) } }
            return Self.mean(colors)
        case .mask(let mask, _):
            var sum = 0.0
            for y in area.minY..<area.maxY { for x in area.minX..<area.maxX { sum += Double(mask.code(atDocument: IntPoint(x: x, y: y))) } }
            return SIMD3(repeating: Float(sum / Double(area.area) / 65535))
        }
    }

    private static func mean(_ premultiplied: [SIMD4<some BinaryFloatingPoint & SIMDScalar>]) -> SIMD3<Float>? {
        var sum = SIMD4<Double>.zero
        for color in premultiplied { sum += SIMD4(Double(color.x), Double(color.y), Double(color.z), Double(color.w)) }
        guard sum.w > 0 else { return nil }
        return SIMD3(Float(sum.x / sum.w), Float(sum.y / sum.w), Float(sum.z / sum.w))
    }
}

private extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
