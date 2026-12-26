import Foundation

struct GestureTouch {
    // AppKit can reuse NSTouch identities as soon as the finger lifts.
    let id: String
    // Universal Control can forward an indirect touch with no readable position (#5499).
    let position: NSPoint?
    let isBegan: Bool

    init(id: String, position: CGPoint?, isBegan: Bool) {
        self.id = id
        self.position = position.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil }
        self.isBegan = isBegan
    }
}

struct GestureTracker {
    private var startPositions = [String: NSPoint]()

    var isEmpty: Bool { startPositions.isEmpty }

    mutating func prune(toTouchesDown ids: Set<String>) {
        if startPositions.contains(where: { !ids.contains($0.key) }) {
            startPositions = startPositions.filter { ids.contains($0.key) }
        }
    }

    @discardableResult
    mutating func isNewGesture(_ touches: [GestureTouch]) -> Bool {
        guard touches.contains(where: { $0.isBegan || startPositions[$0.id] == nil }) else { return false }
        for touch in touches {
            startPositions[touch.id] = touch.position
        }
        return true
    }

    func distances(_ touches: [GestureTouch]) -> [NSPoint] {
        touches.compactMap { touch in
            guard let position = touch.position, let start = startPositions[touch.id] else { return nil }
            return NSPoint(x: position.x - start.x, y: position.y - start.y)
        }
    }

    func averageDistance(_ touches: [GestureTouch]) -> NSPoint {
        let deltas = distances(touches)
        guard !deltas.isEmpty else { return .zero }
        let total = deltas.reduce(NSPoint.zero) { NSPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return NSPoint(x: total.x / CGFloat(deltas.count), y: total.y / CGFloat(deltas.count))
    }

    mutating func reset() {
        startPositions.removeAll(keepingCapacity: true)
    }

    mutating func rebase(_ touches: [GestureTouch], horizontally: Bool) {
        for touch in touches {
            guard let position = touch.position else { continue }
            if horizontally {
                startPositions[touch.id]?.x = position.x
            } else {
                startPositions[touch.id]?.y = position.y
            }
        }
    }
}

struct GestureTriggerKernel {
    static let minSwipeDistance: CGFloat = 0.015
    static let maxSwipeDistanceInWrongDirection: CGFloat = 0.1

    enum Fingers: Int { case three = 3, four = 4 }

    struct Swipe {
        let fingers: Fingers
        let horizontal: Bool
    }

    struct Frame {
        let activeTouches: [GestureTouch]
        let touchesDownIds: Set<String>
        let swipe: Swipe
        var fingersDown: Int { touchesDownIds.count }

        init(active: [GestureTouch], down: Set<String>, swipe: Swipe) {
            activeTouches = active
            touchesDownIds = down.union(active.lazy.map(\.id))
            self.swipe = swipe
        }
    }

    enum Outcome: Equatable {
        case ignore
        case trigger
    }

    private(set) var maxFingersDownDuringTrigger = 0

    private var triggerTracker = GestureTracker()
    private var nonFreshTracker = GestureTracker()
    private enum Phase { case tracking, claimedBySystem, offAxis }
    private var phase = Phase.tracking

    mutating func handle(_ frame: Frame) -> Outcome {
        if frame.fingersDown <= 1 {
            reset()
            return .ignore
        }
        guard phase == .tracking else { return .ignore }
        triggerTracker.prune(toTouchesDown: frame.touchesDownIds)
        nonFreshTracker.prune(toTouchesDown: frame.touchesDownIds)
        if hasDoneAnotherGesture(frame) {
            phase = .claimedBySystem
            return .ignore
        }
        guard frame.activeTouches.count == frame.swipe.fingers.rawValue else {
            triggerTracker.reset()
            return .ignore
        }
        return swipeCompleted(frame) ? .trigger : .ignore
    }

    mutating func reset() {
        triggerTracker.reset()
        nonFreshTracker.reset()
        phase = .tracking
        maxFingersDownDuringTrigger = 0
    }

    private mutating func hasDoneAnotherGesture(_ frame: Frame) -> Bool {
        let fresh = nonFreshTracker.isNewGesture(frame.activeTouches)
        guard !fresh, frame.activeTouches.count > frame.swipe.fingers.rawValue else { return false }
        return nonFreshTracker.distances(frame.activeTouches).contains {
            abs($0.x) >= Self.minSwipeDistance || abs($0.y) >= Self.minSwipeDistance
        }
    }

    private mutating func swipeCompleted(_ frame: Frame) -> Bool {
        guard !triggerTracker.isNewGesture(frame.activeTouches) else { return false }
        maxFingersDownDuringTrigger = max(maxFingersDownDuringTrigger, frame.fingersDown)
        let distances = triggerTracker.distances(frame.activeTouches)
        guard !distances.isEmpty else { return false }
        var allMoved = true
        for distance in distances {
            let (absX, absY) = (abs(distance.x), abs(distance.y))
            let onAxis = frame.swipe.horizontal ? absX : absY
            let offAxis = frame.swipe.horizontal ? absY : absX
            if offAxis >= Self.maxSwipeDistanceInWrongDirection {
                phase = .offAxis
                Logger.debug { "swipe cancelled: travelled \(offAxis) across its axis" }
                return false
            }
            if onAxis < Self.minSwipeDistance { allMoved = false }
        }
        guard allMoved else { return false }
        triggerTracker.reset()
        return true
    }
}
