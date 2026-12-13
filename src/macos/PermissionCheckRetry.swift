import Foundation

/// A temporary denial on a running installation must not spend a restart attempt (D-04).
/// The permission itself changes immediately. Only the restart waits for confirmation.
struct AccessibilityRevocation {
    enum Decision: Equatable {
        case none
        case verify(after: TimeInterval)
        case restart
    }

    private var deadline: TimeInterval?

    mutating func review(_ answer: PermissionStatus?, now: TimeInterval) -> Decision {
        guard let answer else { return .none }
        guard answer == .notGranted else { deadline = nil; return .none }
        let due = deadline ?? (now + 1)
        deadline = due
        return now < due ? .verify(after: due - now) : .restart
    }
}

/// A timeout says nothing about the grant. Retry that read at most three times, and let a newer
/// permission event or user choice invalidate the old retry. Owned by the serial permissions queue.
struct PermissionCheckRetry {
    private(set) var generation = UInt64(0)
    private var attempt = 0

    mutating func begin() {
        generation += 1
        attempt = 0
    }

    mutating func nextDelay(unknown: Bool) -> TimeInterval? {
        guard unknown else { begin(); return nil }
        guard attempt < 3 else { return nil }
        let delay = TimeInterval(1 << attempt)
        attempt += 1
        return delay
    }
}
