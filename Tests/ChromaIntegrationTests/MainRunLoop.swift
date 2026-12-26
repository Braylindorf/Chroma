import AppKit
import Synchronization
import Testing

/// AppKit stops the main run loop whenever an event is posted, so that an app's event loop can take the event. The test
/// process has no event loop. Its `main` runs the run loop and exits with status 0 when that returns, even with tests
/// still running. Working with real sheets and windows can post events, depending on the Mac.
@MainActor enum MainRunLoop {
    private static let running: Void = {
        // A stop now ends only the inner run.
        performOutsideTests { while true { CFRunLoopRun() } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }()

    /// Runs `body` on the main run loop, but outside the main queue, which a nested run loop would leave blocked. A test
    /// that runs the loop itself can reach the block first. It has to get control back, so `body` waits until after it.
    nonisolated fileprivate static func performOutsideTests(_ body: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
            let isInsideTest = withUnsafeCurrentTask { $0 != nil }
            if isInsideTest { performOutsideTests(body) } else { body() }
        }
    }

    /// Keeps the tests in this process running after a posted event. Call it before showing sheets on a window.
    static func keepRunning() { running }
}

@MainActor @Suite struct MainRunLoopTests {
    private func spin() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }

    /// An endless `body` would never give the test that spins the loop control back.
    @Test func aTestThatRunsTheLoopIsLeftFirst() async throws {
        let ran = Mutex(false)
        MainRunLoop.performOutsideTests { ran.withLock { $0 = true } }
        spin()
        #expect(!ran.withLock { $0 })
        #expect(await eventually { ran.withLock { $0 } })
    }

    /// Without `keepRunning` the process ends here, and the run has no summary.
    @Test func aPostedEventLeavesTheTestsRunning() async throws {
        MainRunLoop.keepRunning()
        let app = NSApplication.shared
        for number in 0..<3 {
            let event = try #require(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                        windowNumber: 0, context: nil, subtype: 0, data1: number, data2: 0))
            app.postEvent(event, atStart: false)
            try await Task.sleep(for: .milliseconds(20))
            let posted = app.nextEvent(matching: .applicationDefined, until: nil, inMode: .default, dequeue: true)
            #expect(posted?.data1 == number)
        }
    }
}
