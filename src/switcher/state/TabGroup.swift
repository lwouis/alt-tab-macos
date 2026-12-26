import Cocoa

enum TabGroups {
    private(set) static var table = TabGroupsTable()

    static func groupId(of wid: CGWindowID) -> Int? { table.groupId(of: wid) }

    static func siblingWids(of wid: CGWindowID) -> [CGWindowID]? { table.siblingWids(of: wid) }

    static func isTabbed(_ wid: CGWindowID) -> Bool { table.isTabbed(wid) }

    static func remove(_ wid: CGWindowID, reason: String) {
        var t = table
        let m = t.remove(wid, reason: reason, repPicker: repPicker)
        table = t
        for line in m.logs { Logger.debug { line } }
    }

    static func replace(_ newTable: TabGroupsTable) {
        table = newTable
    }

    private static func repPicker(_ remaining: [CGWindowID], _ mid: TabGroupsTable) -> CGWindowID? {
        var state = TrackedWindowState()
        state.groups = mid
        state.held = Windows.windowsHeldVisibleForTab
        state.windows = TrackedWindows(remaining.compactMap { Windows.byWindowId[$0] }.map(\.tracked))
        return TabGroupResolver.groupRepresentative(state.windows.map { state.tabWindow($0) })
    }
}

enum TabGroup {
    static func activeTabSibling(of window: Window) -> Window? {
        guard let wid = window.cgWindowId, let active = TabGroups.table.group(of: wid)?.representative,
              active != wid else { return nil }
        return Windows.byWindowId[active]
    }
}
