import Cocoa

struct WindowSubscriptions {
    private var windows = Set<CGWindowID>()
    private(set) var guide = Set<CGWindowID>()
    private enum State { case idle, scheduled, retry, failed }
    private var state = State.idle

    mutating func watchGuide(_ ids: Set<CGWindowID>) -> Bool {
        let valid = ids.filter(WindowNumber.isValid)
        guard guide != valid || state == .failed else { return false }
        guide = valid
        return schedule()
    }

    mutating func subscribe(_ wid: CGWindowID) -> Bool {
        guard WindowNumber.isValid(wid), windows.insert(wid).inserted || state == .failed else { return false }
        return schedule()
    }

    private mutating func schedule() -> Bool {
        let needsWake = state == .idle || state == .failed
        state = .scheduled
        return needsWake
    }

    mutating func remove(_ wid: CGWindowID) {
        windows.remove(wid)
    }

    // CGS can omit inactive tabs and off-Space windows from the all-Spaces list (#1324).
    mutating func prune(alive: Set<CGWindowID>, tracked: (CGWindowID) -> Bool) -> Int {
        let before = windows.count
        for wid in windows where !alive.contains(wid) && !tracked(wid) { windows.remove(wid) }
        return before - windows.count
    }

    enum Delivery: Equatable { case idle, accepted, retry, failed }

    mutating func submit(_ send: (inout [CGWindowID]) -> Bool) -> Delivery {
        guard state == .scheduled || state == .retry else { return .idle }
        var ids = guide.isEmpty ? Array(windows) : Array(windows.union(guide))
        if send(&ids) {
            state = .idle
            return .accepted
        }
        guard state != .retry else { state = .failed; return .failed }
        state = .retry
        return .retry
    }
}

struct WindowEventRegistrations {
    private(set) var missing = WsEventRouting.Notification.allCases

    mutating func install(_ register: (WsEventRouting.Notification) -> Bool) {
        missing.removeAll(where: register)
    }
}

struct FrontmostAppCheck {
    final class Request {
        let pid: pid_t
        let window: CGWindowID
        let previous: pid_t?
        let started: DispatchTime

        init(_ pid: pid_t, window: CGWindowID, previous: pid_t?, started: DispatchTime) {
            self.pid = pid
            self.window = window
            self.previous = previous
            self.started = started
        }
    }

    private enum Phase {
        case reading(Request)
        case waitingForChange(Request)

        var request: Request {
            switch self {
            case .reading(let request), .waitingForChange(let request): request
            }
        }
    }

    private var phase: Phase?

    func displayDeadline(filtersByActivation: Bool, now: DispatchTime = .now()) -> DispatchTime? {
        guard filtersByActivation, let request = phase?.request else { return nil }
        // G-13 measured 37ms from window focus to workspace activation. A background
        // window may never become active, so bound the wait from focus, not the shortcut.
        let deadline = request.started + .milliseconds(60)
        return deadline > now ? deadline : nil
    }

    mutating func begin(_ pid: pid_t, current: pid_t?, window: CGWindowID, now: DispatchTime = .now()) -> Request? {
        guard pid > 0, WindowNumber.isValid(window) else { return nil }
        guard pid != current else { cancel(); return nil }
        if case .reading(let pending) = phase, pending.pid == pid, pending.window == window { return nil }
        let request = Request(pid, window: window, previous: current, started: now)
        phase = .reading(request)
        return request
    }

    mutating func confirm(_ request: Request, observed: pid_t?) -> Bool {
        guard case .reading(let current) = phase, current === request else { return false }
        // The workspace can still name the app being left when the first focus event arrives.
        phase = observed == nil || observed == request.previous ? .waitingForChange(request) : nil
        return observed == request.pid
    }

    mutating func observedChange(to pid: pid_t) -> Request? {
        guard let request = phase?.request else { return nil }
        cancel()
        return request.pid == pid ? request : nil
    }

    mutating func cancel() { phase = nil }
}

