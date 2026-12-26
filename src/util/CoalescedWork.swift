import Foundation

struct FIFO<Job> {
    private var incoming = [Job]()
    private var outgoing = [Job]()

    var isEmpty: Bool { incoming.isEmpty && outgoing.isEmpty }
    var count: Int { incoming.count + outgoing.count }

    mutating func append(_ job: Job) { incoming.append(job) }

    mutating func removeAll(where expired: (Job) -> Bool) {
        incoming.removeAll(where: expired)
        outgoing.removeAll(where: expired)
    }

    mutating func pop() -> Job? {
        if outgoing.isEmpty {
            swap(&incoming, &outgoing)
            outgoing.reverse()
        }
        return outgoing.popLast()
    }
}

final class RepaintCoalescer {
    enum Work { case selection, layout }

    private enum Layout {
        case urgent, ordinary(requestedAt: UInt64)

        func deadline(notBefore: UInt64) -> UInt64 {
            switch self {
            case .urgent: 0
            case .ordinary(let start):
                start.deadline(after: RepaintCoalescingPolicy.delayNs(nowNs: start, notBeforeNs: notBefore))
            }
        }
    }

    private struct Request {
        let selection: Bool
        let layout: Layout?
        let paint: (Work) -> Void

        init(layout: Layout, paint: @escaping (Work) -> Void) {
            self.paint = paint
            self.layout = layout
            selection = false
        }

        init(_ work: Work, urgent: Bool, merging previous: Self?, now: () -> UInt64, paint: @escaping (Work) -> Void) {
            self.paint = paint
            selection = work == .selection || previous?.selection == true
            switch work {
            case .selection: layout = previous?.layout
            case .layout: layout = urgent ? .urgent : previous?.layout ?? .ordinary(requestedAt: now())
            }
        }
    }

    private enum Phase: Equatable { case idle, armed(UInt64), painting }
    private let now: () -> UInt64
    private let arm: (UInt64, @escaping () -> Void) -> Void
    private let disarm: () -> Void
    private var phase = Phase.idle
    private var generation: UInt64 = 0
    private var pending: Request?
    private var notBefore: UInt64 = 0

    convenience init() {
        var timer: DispatchSourceTimer?
        self.init(now: { DispatchTime.now().uptimeNanoseconds }, arm: { deadline, fire in
            if timer == nil {
                timer = DispatchSource.makeTimerSource(queue: .main)
                timer?.resume()
            }
            timer?.setEventHandler(handler: fire)
            timer?.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline))
        }, disarm: { timer?.cancel(); timer = nil })
    }

    init(now: @escaping () -> UInt64, arm: @escaping (UInt64, @escaping () -> Void) -> Void,
         disarm: @escaping () -> Void) {
        self.now = now
        self.arm = arm
        self.disarm = disarm
    }

    func request(_ work: Work, urgent: Bool = false, paint: @escaping (Work) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        pending = Request(work, urgent: urgent, merging: pending, now: now, paint: paint)
        schedule()
    }

    func cancel() {
        dispatchPrecondition(condition: .onQueue(.main))
        generation &+= 1
        pending = nil
        notBefore = 0
        if phase != .painting { phase = .idle }
        disarm()
    }

    #if DEBUG
    func deferRepaints(milliseconds: Int) {
        dispatchPrecondition(condition: .onQueue(.main))
        notBefore = now().deadline(after: UInt64(min(5000, max(0, milliseconds))) * 1_000_000)
        schedule()
    }
    #endif

    private func schedule() {
        // AppKit may run a nested event loop during a resize.
        guard phase != .painting, let pending,
              let next = pending.selection ? 0 : pending.layout?.deadline(notBefore: notBefore),
              phase != .armed(next) else { return }
        generation &+= 1
        phase = .armed(next)
        arm(next) { [weak self, generation] in self?.fire(generation) }
    }

    private func fire(_ wake: UInt64) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard wake == generation, case .armed = phase, let request = pending else { return }
        phase = .idle
        let start = now()
        let layoutDue = request.layout.map { $0.deadline(notBefore: notBefore) <= start } ?? false
        guard layoutDue || request.selection else { return schedule() }
        pending = nil
        if !layoutDue, let layout = request.layout {
            pending = Request(layout: layout, paint: request.paint)
        }
        phase = .painting
        request.paint(layoutDue ? .layout : .selection)
        phase = .idle
        if layoutDue, generation == wake {
            let end = now()
            let cost = end >= start ? end - start : 0
            notBefore = end.deadline(after: RepaintCoalescingPolicy.quietAfterNs(paintCostNs: cost))
        }
        schedule()
    }
}

// Apply the reply before finishing the read so sustained input cannot starve the display.
final class BatchCoalescer<Key: Hashable> {
    private final class Read {
        var accepted: Set<Key>
        init(_ keys: Set<Key>) { accepted = keys }
    }

    private enum Phase {
        case idle, queued, reading(Read)
    }

    private var pending = Set<Key>()
    private var phase = Phase.idle
    private let enqueue: (@escaping () -> Void) -> Void
    private let read: (Set<Key>, @escaping () -> Void) -> Void

    init(enqueue: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
         read: @escaping (Set<Key>, @escaping () -> Void) -> Void) {
        self.enqueue = enqueue
        self.read = read
    }

    func request(_ keys: Set<Key>) {
        dispatchPrecondition(condition: .onQueue(.main))
        pending.formUnion(keys)
        scheduleIfNeeded()
    }

    func invalidate(_ keys: Set<Key>, retryInFlight: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard case .reading(let current) = phase else { return }
        if retryInFlight { pending.formUnion(current.accepted.intersection(keys)) }
        current.accepted.subtract(keys)
    }

    func cancel(_ key: Key) {
        dispatchPrecondition(condition: .onQueue(.main))
        if case .reading(let current) = phase { current.accepted.remove(key) }
        pending.remove(key)
    }

    func retain(_ keys: Set<Key>) {
        dispatchPrecondition(condition: .onQueue(.main))
        if case .reading(let current) = phase { current.accepted.formIntersection(keys) }
        pending.formIntersection(keys)
    }

    func accepts(_ key: Key) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        guard case .reading(let current) = phase else { return false }
        return current.accepted.contains(key)
    }

    private func scheduleIfNeeded() {
        guard case .idle = phase, !pending.isEmpty else { return }
        phase = .queued
        enqueue { [self] in
            dispatchPrecondition(condition: .onQueue(.main))
            guard case .queued = phase else { return }
            guard !pending.isEmpty else { phase = .idle; return }
            let batch = Read(pending)
            pending = []
            phase = .reading(batch)
            read(batch.accepted) { [self] in
                dispatchPrecondition(condition: .onQueue(.main))
                guard case .reading(let active) = phase, active === batch else { return }
                phase = .idle
                scheduleIfNeeded()
            }
        }
    }
}
