import Foundation

/// The input thread observes every delivered excursion. The main thread only needs the last point to draw.
final class HoverMovement {
    private let lock = NSLock()
    private var enabledSince: UInt64?
    private var origin: CGPoint?
    private var pastThreshold = false
    private var pending: CGPoint?

    func reset(enabledSince timestamp: UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        enabledSince = timestamp
        origin = nil
        pastThreshold = false
        pending = nil
    }

    /// Only the first pending point needs to wake the main thread.
    func record(_ point: CGPoint, at timestamp: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let enabledSince, timestamp >= enabledSince, allowsMovement(point) else { return false }
        let needsUpdate = pending == nil
        pending = point
        return needsUpdate
    }

    func takePending() -> CGPoint? {
        lock.lock()
        defer { lock.unlock() }
        let point = pending
        pending = nil
        return point
    }

    func allowsDrag(at point: CGPoint) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabledSince != nil && allowsMovement(point)
    }

    private func allowsMovement(_ point: CGPoint) -> Bool {
        if pastThreshold { return true }
        guard let origin else {
            self.origin = point
            return false
        }
        pastThreshold = hypot(point.x - origin.x, point.y - origin.y) > 25
        return pastThreshold
    }
}
