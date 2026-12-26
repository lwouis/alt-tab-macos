import Foundation

final class HoverMovement {
    private enum Phase {
        case waiting
        case anchored(CGPoint)
        case moving(pending: CGPoint?)

        mutating func allows(_ point: CGPoint) -> Bool {
            guard point.x.isFinite, point.y.isFinite else { return false }
            switch self {
            case .moving: return true
            case .waiting:
                self = .anchored(point)
                return false
            case .anchored(let origin):
                guard hypot(point.x - origin.x, point.y - origin.y) > 25 else { return false }
                self = .moving(pending: nil)
                return true
            }
        }
    }

    private struct Session {
        let start: UInt64
        var phase = Phase.waiting
    }

    private let session = Locked<Session?>(nil)

    func reset(enabledSince timestamp: UInt64?) {
        session.snapshot = timestamp.map { Session(start: $0) }
    }

    func record(_ point: CGPoint, at timestamp: UInt64) -> Bool {
        session.withLock { session in
            guard let start = session?.start, timestamp >= start, session?.phase.allows(point) == true else { return false }
            defer { session?.phase = .moving(pending: point) }
            if case .moving(.some) = session?.phase { return false }
            return true
        }
    }

    func takePending() -> CGPoint? {
        session.withLock { session in
            guard case .moving(let pending) = session?.phase else { return nil }
            session?.phase = .moving(pending: nil)
            return pending
        }
    }

    func allowsDrag(at point: CGPoint) -> Bool {
        session.withLock { $0?.phase.allows(point) ?? false }
    }
}
