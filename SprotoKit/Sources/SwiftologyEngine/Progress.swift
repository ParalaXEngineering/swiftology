import Foundation

/// Throttle at the producer, before crossing to the runner or the main actor. Always report final counts too.
struct ProgressThrottle {
    private var last: ContinuousClock.Instant?

    mutating func ready() -> Bool {
        let now = ContinuousClock.now
        guard last.map({ now - $0 < .milliseconds(250) }) != true else { return false }
        last = now
        return true
    }
}
