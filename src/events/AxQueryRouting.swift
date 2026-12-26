import Cocoa

// Reading our own AX elements invokes AppKit on the caller's thread. NativeWindowSource owns those windows.
struct RemoteAXProcess {
    static let localPID = ProcessInfo.processInfo.processIdentifier
    let pid: pid_t

    init?(_ pid: pid_t) {
        guard pid > 0, pid != Self.localPID else { return nil }
        self.pid = pid
    }
}

enum AxQuery: Hashable {
    enum WindowRead: CaseIterable { case describe, end, liveness, adopt, titleAndTabs }
    case window(CGWindowID, WindowRead)
    case discoveries, surfaces, inactiveTabs, badges
    case activationFocus, postFocus, discoveryFocus, restoredFocus
    case subscribe(AxNotificationCapability)
    case resolve(AxNotificationCapability)
    case title(ObjectIdentifier)
    case created(ObjectIdentifier)
    case dock(MissionControlState)

    enum Kind { case focus, event, scan }
    enum Pool { case firstTry, scan, retry }
    enum Priority { case focus, discovery, ordinary }

    func priority(retrying: Bool) -> Priority {
        if self == .discoveries { return .discovery }
        return !retrying && kind == .focus ? .focus : .ordinary
    }

    var kind: Kind {
        switch self {
        case .activationFocus, .postFocus: return .focus
        case .resolve(let capability): return capability == .focusedTabChanged ? .event : .focus
        case .surfaces, .inactiveTabs, .discoveries, .window(_, .describe), .window(_, .titleAndTabs): return .scan
        case .window(_, .end), .window(_, .liveness), .window(_, .adopt), .badges, .discoveryFocus, .restoredFocus,
             .subscribe, .title, .created, .dock: return .event
        }
    }

    func pool(unresponsive: Bool) -> Pool {
        if unresponsive { return .retry }
        return kind == .scan ? .scan : .firstTry
    }
}

enum AxError: Error {
    // AX returns .cannotComplete on a messaging timeout. Other failures need not quarantine the process.
    case appUnresponsive
    case noAnswer
}

struct AxBacklog<Job> {
    private var focus = FIFO<Job>()
    private var discovery = FIFO<Job>()
    private var ordinary = FIFO<Job>()
    private var preferFocus = true
    private var preferDiscovery = true

    var isEmpty: Bool { focus.isEmpty && discovery.isEmpty && ordinary.isEmpty }

    mutating func append(_ job: Job, priority: AxQuery.Priority) {
        switch priority {
        case .focus: focus.append(job)
        case .discovery: discovery.append(job)
        case .ordinary: ordinary.append(job)
        }
    }

    // One publication can identify hundreds of windows. Alternate it with individual reads
    // while leaving every other turn available for the user's active window.
    mutating func next() -> Job? {
        guard !isEmpty else { return nil }
        if !focus.isEmpty && (preferFocus || (discovery.isEmpty && ordinary.isEmpty)) {
            preferFocus = false
            return focus.pop()
        }
        preferFocus = true
        if !discovery.isEmpty && (preferDiscovery || ordinary.isEmpty) {
            preferDiscovery = false
            return discovery.pop()
        }
        preferDiscovery = true
        return ordinary.pop()
    }
}

struct AxRequests<Work> {
    struct Request {
        let pid: pid_t
        let work: Work
        let key: AxQuery
        fileprivate let generation: UInt64
    }

    enum Admission { case run, superseded, cancelled }
    private enum Phase {
        case ready
        case backingOff
    }
    private struct Active {
        let request: Request
        var phase = Phase.ready
        var failures = 0
        var pending: Request?
    }
    private var active = [pid_t: [AxQuery: Active]]()
    private var nextGeneration: UInt64 = 0
    private var unresponsive = Set<pid_t>()

    var outstanding: Int { active.values.reduce(0) { $0 + $1.values.count { $0.phase == .ready } } }

    mutating func submit(key: AxQuery, pid: pid_t, work: Work) -> Request? {
        nextGeneration += 1
        let request = Request(pid: pid, work: work, key: key, generation: nextGeneration)
        if active[pid]?[key] != nil {
            active[pid]?[key]?.pending = request
            return nil
        }
        active[pid, default: [:]][key] = Active(request: request)
        return request
    }

    func admission(_ request: Request) -> Admission {
        guard let entry = active[request.pid]?[request.key], entry.request.generation == request.generation else { return .cancelled }
        return entry.phase == .backingOff && entry.pending != nil ? .superseded : .run
    }

    func pool(for request: Request) -> AxQuery.Pool {
        request.key.pool(unresponsive: unresponsive.contains(request.pid))
    }

    enum Result { case success, unanswered, expired, superseded, busy(retry: Bool) }
    enum Next {
        case cancelled
        case retry(delayNs: UInt64)
        case finished(Request?)
    }

    mutating func finish(_ request: Request, _ result: Result) -> Next {
        guard var entry = active[request.pid]?[request.key], entry.request.generation == request.generation else { return .cancelled }
        var inheritedFailures = 0
        switch result {
        case .success:
            unresponsive.remove(request.pid)
        case .unanswered, .expired: break
        case .superseded: inheritedFailures = entry.failures
        case .busy(let retry):
            unresponsive.insert(request.pid)
            if retry {
                let delay = RetryPolicy.backoffDelayNs(retryCount: entry.failures)
                entry.failures += 1
                entry.phase = .backingOff
                active[request.pid]?[request.key] = entry
                return .retry(delayNs: delay)
            }
        }
        active[request.pid]?[request.key] = entry.pending.map { Active(request: $0, failures: inheritedFailures) }
        if active[request.pid]?.isEmpty == true { active[request.pid] = nil }
        return .finished(entry.pending)
    }

    mutating func remove(window: CGWindowID, pid: pid_t) {
        guard active[pid] != nil else { return }
        Self.remove(window, from: &active[pid, default: [:]])
        if active[pid]?.isEmpty == true { active[pid] = nil }
    }

    private static func remove(_ window: CGWindowID, from requests: inout [AxQuery: Active]) {
        for read in AxQuery.WindowRead.allCases { requests[.window(window, read)] = nil }
    }

    mutating func processExited(_ pid: pid_t) {
        active[pid] = nil
        unresponsive.remove(pid)
    }
}

struct AxProcessSlots<Job> {
    static var limit: Int { 3 }
    private var running = [pid_t: Int]()
    private var waiting = [pid_t: AxBacklog<Job>]()

    mutating func admit(_ job: Job, pid: pid_t, priority: AxQuery.Priority) -> Bool {
        guard running[pid, default: 0] < Self.limit else {
            waiting[pid, default: AxBacklog()].append(job, priority: priority)
            return false
        }
        running[pid, default: 0] += 1
        return true
    }

    mutating func release(_ pid: pid_t) -> Job? {
        guard let count = running[pid] else { preconditionFailure("Releasing an unoccupied AX slot") }
        if let next = waiting[pid]?.next() {
            if waiting[pid]?.isEmpty == true { waiting[pid] = nil }
            return next
        }
        running[pid] = count == 1 ? nil : count - 1
        return nil
    }

    mutating func processExited(_ pid: pid_t) { waiting[pid] = nil }
}
