// Pointer position delivery without per-move SwiftUI work.
//
// - `PointerFeed` (not observed) carries every position to AppKit readouts, which redraw once per frame;
// - `PointerPublisher` writes `EditorSession.pointerLocation` at most ~30 times a second, only when the
//   pixel under the pointer changes, and always lands the final position.
import ChromaCore
import Foundation
import QuartzCore

/// Latest pointer position in document coordinates for AppKit readouts. Not observed by SwiftUI.
@MainActor
public final class PointerFeed {
    public private(set) var location: CGPoint?
    /// Document size, so readouts can tell inside from outside without reading the document.
    public private(set) var documentSize: IntSize = .zero
    /// Called after every change (set by the status bar readout).
    var onChange: (() -> Void)?

    public init() {}

    func update(_ location: CGPoint?, documentSize: IntSize) {
        self.location = location
        self.documentSize = documentSize
        onChange?()
    }
}

/// Throttles writes of an observed value: at most one per `interval`, deduplicated by pixel, with a
/// trailing write so the last position always lands.
@MainActor
final class PointerPublisher {
    typealias Scheduler = (_ delay: Double, _ work: @escaping @MainActor () -> Void) -> Void

    let interval: Double
    private let publish: (CGPoint?) -> Void
    private let clock: () -> Double
    private let schedule: Scheduler
    private var lastPublish = -Double.infinity
    private var lastPixel: IntPoint??
    private var pending: CGPoint??
    private var scheduled = false

    init(interval: Double = 1.0 / 30, clock: @escaping () -> Double = { CACurrentMediaTime() },
         schedule: @escaping Scheduler = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
         },
         publish: @escaping (CGPoint?) -> Void) {
        self.interval = interval
        self.clock = clock
        self.schedule = schedule
        self.publish = publish
    }

    /// Offers a new position. Nil (pointer left the canvas) is written at once.
    func submit(_ p: CGPoint?) {
        guard let p else {
            pending = nil
            write(nil)
            return
        }
        let now = clock()
        if !scheduled, now - lastPublish >= interval {
            write(p)
            return
        }
        pending = .some(p)
        guard !scheduled else { return }
        scheduled = true
        schedule(max(0, lastPublish + interval - now)) { [weak self] in self?.flush() }
    }

    private func flush() {
        scheduled = false
        guard let p = pending else { return }
        pending = nil
        write(p)
    }

    private func write(_ p: CGPoint?) {
        lastPublish = clock()
        let pixel = p.map { IntPoint(x: Int($0.x.rounded(.down)), y: Int($0.y.rounded(.down))) }
        guard pixel != lastPixel else { return }
        lastPixel = .some(pixel)
        publish(p)
    }
}
