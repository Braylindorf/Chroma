import AppKit
@testable import ChromaTestSupport
import Synchronization
import Testing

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
