import Cocoa

/// Pure pool-selection for outgoing AX queries: which bounded queue (`AXCallScheduler`) a call runs on,
/// given whether the target app is unresponsive and whether the call is bulk-scan inventory work. Holds no
/// state and touches no queues, threads, or timing, so the lane decision stays unit-testable (same pattern
/// as `SelectionResolver`). The event-classification helpers that used to live here (coalescing, the MRU
/// fast path, de-dup keys) were removed with the AX event pipeline — WindowServer now owns window-state
/// routing (see `src/windowserver/`).
enum AxQueryRouting {
    /// the bounded pool an outgoing AX query runs on (see `AXCallScheduler`).
    enum Pool: Equatable { case firstTry, scan, retry }

    /// A timed-out (unresponsive) app is quarantined to `retry` regardless of caller; otherwise the bursty
    /// periodic inventory is isolated on `scan`, and everything else is an event-driven `firstTry`.
    static func pool(unresponsive: Bool, scan: Bool) -> Pool {
        if unresponsive { return .retry }
        return scan ? .scan : .firstTry
    }
}

/// Why an AX call produced no answer. The two are handled differently by `AXCallScheduler`: only
/// `.appUnresponsive` is worth retrying. See `AXUIElement.throwIfNotSuccess`.
enum AxError: Error {
    /// `.cannotComplete` — the messaging timeout expired on a busy app. Retryable.
    case appUnresponsive
    /// any other AX error — a dead element, an unimplemented attribute, an app refusing the API. Permanent
    /// for this call: retrying re-asks a question that cannot be answered, and marking the app unresponsive
    /// for it quarantines a process that is answering fine.
    case noAnswer
}

/// One backlog per saturated process. Alternate when both classes have work so a stream
/// of focus notifications cannot starve window discovery. FIFO within each class.
struct AxBacklog<Job> {
    // Draining a large burst must not shift the remaining closures on every release
    // while holding the lock shared by all processes.
    private struct FIFO {
        private var incoming = [Job]()
        private var outgoing = [Job]()

        var isEmpty: Bool { incoming.isEmpty && outgoing.isEmpty }

        mutating func append(_ job: Job) { incoming.append(job) }

        mutating func pop() -> Job? {
            if outgoing.isEmpty {
                swap(&incoming, &outgoing)
                outgoing.reverse()
            }
            return outgoing.popLast()
        }
    }

    private var focus = FIFO()
    private var ordinary = FIFO()
    private var preferFocus = true

    var isEmpty: Bool { focus.isEmpty && ordinary.isEmpty }

    mutating func append(_ job: Job, focus urgent: Bool) {
        if urgent { focus.append(job) } else { ordinary.append(job) }
    }

    mutating func next() -> Job? {
        guard !isEmpty else { return nil }
        if ordinary.isEmpty || (preferFocus && !focus.isEmpty) {
            preferFocus = false
            return focus.pop()
        }
        preferFocus = true
        return ordinary.pop()
    }
}
