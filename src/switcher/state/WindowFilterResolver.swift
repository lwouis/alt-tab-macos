import Foundation

/// One snapshot per refresh. Geometry stays lazy so rejected windows need no screen or cursor lookup.
struct WindowFilterResolver {
    var appsToShow = AppsToShowPreference.all
    var showHiddenWindows = ShowHowPreference.show
    var showWindowlessApps = ShowHowPreference.show
    var showFullscreenWindows = ShowHowPreference.show
    var showMinimizedWindows = ShowHowPreference.show
    var spacesToShow = SpacesToShowPreference.all
    var screensToShow = ScreensToShowPreference.all
    var groupTabs = GroupTabsPreference.singleWindow
    var frontmostPid: pid_t?
    var cursor: CGPoint?
    var pidUnderCursor: pid_t?
    var visibleSpaceIds = [UInt64]()
    var exceptions = [ExceptionEntry]()

    func shouldShow(_ s: WindowState, _ app: ApplicationState,
                    isOnPreferredScreen: @autoclosure () -> Bool,
                    isUnderCursor: @autoclosure () -> Bool = false) -> Bool {
        guard !s.isPhantom, includesApp(app.pid) else { return false }
        // Explicitly targeting an app overrides blanket exceptions, but not title rules (#5810).
        let explicitApp = appsToShow == .active || appsToShow == .appUnderCursor
        guard !ExceptionMatcher.hidesWindow(s, app, exceptions: exceptions, activeAppOverride: explicitApp),
              showHiddenWindows != .hide || !app.isHidden else { return false }
        if s.isWindowlessApp { return showWindowlessApps != .hide && appsToShow != .underCursor }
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
        guard appsToShow == .underCursor else { return true }
        return !s.isMinimized && !app.isHidden && visible && isUnderCursor()
    }

    private func includesApp(_ pid: pid_t) -> Bool {
        switch appsToShow {
        case .active: return frontmostPid == pid
        case .nonActive: return frontmostPid != pid
        case .appUnderCursor: return pidUnderCursor == pid
        case .all, .underCursor: return true
        }
    }

    /// The app owning the frontmost window drawn at `point`, given the WindowServer's on-screen windows front
    /// to back. Only the normal window layer counts: the menu bar, the Dock, AltTab's own panels and screen
    /// overlays all sit above it, and a fully transparent window draws nothing the user could point at.
    static func pidUnderCursor(_ point: CGPoint, _ frontToBack: [OnScreenWindow]) -> pid_t? {
        frontToBack.first { $0.layer == 0 && $0.alpha > 0 && $0.bounds.contains(point) }?.pid
    }
}

/// One entry of `CGWindowListCopyWindowInfo`, reduced to what `WindowFilterResolver.pidUnderCursor` reads.
/// `bounds` is in Quartz coordinates, like the cursor it is tested against.
struct OnScreenWindow {
    let pid: pid_t
    let layer: Int
    let alpha: Double
    let bounds: CGRect
}
