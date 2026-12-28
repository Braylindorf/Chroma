import ChromaCore
import CoreGraphics

struct BrushSample: Equatable, Sendable {
    var position: CGPoint
    var pressure: Float
    var tilt: CGPoint
    var timestamp: Double
    let constrainsLine: Bool

    init(_ event: ToolEvent, allowsStraightDrag: Bool = false) {
        position = event.location
        tilt = event.tilt
        timestamp = event.timestamp
        constrainsLine = allowsStraightDrag && event.modifiers.contains(.shift)
        pressure = event.isTablet ? clamp(event.pressure, 0, 1) : 1
    }

    /// Position and pressure define a vertex. Tilt and time travel with the sample.
    func hasSamePathPoint(as other: Self) -> Bool {
        position == other.position && pressure == other.pressure
    }

    func interpolated(to other: Self, at t: CGFloat) -> Self {
        var result = self
        result.position = position + (other.position - position) * t
        result.tilt = tilt + (other.tilt - tilt) * t
        result.timestamp = timestamp + (other.timestamp - timestamp) * t
        result.pressure += (other.pressure - pressure) * Float(t)
        return result
    }
}

/// A pulled-string input stabilizer followed by Catmull–Rom and arc-length dab spacing.
/// A curved segment is finalized with one sample of lookahead.
struct BrushPath {
    private enum Axis { case horizontal, vertical }

    private let settings: BrushSettings
    private var previous: BrushSample
    private var start: BrushSample
    private var pending: BrushSample?
    private var straightAxis: Axis?
    private var distanceSinceDab: CGFloat = 0
    private var distanceToNextDab: CGFloat
    private(set) var latest: BrushSample
    private(set) var lastDab: BrushSample

    init(start: BrushSample, settings: BrushSettings) {
        self.settings = settings
        self.previous = start
        self.start = start
        self.latest = start
        self.lastDab = start
        self.distanceToNextDab = Self.spacing(settings, start)
    }

    static func diameter(_ settings: BrushSettings, _ sample: BrushSample) -> Double {
        let size = clamp(settings.diameter, 1, 5_000)
        return settings.pressureControlsSize ? max(1, size * Double(sample.pressure)) : size
    }

    private static func spacing(_ settings: BrushSettings, _ sample: BrushSample) -> CGFloat {
        diameter(settings, sample) * clamp(settings.spacing, 0.01, 10)
    }

    /// Both native storage layouts turn the same ordered device samples into the same dabs.
    mutating func accept(_ input: BrushStroke.Input, shape: BrushTipShape, into dabs: inout [BrushSample]) {
        switch input {
        case .start(let end):
            if let end { line(to: end, into: &dabs) }
        case .drag(let sample):
            if appendStraight(sample, final: false, into: &dabs) == nil {
                appendStationaryPressure(sample, into: &dabs)
                append(sample, into: &dabs)
            }
        case .pathLine(let sample):
            // Vector geometry already defines the centerline. Keep the dab spacing across chords.
            emitLine(from: latest, to: sample, into: &dabs)
            latest = sample
        case .pathBreak(let end, let next):
            accept(.finish(end, usePreviousPressure: false), shape: shape, into: &dabs)
            self = BrushPath(start: next, settings: settings)
            dabs.append(next)
        case .finish(let end, let usePreviousPressure):
            var sample = end ?? latest
            if usePreviousPressure {
                sample.pressure = latest.pressure
                // Some pens stop reporting tilt along with pressure as they lift.
                if sample.tilt == .zero { sample.tilt = latest.tilt }
            }
            if let constrained = appendStraight(sample, final: true, into: &dabs) {
                sample = constrained
            } else {
                appendStationaryPressure(sample, into: &dabs)
                finish(at: sample, into: &dabs)
            }
            if shape == .aliased, lastDab.position.intPoint != sample.position.intPoint,
               dabs.last?.hasSamePathPoint(as: sample) != true {
                dabs.append(sample)
            }
        case .repeatDab: dabs.append(latest)
        }
    }

    /// Shift locks the dominant axis of the first movement until it is released.
    /// Finish the preceding freehand curve at the join and space later dabs along the axis.
    private mutating func appendStraight(_ raw: BrushSample, final: Bool,
                                         into dabs: inout [BrushSample]) -> BrushSample? {
        guard raw.constrainsLine else { straightAxis = nil; return nil }
        if straightAxis == nil {
            let delta = raw.position - latest.position
            guard delta != .zero else { return nil }
            finish(at: latest, into: &dabs)
            straightAxis = abs(delta.x) >= abs(delta.y) ? .horizontal : .vertical
        }
        var sample = raw
        if straightAxis == .horizontal { sample.position.y = latest.position.y }
        else { sample.position.x = latest.position.x }
        appendStationaryPressure(sample, into: &dabs)
        emitLine(from: latest, to: sample, into: &dabs)
        if final { stampLineEnd(sample, into: &dabs) }
        previous = sample
        start = sample
        latest = sample
        return sample
    }

