import Foundation

/// One reschedulable main-queue timer per session. A selection can use the next turn while a
/// structural refresh is backing off. If both are due, the layout presents the selection too.
final class RepaintCoalescer {
    enum Work { case selection, layout }
    private let now: () -> UInt64
    private let arm: (UInt64, @escaping () -> Void) -> Void
    private let disarm: () -> Void
    private var deadline: UInt64?
    private enum Layout { case urgent, ordinary(requestedAt: UInt64) }
    private var pendingLayout: Layout?
    private var selectionPending = false
    private var notBefore: UInt64 = 0
    private var paint: ((Work) -> Void)?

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

    init(now: @escaping () -> UInt64, arm: @escaping (UInt64, @escaping () -> Void) -> Void, disarm: @escaping () -> Void) {
        self.now = now
        self.arm = arm
        self.disarm = disarm
    }

    func request(_ work: Work, urgent: Bool = false, paint: @escaping (Work) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        self.paint = paint
        switch work {
        case .selection: selectionPending = true
        case .layout:
            if urgent { pendingLayout = .urgent }
            else if pendingLayout == nil { pendingLayout = .ordinary(requestedAt: now()) }
        }
        schedule()
    }

    func cancel() {
        selectionPending = false
        pendingLayout = nil
        paint = nil
        if deadline != nil { disarm(); deadline = nil }
    }

    #if DEBUG
    func deferRepaints(milliseconds: Int) {
        notBefore = now() &+ UInt64(max(0, milliseconds)) * 1_000_000
        schedule()
    }
    #endif

    private var layoutDeadline: UInt64? {
        switch pendingLayout {
        case .urgent: return 0
        case .ordinary(let start): return start &+ RepaintCoalescingPolicy.delayNs(nowNs: start, notBeforeNs: notBefore)
        case nil: return nil
        }
    }

    private func schedule() {
        guard let next = selectionPending ? 0 : layoutDeadline, deadline != next else { return }
        deadline = next
        arm(next) { [weak self] in self?.fire() }
    }

    private func fire() {
        guard let paint else { return }
        deadline = nil
        let start = now()
        let layout = layoutDeadline.map { $0 <= start } ?? false
        guard layout || selectionPending else { return schedule() }
        if layout { pendingLayout = nil }
        selectionPending = false
        if pendingLayout == nil { self.paint = nil }
        paint(layout ? .layout : .selection)
        if layout {
            let end = now()
            notBefore = end &+ RepaintCoalescingPolicy.quietAfterNs(paintCostNs: end &- start)
        }
        schedule()
    }
}

/// Main-thread batching with one outstanding operation. Requests during a read form the next batch,
/// but do not invalidate its answer: apply it before calling `finish`, so continuous input makes progress.
/// Semantic changes can explicitly invalidate individual keys without discarding the rest of a batch.
final class BatchCoalescer<Key: Hashable> {
    private var pending = Set<Key>()
    private var current = Set<Key>()
    private var scheduledOrRunning = false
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
        if retryInFlight { pending.formUnion(current.intersection(keys)) }
        current.subtract(keys)
    }

    func cancel(_ key: Key) {
        dispatchPrecondition(condition: .onQueue(.main))
        current.remove(key)
        pending.remove(key)
    }

    /// Read before `finish`: a key is eligible only until a newer semantic event invalidates it.
    func accepts(_ key: Key) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        return current.contains(key)
    }

    private func scheduleIfNeeded() {
        guard !scheduledOrRunning, !pending.isEmpty else { return }
        scheduledOrRunning = true
        enqueue { [self] in
            guard !pending.isEmpty else { scheduledOrRunning = false; return }
            let batch = pending
            pending.removeAll(keepingCapacity: true)
            current = batch
            read(batch) { [self] in
                dispatchPrecondition(condition: .onQueue(.main))
                current.removeAll(keepingCapacity: true)
                scheduledOrRunning = false
                scheduleIfNeeded()
            }
        }
    }
}
