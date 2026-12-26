import Cocoa

class Throttler {
    private let delayInNanoseconds: UInt64
    // The first inventory can be requested while this static is being initialized. A throttle starting at 'now' delays launch by one second.
    private var slot = ThrottleSlot<() -> Void>()

    init(delayInMs: Int) {
        self.delayInNanoseconds = UInt64(delayInMs) * 1_000_000
    }

    func throttleOrProceed(_ block: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        switch slot.offer(block, nowNs: DispatchTime.now().uptimeNanoseconds, delayNs: delayInNanoseconds) {
            case .runNow: block()
            case .coalesce: break
            case .scheduleTail(let remainingNs):
                DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(remainingNs))) { [self] in
                    slot.takeTail(nowNs: DispatchTime.now().uptimeNanoseconds)?()
                }
        }
    }

    func reset() {
        dispatchPrecondition(condition: .onQueue(.main))
        slot.reset()
    }
}

final class WindowThrottler {
    private let delayInMs: Int
    private var windows = [CGWindowID: Throttler]()

    init(delayInMs: Int) { self.delayInMs = delayInMs }

    func run(_ id: CGWindowID, _ action: @escaping () -> Void) {
        if windows[id] == nil { windows[id] = Throttler(delayInMs: delayInMs) }
        windows[id]?.throttleOrProceed(action)
    }

    func cancel(_ id: CGWindowID) {
        windows.removeValue(forKey: id)?.reset()
    }
}

final class ThrottlerWithKey<Key: Hashable> {
    private let delayInNanoseconds: UInt64
    private let map = Locked([Key: ThrottleSlot<() -> Void>]())

    init(delayInMs: Int) {
        self.delayInNanoseconds = UInt64(delayInMs) * 1_000_000
    }

    func removeEntry(withKey key: Key) {
        map.withLock { $0[key] = nil }
    }

    func throttleOrProceed(key: Key, queue: LabeledOperationQueue, priority: Operation.QueuePriority = .normal, _ block: @escaping () -> Void) {
        let decision = map.withLock { map in
            map[key, default: ThrottleSlot()].offer(block, nowNs: DispatchTime.now().uptimeNanoseconds, delayNs: delayInNanoseconds)
        }
        switch decision {
            case .runNow: queue.addOperation(priority: priority, block)
            case .coalesce: break
            case .scheduleTail(let remaining): scheduleTail(key, remaining, queue, priority)
        }
    }

    private func scheduleTail(_ key: Key, _ remaining: UInt64, _ queue: LabeledOperationQueue, _ priority: Operation.QueuePriority) {
        queue.addOperationAfter(deadline: .now() + .nanoseconds(Int(remaining)), priority: priority) { [self] in
            let latest = map.withLock { $0[key]?.takeTail(nowNs: DispatchTime.now().uptimeNanoseconds) }
            latest?()
        }
    }
}