    private func appendStationaryPressure(_ sample: BrushSample, into dabs: inout [BrushSample]) {
        if (settings.pressureControlsSize || settings.pressureControlsOpacity),
           sample.position == latest.position, sample.pressure > latest.pressure {
            dabs.append(sample)
        }
    }

    mutating func append(_ raw: BrushSample, into dabs: inout [BrushSample]) {
        var sample = raw
        if raw.position != latest.position {
            let tether = min(clamp(settings.diameter, 1, 5_000) / 2, 30) * clamp(settings.smoothing, 0, 1)
            let delta = raw.position - latest.position
            let distance = delta.length
            sample.position = distance > tether ? raw.position - delta * (tether / distance) : latest.position
        }
        appendFiltered(sample, into: &dabs)
    }

    /// Bound temporary dab generation before expanding a long jump or very tight spacing.
    func canPreviewTail(to sample: BrushSample) -> Bool {
        guard let pending, !sample.constrainsLine else { return false }
        let length = start.position.distance(to: pending.position) + pending.position.distance(to: sample.position)
        let spacing = min(Self.spacing(settings, start), Self.spacing(settings, pending), Self.spacing(settings, sample))
        return length <= min(512, 512 * spacing)
    }

    mutating func finish(at sample: BrushSample, into dabs: inout [BrushSample]) {
        appendFiltered(sample, into: &dabs)
        if let end = pending {
            emitCurve(end: end, next: end, into: &dabs)
            pending = nil
        }
    }

    mutating func line(to sample: BrushSample, into dabs: inout [BrushSample]) {
        emitLine(from: start, to: sample, into: &dabs)
        stampLineEnd(sample, into: &dabs)
        previous = sample
        start = sample
        latest = sample
    }

    private mutating func stampLineEnd(_ sample: BrushSample, into dabs: inout [BrushSample]) {
        if lastDab.position != sample.position {
            dabs.append(sample)
            lastDab = sample
            distanceSinceDab = 0
            distanceToNextDab = Self.spacing(settings, sample)
        }
    }

    private mutating func appendFiltered(_ sample: BrushSample, into dabs: inout [BrushSample]) {
        // The stabilizer can map several device events to one vertex. Keep the latest
        // device information without advancing the curve's one-vertex lookahead.
        guard !sample.hasSamePathPoint(as: latest) else {
            latest = sample
            return
        }
        if let end = pending { emitCurve(end: end, next: sample, into: &dabs) }
        pending = sample
        latest = sample
    }

    private mutating func emitCurve(end: BrushSample, next: BrushSample, into dabs: inout [BrushSample]) {
        let begin = start
        let chord = end.position - begin.position
        let length = chord.length
        if length > 0 {
            // Cap tangents by the chord so two nearby events amid long jumps cannot
            // produce a loop or a long overshoot.
            let a = (end.position - previous.position) * 0.5
            let b = (next.position - begin.position) * 0.5
            let m0 = a * min(1, length / max(a.length, 0.0001))
            let m1 = b * min(1, length / max(b.length, 0.0001))
            let bend = (m0 - chord).length + (m1 - chord).length
            let steps = clamp(Int((bend * 2).squareRoot().rounded(.up)), 2, 32)
            var last = begin
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let t2 = t * t, t3 = t2 * t
                var point = begin.interpolated(to: end, at: t)
                point.position = begin.position + chord * (3 * t2 - 2 * t3)
                    + m0 * (t3 - 2 * t2 + t) + m1 * (t3 - t2)
                emitLine(from: last, to: point, into: &dabs)
                last = point
            }
        }
        previous = begin
        start = end
    }

    private mutating func emitLine(from a: BrushSample, to b: BrushSample, into dabs: inout [BrushSample]) {
        let length = a.position.distance(to: b.position)
        guard length > 0 else { return }
        var travel = distanceToNextDab - distanceSinceDab
        var lastTravel = -distanceSinceDab
        while travel <= length + 0.000001 {
            let dab = a.interpolated(to: b, at: min(travel / length, 1))
            dabs.append(dab)
            lastDab = dab
            lastTravel = travel
            distanceToNextDab = Self.spacing(settings, dab)
            travel += distanceToNextDab
        }
        distanceSinceDab = max(0, length - lastTravel)
    }
}
