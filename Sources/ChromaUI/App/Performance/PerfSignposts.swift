// Signposts that let Instruments attribute main-thread time to input handling, commits, panel refreshes and
// overlay drawing.
//
// Record with: xctrace record --template 'Time Profiler' --instrument os_signpost --attach <pid>
// (subsystem "com.bsuite.chroma"). Signposts cost a few nanoseconds when nothing is recording.
import Foundation
import os

/// Signpost categories for main-thread work.
nonisolated enum PerfSignpost {
    static let subsystem = "com.bsuite.chroma"
    /// Pointer, tablet, scroll and key events reaching the canvas.
    static let input = OSSignposter(subsystem: subsystem, category: "input")
    /// `EditorSession.commit`, `perform`, undo/redo restores.
    static let commit = OSSignposter(subsystem: subsystem, category: "commit")
    /// Panel model refreshes and thumbnail rendering.
    static let panels = OSSignposter(subsystem: subsystem, category: "panels")
    /// Canvas overlay rebuilds and draws.
    static let overlay = OSSignposter(subsystem: subsystem, category: "overlay")
    /// The responsiveness probe's measured windows (to cut a profile down to them).
    static let probe = OSSignposter(subsystem: subsystem, category: "probe")

    /// Runs `body` inside a signpost interval.
    @inline(__always)
    static func measure<T>(_ signposter: OSSignposter, _ name: StaticString, _ body: () throws -> T) rethrows -> T {
        guard signposter.isEnabled else { return try body() }
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        defer { signposter.endInterval(name, state) }
        return try body()
    }
}
