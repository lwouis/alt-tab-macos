import Cocoa

enum DragAndDropResolver {
    enum DragOver: Equatable {
        case noTarget
        case inDeadzone
        case track(restartTimer: Bool)
    }

    static func dragOver(hasTarget: Bool, pastDeadzone: Bool, targetChanged: Bool, movedBeyondResetRadius: Bool) -> DragOver {
        guard hasTarget else { return .noTarget }
        guard pastDeadzone else { return .inDeadzone }
        return .track(restartTimer: targetChanged || movedBeyondResetRadius)
    }

    static func movedBeyondResetRadius(from anchor: CGPoint?, to location: CGPoint, resetRadius: CGFloat) -> Bool {
        guard let anchor else { return true }
        return hypot(location.x - anchor.x, location.y - anchor.y) >= resetRadius
    }

    struct Drop: Equatable {
        let application: URL
        let urls: [URL]

        init?(application: URL?, urls: [URL]) {
            guard let application, !urls.isEmpty else { return nil }
            self.application = application
            self.urls = urls
        }
    }
}

struct PressTarget {
    private weak var view: AnyObject?
    private weak var owner: AnyObject?

    init(_ view: AnyObject, _ owner: AnyObject) {
        self.view = view
        self.owner = owner
    }

    func matches(_ view: AnyObject, _ owner: AnyObject) -> Bool {
        self.view === view && self.owner === owner
    }
}

enum PointerPress {
    case passThrough
    case background(UUID)
    case target(UUID, PressTarget)

    enum Release: Equatable { case forward, ignore, dismiss, activate }

    mutating func release(in session: UUID?, forwarding: Bool, outside: Bool, view: AnyObject?, owner: AnyObject?) -> Release {
        defer { self = .passThrough }
        guard !forwarding else { return .forward }
        switch self {
        case .passThrough: return .forward
        case .background(let id): return outside && session == id ? .dismiss : .ignore
        case .target(let id, let target):
            guard !outside, session == id, let view, let owner, target.matches(view, owner) else { return .ignore }
            return .activate
        }
    }
}