// SLSRegisterConnectionNotifyProc identifiers measured on macOS 26.
enum WsEventRouting {
    enum Notification: UInt32, CaseIterable {
        case windowCreated = 811
        case windowDestroyed = 804
        case windowMoved = 806
        case windowResized = 807
        case windowOrderedIn = 815
        case windowOrderedOut = 816
        case windowFocused = 808
        case windowAddedToSpace = 1325
        case windowRemovedFromSpace = 1326
        case spaceCurrentChanged = 1329
        case activeSpaceChanged = 1401
    }

    enum Action: Equatable {
        case created(CGWindowID)
        case destroyed(CGWindowID)
        case focused(CGWindowID)
        case geometry(CGWindowID, resized: Bool)
        case orderedIn(CGWindowID)
        case orderedOut(CGWindowID)
        case membership(CGWindowID, space: UInt64, added: Bool)
        case currentSpaceChanged(UInt64?)
        case activeSpaceChanged(UInt64?)

        func affectsGuide(_ windows: Set<CGWindowID>) -> Bool {
            switch self {
            case .created, .orderedIn: true
            case .destroyed(let wid), .focused(let wid), .geometry(let wid, _), .orderedOut(let wid): windows.contains(wid)
            case .membership, .currentSpaceChanged, .activeSpaceChanged: false
            }
        }
    }

    static func notification(_ raw: UInt32) -> Notification? { Notification(rawValue: raw) }

    static func decode(_ raw: UInt32, from bytes: UnsafeRawBufferPointer) -> Action? {
        guard let notification = notification(raw) else { return nil }
        func window(at offset: Int) -> CGWindowID? {
            guard bytes.count >= offset + 4 else { return nil }
            let wid = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
            return WindowNumber.isValid(wid) ? wid : nil
        }
        func space() -> UInt64? {
            guard bytes.count >= 8 else { return nil }
            let id = bytes.loadUnaligned(as: UInt64.self)
            return id == 0 || id == .max ? nil : id
        }
        switch notification {
        case .windowCreated: return window(at: 0).map(Action.created)
        case .windowDestroyed: return window(at: 0).map(Action.destroyed)
        case .windowFocused: return window(at: 0).map(Action.focused)
        case .windowMoved, .windowResized:
            return window(at: 0).map { .geometry($0, resized: notification == .windowResized) }
        case .windowOrderedIn: return window(at: 0).map(Action.orderedIn)
        case .windowOrderedOut: return window(at: 0).map(Action.orderedOut)
        case .windowAddedToSpace, .windowRemovedFromSpace:
            guard let id = space(), let wid = window(at: 8) else { return nil }
            return .membership(wid, space: id, added: notification == .windowAddedToSpace)
        case .spaceCurrentChanged: return .currentSpaceChanged(space())
        case .activeSpaceChanged: return .activeSpaceChanged(space())
        }
    }
}

struct WsEventIngress {
    struct Event: Equatable {
        let action: WsEventRouting.Action
        let at: TimeInterval
    }

    struct Drain: Equatable {
        let events: [Event]
        let coalescedGeometryEvents: Int
    }

    private(set) var hasPendingDeparture = false
    private var events = [Event]()
    private var geometryIndexes = [CGWindowID: Int]()
    private var coalescedGeometryEvents = 0

    @discardableResult
    mutating func append(_ event: Event) -> Bool {
        let first = events.isEmpty
        switch event.action {
        case .destroyed, .orderedOut, .membership(_, _, false): hasPendingDeparture = true
        default: break
        }
        guard case .geometry(let wid, let resized) = event.action else {
            if !geometryIndexes.isEmpty { geometryIndexes.removeAll(keepingCapacity: true) }
            events.append(event)
            return first
        }
        if let index = geometryIndexes[wid], case .geometry(_, let wasResized) = events[index].action {
            events[index] = Event(action: .geometry(wid, resized: resized || wasResized), at: event.at)
            coalescedGeometryEvents += 1
        } else {
            geometryIndexes[wid] = events.count
            events.append(event)
        }
        return first
    }

    mutating func drain() -> Drain {
        let result = Drain(events: events, coalescedGeometryEvents: coalescedGeometryEvents)
        self = WsEventIngress()
        return result
    }
}
