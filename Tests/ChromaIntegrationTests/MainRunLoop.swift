import AppKit
import Synchronization
import Testing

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

@MainActor @Suite struct MainRunLoopTests {
    private func spin() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }

    /// Without `keepRunning` the process ends here, and the run has no summary. One test, because only the first call in a
    /// process sets anything up.
    @Test func aPostedEventHoldsUpNeitherTheTestsNorWhatTheyQueue() async throws {
        MainRunLoop.keepRunning()
        let app = NSApplication.shared
        for number in 0..<3 {
            let event = try #require(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                        windowNumber: 0, context: nil, subtype: 0, data1: number, data2: 0x4368726F))
            app.postEvent(event, atStart: false)
            // A loop that the test runs itself comes back.
            spin()
            // What is queued when the loop stops still runs.
            let ran = Mutex(0)
            for _ in 0..<2 { CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) { ran.withLock { $0 += 1 } } }
            #expect(await eventually { ran.withLock { $0 } == 2 })
            try await Task.sleep(for: .milliseconds(20))
            // Anything else in the queue isn't this test's.
            var posted = app.nextEvent(matching: .applicationDefined, until: nil, inMode: .default, dequeue: true)
            while let other = posted, other.data2 != event.data2 {
                posted = app.nextEvent(matching: .applicationDefined, until: nil, inMode: .default, dequeue: true)
            }
            #expect(posted?.data1 == number)
        }
    }
}
