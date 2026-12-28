// Measures how busy the main thread is, from the main run loop's own wake/sleep transitions: everything between
// "after waiting" and "before waiting" (event handling, SwiftUI updates, Core Animation commits, timers) counts
// as busy. Installed only while the Performance HUD is visible or the responsiveness probe runs; it never wakes
// the run loop itself.
import CoreFoundation
import Foundation
import QuartzCore

@MainActor
final class MainThreadMonitor {
    static let shared = MainThreadMonitor()

    /// One awake period of the main run loop (CACurrentMediaTime seconds).
    struct Busy: Sendable { var start: Double; var end: Double }

    private var observer: CFRunLoopObserver?
    private var users = 0
    private var turnStart: Double?
    /// Busy periods in the last `window` seconds (for the HUD).
    private var recent: [Busy] = []
    private let window = 1.0
    /// A recording belongs to one probe scenario. A dropped drawable has no display time.
    struct Recording {
        struct Frame {
            let time: Double
            let input: Double?
            let viewportChangedAt: Double
        }

        let start: Double
        var busy: [Busy] = []
        var frames: [Frame] = []
        var droppedInputs: [Double?] = []
        var dropped: Int { droppedInputs.count }

        /// Frames are sorted by display time when recording stops. A retry or later
        /// preview of the same event must not count twice in the input distribution.
        func latencies(from begin: Double = 0, to end: Double = .infinity) -> [Double] {
            var seen: Set<Double> = []
            return frames.compactMap { frame in
                guard let t = frame.input, t >= max(start, begin), t < end, t <= frame.time,
                      seen.insert(t).inserted else { return nil }
                return frame.time - t
            }
        }

        /// Match only the exact event sent to the window. A later drag can carry the
        /// press in its composite without establishing when the press first appeared.
        func samples(for inputs: [Double]) -> (latencies: [Double], dropped: Int, missing: Int) {
            var latencies: [Double] = []
            var dropped = 0
            for t in inputs {
                if t >= start, let frame = frames.first(where: { $0.input == t && $0.time >= t }) {
                    latencies.append(frame.time - t)
                } else if droppedInputs.contains(t) {
                    dropped += 1
                }
            }
            return (latencies, dropped, inputs.count - latencies.count - dropped)
        }
    }
    private var recording: Recording?

    /// Drawable display timestamps and input-to-display latencies, in seconds.
    private(set) var presents: [Double] = []
    private(set) var lastLatency: Double?
    private var latestInputFrame = 0.0

    private init() {}

    // MARK: Lifetime

    /// Starts measuring; balanced by `release()`.
    func retain() {
        users += 1
        guard observer == nil else { return }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        let obs = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            MainActor.assumeIsolated { MainThreadMonitor.shared.runLoop(activity) }
        }
        // Order: run after Core Animation's commit observer so a turn's CA work counts as busy.
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        observer = obs
        turnStart = CACurrentMediaTime()
    }

    func release() {
        users = max(0, users - 1)
        guard users == 0, let obs = observer else { return }
        CFRunLoopObserverInvalidate(obs)
        observer = nil
        recent.removeAll()
        presents.removeAll()
        lastLatency = nil
        latestInputFrame = 0
        turnStart = nil
    }

    var isRunning: Bool { observer != nil }

    private func runLoop(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .afterWaiting {
            turnStart = now
        } else if let s = turnStart {
            // beforeWaiting (going to sleep) or exit (nested run loop ending): close the busy period.
            let b = Busy(start: s, end: now)
            turnStart = activity == .exit ? now : nil
            recent.append(b)
            recording?.busy.append(b)
            prune(now)
        }
    }

    private func prune(_ now: Double) {
        let cutoff = now - window
        if let i = recent.firstIndex(where: { $0.end >= cutoff }) { if i > 0 { recent.removeFirst(i) } } else { recent.removeAll() }
        if let i = presents.firstIndex(where: { $0 >= cutoff }) { if i > 0 { presents.removeFirst(i) } } else { presents.removeAll() }
    }

    // MARK: Readings

    /// Fraction of the last second the main thread was awake (0…1).
    func busyFraction() -> Double {
        let now = CACurrentMediaTime()
        prune(now)
        let cutoff = now - window
        var total = recent.reduce(0) { $0 + ($1.end - max($1.start, cutoff)) }
        if let s = turnStart { total += now - max(s, cutoff) }
        return min(max(total / window, 0), 1)
    }

    /// Presents in the last second, and their mean interval.
    func frameRate() -> (fps: Int, frameTime: Double?) {
        prune(CACurrentMediaTime())
        guard presents.count > 1, let first = presents.first, let last = presents.last else { return (presents.count, nil) }
        return (presents.count, (last - first) / Double(presents.count - 1))
    }

    // MARK: Frames and latency (fed by the canvas)

    /// The sample travels with its frame. Unrelated redraws contribute to FPS only.
    func notePresent(at time: Double, input: Double?, viewportChangedAt: Double) {
        guard observer != nil, time.isFinite else { return }
        guard time > 0 else {
            if let start = recording?.start, max(input ?? 0, viewportChangedAt) >= start {
                recording?.droppedInputs.append(input)
            }
            return
        }
        if let last = presents.last, last > time {
            presents.insert(time, at: presents.firstIndex { $0 > time } ?? presents.endIndex)
        } else { presents.append(time) }
        if let start = recording?.start, time >= start {
            recording?.frames.append(.init(time: time, input: input, viewportChangedAt: viewportChangedAt))
        }
        guard let input, input > 0, input <= time, time >= latestInputFrame else { return }
        latestInputFrame = time
        lastLatency = time - input
    }

    // MARK: Recording (probe)

    func startRecording() { recording = Recording(start: CACurrentMediaTime()) }

    func stopRecording() -> Recording {
        var result = recording ?? Recording(start: CACurrentMediaTime())
        recording = nil
        if let s = turnStart { result.busy.append(Busy(start: s, end: CACurrentMediaTime())) }
        result.frames.sort { $0.time < $1.time }
        return result
    }
}

extension [MainThreadMonitor.Busy] {
    /// Busy seconds that fall inside [from, to).
    func busy(from: Double, to: Double) -> Double {
        var total = 0.0
        for b in self where b.end > from && b.start < to {
            total += Swift.min(b.end, to) - Swift.max(b.start, from)
        }
        return total
    }
}
