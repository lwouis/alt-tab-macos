import Foundation

enum PhantomWindowDetector {
    enum Membership {
        case missing, invisible, visible

        init?(_ wid: UInt32, queried: Set<UInt32>, all: Set<UInt32>, visible: Set<UInt32>) {
            // The visible list is read second. A newly ordered window can appear only in that list.
            if visible.contains(wid) { self = .visible }
            else if all.contains(wid) { self = .invisible }
            else if queried.contains(wid) { self = .missing }
            else { return nil }
        }
    }

    static func syncVerdict(_ s: WindowState, _ app: ApplicationState,
                            isOrderedIn: Bool, alpha: Float) -> Bool {
        if s.isWindowlessApp || s.isTabbed { return false }
        // Accessibility can report a fully transparent window as an ordinary movable window.
        if alpha == 0 { return true }
        if isOrderedIn { return false }
        return s.isPhantom || (s.spaceIds.isEmpty && !s.isMinimized && !app.isHidden)
    }

    static func cgsVerdict(_ s: WindowState, _ app: ApplicationState,
                           membership: Membership, isOrderedIn: Bool, alpha: Float,
                           visibleSpaceIds: [UInt64]) -> Bool {
        if s.isWindowlessApp || s.isTabbed || s.isMinimized || app.isHidden { return false }
        if membership == .missing { return true }
        if alpha == 0 { return true }
        // An Electron window can remain tagged invisible for seconds after the WindowServer puts it back on screen.
        if isOrderedIn || membership == .visible { return false }
        if !s.spaceIds.isEmpty && !s.spaceIds.contains(where: { visibleSpaceIds.contains($0) }) { return false }
        return true
    }
}
