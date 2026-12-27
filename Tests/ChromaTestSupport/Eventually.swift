import Foundation

/// Waits until `done` holds, and says whether it did. Every test in the suite takes turns on the main actor, so on a
/// busy machine a minute can pass between two checks. The wait therefore gives up only after `seconds` and after
/// enough checks for background work to have reported back in between. `step` runs before each check.
@MainActor func eventually(within seconds: Double = 60, step: () -> Void = {}, _ done: () throws -> Bool) async rethrows -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    var checks = 0
    while try !done() {
        if checks >= 400, ContinuousClock.now >= end { return false }
        checks += 1
        step()
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}
