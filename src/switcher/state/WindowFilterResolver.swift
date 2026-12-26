import Foundation

struct WindowFilterResolver {
    enum Scope {
        case all, unavailable
        case active(pid_t?)
        case appUnderCursor(Lookup<pid_t>)
        case excluding(pid_t)
        case underCursor(CGPoint)

        static func resolve(_ selection: AppsToShowPreference, frontmost: @autoclosure () -> pid_t?,
                            cursor: @autoclosure () -> CGPoint?, owner: (CGPoint) -> Lookup<pid_t>) -> Self {
            switch selection {
            case .all: .all
            case .active: .active(frontmost())
            case .nonActive: frontmost().map(Self.excluding) ?? .all
            case .underCursor: cursor().map(Self.underCursor) ?? .unavailable
            case .appUnderCursor: .appUnderCursor(cursor().map(owner) ?? .unknown)
            }
        }

        func includes(_ pid: pid_t) -> Bool {
            switch self {
            case .all, .underCursor: true
            case .unavailable: false
            case .active(let frontmost): frontmost == pid
            case .appUnderCursor(let owner): owner.value == pid
            case .excluding(let excluded): pid != excluded
            }
        }

        var explicitApp: Bool {
            switch self {
            case .active, .appUnderCursor: true
            case .all, .unavailable, .excluding, .underCursor: false
            }
        }
    }

    var scope = Scope.all
    var showHiddenWindows = ShowHowPreference.show
    var showWindowlessApps = ShowHowPreference.show
    var showFullscreenWindows = ShowHowPreference.show
    var showMinimizedWindows = ShowHowPreference.show
    var spacesToShow = SpacesToShowPreference.all
    var screensToShow = ScreensToShowPreference.all
    var groupTabs = GroupTabsPreference.singleWindow
    var visibleSpaceIds = [UInt64]()
    var exceptions = ExceptionMatcher(.init([]))

    func shouldShow(_ s: WindowState, _ app: ApplicationState,
                    isOnPreferredScreen: @autoclosure () -> Bool,
                    contains: (CGPoint) -> Bool = { _ in false }) -> Bool {
        guard !s.isPhantom, scope.includes(app.pid), showHiddenWindows != .hide || !app.isHidden,
              !exceptions.hidesWindow(s, app, activeAppOverride: scope.explicitApp) else { return false }
        if s.isWindowlessApp {
            if case .underCursor = scope { return false }
            return showWindowlessApps != .hide
        }
        guard showFullscreenWindows != .hide || !s.isFullscreen,
              showMinimizedWindows != .hide || !s.isMinimized else { return false }
        // During a tab swap the old tab can briefly lack a Space. A fullscreen transition can also
        // hold a window, but its actual Space and screen take precedence as soon as it joins (#6087).
        let held = s.isHeldVisibleForTab && s.spaceIds.isEmpty
        lazy var visible = held || visibleSpaceIds.contains { s.spaceIds.contains($0) }
        guard spacesToShow != .visible || visible,
              spacesToShow != .nonVisible || !visible,
              screensToShow != .showingAltTab || held || isOnPreferredScreen(),
              groupTabs == .separateWindows || !s.isTabbed else { return false }
        guard case .underCursor(let point) = scope else { return true }
        return !s.isMinimized && !app.isHidden && visible && contains(point)
    }

    static func pidUnderCursor(_ point: CGPoint, _ frontToBack: some Sequence<OnScreenWindow>) -> pid_t? {
        frontToBack.first { $0.layer == 0 && $0.alpha > 0 && $0.bounds.contains(point) }?.pid
    }
}

struct OnScreenWindow {
    let pid: pid_t
    let layer: Int
    let alpha: Double
    let bounds: CGRect
}
