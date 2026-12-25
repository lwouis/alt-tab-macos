import CoreGraphics

/// Windows the user removed from the switcher by right-clicking their tile. Session-only: a `CGWindowID` means
/// nothing after the window closes, so there is nothing worth persisting.
/// A closed window's id is kept: a window can leave the model and come back under the same id, and it must
/// come back hidden.
struct UserHiddenWindows {
    private var windows = Set<CGWindowID>()
    /// Tabs hidden on their own, while each had its own tile. Their window stays listed when its tabs share one.
    private var tabs = Set<CGWindowID>()
    /// Apps whose "no open window" tile is hidden. That tile has no window id, and an app has at most one.
    private var windowlessApps = Set<pid_t>()

    var isEmpty: Bool { windows.isEmpty && tabs.isEmpty && windowlessApps.isEmpty }

    /// `tabSiblings`: every native tab of the window. Without `onlyThisTab`, any of them can be the one drawn next.
    mutating func hide(_ wid: CGWindowID, tabSiblings: [CGWindowID] = [], onlyThisTab: Bool = false) {
        guard !onlyThisTab || tabSiblings.isEmpty else {
            tabs.insert(wid)
            return
        }
        windows.insert(wid)
        windows.formUnion(tabSiblings)
    }

    mutating func hideWindowlessApp(_ pid: pid_t) {
        windowlessApps.insert(pid)
    }

    func containsWindowlessApp(_ pid: pid_t) -> Bool {
        windowlessApps.contains(pid)
    }

    /// Looking at the siblings too covers a tab opened after its window was hidden.
    func contains(_ wid: CGWindowID, tabSiblings: @autoclosure () -> [CGWindowID] = [], separateTabs: Bool = false) -> Bool {
        if separateTabs && tabs.contains(wid) { return true }
        guard !windows.isEmpty else { return false }
        return windows.contains(wid) || tabSiblings().contains { windows.contains($0) }
    }

    mutating func showAll() {
        windows.removeAll()
        tabs.removeAll()
        windowlessApps.removeAll()
    }
}
