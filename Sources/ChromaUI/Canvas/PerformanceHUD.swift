// View ▸ Show Performance HUD: a small readout in the canvas's top-right corner with canvas frame rate and
// frame time, main-thread busy time over the last second, input-to-frame latency and memory footprint.
//
// It costs nothing while hidden (no timer, no run-loop observer). While shown it samples twice a second;
// numbers change in place without animation, in a fixed-width box so nothing shifts.
import AppKit
import Darwin
import Observation

/// App-wide HUD switch (persisted; off by default).
@Observable
@MainActor
final class PerformanceHUDSettings {
    static let shared = PerformanceHUDSettings()
    private static let key = "chroma.showPerformanceHUD"

    var isVisible: Bool {
        didSet { if persists { defaults.set(isVisible, forKey: Self.key) } }
    }
    /// False for scripted runs (the probe), which must not change the user's settings.
    @ObservationIgnored var persists = true
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isVisible = defaults.bool(forKey: Self.key)
    }
}

/// The HUD itself. Not interactive: clicks and the pointer pass through to the canvas.
final class PerformanceHUDView: NSView {
    struct Reading: Equatable {
        var fps: Int
        var frameTime: Double?
        var gpuFrameTime: Double?
        var gpuRefinementTime: Double?
        var mainBusy: Double
        var latency: Double?
        var footprintMB: Double
    }

    private static let rowHeight: CGFloat = 17
    static let size = CGSize(width: 196, height: 6 * rowHeight + 2 * Theme.space2)
    var gpuTimes: (() -> (Double?, Double?))?
    private var timer: Timer?
    private var reading: Reading?
    private let monitor = MainThreadMonitor.shared

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Performance")
    }
    required init?(coder: NSCoder) { nil }

    /// Starts sampling while the view is in a window and shown.
    func setActive(_ on: Bool) {
        guard on != (timer != nil) else { return }
        if on {
            monitor.retain()
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sample() }
            }
            t.tolerance = 0.1
            RunLoop.main.add(t, forMode: .common)
            timer = t
            sample()
        } else {
            timer?.invalidate()
            timer = nil
            monitor.release()
            reading = nil
        }
    }

    private func sample() {
        let f = monitor.frameRate()
        let (gpuFrame, gpuRefinement) = gpuTimes?() ?? (nil, nil)
        let r = Reading(fps: f.fps, frameTime: f.frameTime, gpuFrameTime: gpuFrame, gpuRefinementTime: gpuRefinement, mainBusy: monitor.busyFraction(), latency: monitor.lastLatency,
                        footprintMB: Self.footprintMB())
        guard r != reading else { return }
        reading = r
        needsDisplay = true
        setAccessibilityValue(lines(r).map { "\($0.0) \($0.1)" }.joined(separator: ", "))
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private func lines(_ r: Reading) -> [(String, String)] {
        let frame = r.frameTime.map { String(format: "%.1f ms", $0 * 1000) } ?? "idle"
        let memory = r.footprintMB >= 1024 ? String(format: "%.2f GB", r.footprintMB / 1024) : String(format: "%.0f MB", r.footprintMB)
        return [
            ("Canvas", "\(frame) · \(r.fps) fps"),
            ("GPU canvas", r.gpuFrameTime.map { String(format: "%.1f ms", $0) } ?? "–"),
            ("GPU refinement", r.gpuRefinementTime.map { String(format: "%.1f ms", $0) } ?? "–"),
            ("Main thread", String(format: "%.0f%% busy", r.mainBusy * 100)),
            ("Input → frame", r.latency.map { String(format: "%.0f ms", $0 * 1000) } ?? "–"),
            ("Memory", memory),
        ]
    }

    private static let labelFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    override func draw(_ dirtyRect: NSRect) {
        guard let r = reading else { return }
        let box = bounds.insetBy(dx: 0.5, dy: 0.5)
        let shape = NSBezierPath(roundedRect: box, xRadius: Theme.radius, yRadius: Theme.radius)
        NSColor(Theme.surface).withAlphaComponent(0.94).setFill()
        shape.fill()
        NSColor(Theme.line).setStroke()
        shape.lineWidth = 1
        shape.stroke()

        let pad = Theme.space2
        let label: [NSAttributedString.Key: Any] = [.font: Self.labelFont, .foregroundColor: NSColor(Theme.muted)]
        let value: [NSAttributedString.Key: Any] = [.font: Self.valueFont, .foregroundColor: NSColor(Theme.fg)]
        for (i, (name, text)) in lines(r).enumerated() {
            let y = pad + CGFloat(i) * Self.rowHeight
            NSAttributedString(string: name, attributes: label).draw(at: CGPoint(x: pad + 2, y: y))
            let v = NSAttributedString(string: text, attributes: value)
            v.draw(at: CGPoint(x: bounds.width - pad - 2 - v.size().width, y: y))
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
