import AppKit

/// AppKit stops the main run loop whenever an event is posted, so that an app's event loop can take the event. The test
/// process has no event loop. Its `main` runs the run loop and exits with status 0 when that returns, even with tests
/// still running. Working with real sheets and windows can post events, depending on the Mac.
@MainActor enum MainRunLoop {
    /// Goes on running the loop when the one `main` started is about to return. Nothing waits behind it there, while a
    /// block on the run loop would keep the blocks queued after it from ever running. A loop that a test runs itself
    /// begins and ends in between, and has to give the test control back.
    private static let running: Void = {
        var loopsInside = 0
        let activities: CFRunLoopActivity = [.entry, .exit]
        // Last in order, so that what else ends with the loop, such as its autorelease pool, ends first.
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, .max) { _, activity in
            if activity == .entry { loopsInside += 1; return }
            if loopsInside > 0 { loopsInside -= 1; return }
            // A stop now ends only the inner run.
            while true { CFRunLoopRun() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
    }()

    /// Keeps the tests in this process running after a posted event. Call it before showing sheets on a window, and not
    /// from inside a run loop that the test runs itself.
    static func keepRunning() { running }
}
