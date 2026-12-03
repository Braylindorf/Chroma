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
    /// Every busy period since `startRecording()` (probe), nil when not recording.
    private var recording: [Busy]?

    /// Present timestamps (canvas frames committed) and input→present latencies.
    private(set) var presents: [Double] = []
    private(set) var lastLatency: Double?
    private var pendingInput: Double?
    private var latencies: [Double]?
    /// Present timestamps since `startRecording()` (probe), nil when not recording.
    private var recordedPresents: [Double]?
    /// Presents of the last finished recording.
    private(set) var lastRecordedPresents: [Double] = []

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
            recording?.append(b)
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

    /// The canvas received input at `time` (an event timestamp on the CACurrentMediaTime clock).
    func noteInput(at time: Double) {
        guard observer != nil, pendingInput == nil else { return }
        pendingInput = time
    }

    /// The canvas committed a frame.
    func notePresent() {
        guard observer != nil else { return }
        let now = CACurrentMediaTime()
        presents.append(now)
        recordedPresents?.append(now)
        if let t = pendingInput {
            lastLatency = now - t
            latencies?.append(now - t)
            pendingInput = nil
        }
    }

    // MARK: Recording (probe)

    func startRecording() {
        recording = []
        latencies = []
        recordedPresents = []
    }

    /// Ends a recording and returns its busy periods and latencies.
    func stopRecording() -> (busy: [Busy], latencies: [Double]) {
        defer { recording = nil; latencies = nil; lastRecordedPresents = recordedPresents ?? []; recordedPresents = nil }
        var r = recording ?? []
        if let s = turnStart { r.append(Busy(start: s, end: CACurrentMediaTime())) }
        return (r, latencies ?? [])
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
