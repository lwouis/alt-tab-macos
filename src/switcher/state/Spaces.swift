import Cocoa

enum Spaces {
    private(set) static var currentSpaceId = CGSSpaceID(1)
    private(set) static var currentSpaceIndex = SpaceIndex(1)
    private(set) static var visibleSpaces = [CGSSpaceID]()
    private(set) static var screenSpacesMap = [ScreenUuid: [CGSSpaceID]]()
    private(set) static var idsAndIndexes = [(CGSSpaceID, SpaceIndex)]()
    private(set) static var indexById = [CGSSpaceID: SpaceIndex]()
    private static var queryOrder = SpaceQueryOrder()

    static func isSingleSpace() -> Bool { idsAndIndexes.count == 1 }

    struct Snapshot {
        let topology: SpaceTopology
        let currentSpaceId: CGSSpaceID?
        let windowToSpacesMap: [CGWindowID: [CGSSpaceID]]
    }

    static func mainScreenUuid() -> String? { NSScreen.main?.uuid() as String? }

    static func query(_ mainScreenUuid: String?, spacesByWindow: ([CGSSpaceID]) -> [CGWindowID: [CGSSpaceID]]?) -> Snapshot? {
        guard let rows = CGSCopyManagedDisplaySpaces(CGS_CONNECTION) as? [[String: Any]],
              let topology = SpaceTopology(displays: rows, main: mainScreenUuid) else { return nil }
        let current = mainScreenUuid.map { CGSManagedDisplayGetCurrentSpace(CGS_CONNECTION, $0 as CFString) }
        guard let map = spacesByWindow(topology.all) else { return nil }
        return Snapshot(topology: topology, currentSpaceId: current, windowToSpacesMap: map)
    }

    static func beginQuery() -> SpaceQueryOrder.Request { queryOrder.begin() }

    static func invalidate(_ wid: CGWindowID) { queryOrder.invalidate(wid) }

    @discardableResult
    static func applyTopology(_ snapshot: Snapshot?, request: SpaceQueryOrder.Request)
        -> (changed: Bool, stale: Set<CGWindowID>)? {
        guard let stale = queryOrder.finish(request), let snapshot else { return nil }
        let next = snapshot.topology
        let visible = next.displays.map(\.current)
        let current = snapshot.currentSpaceId.flatMap { next.index[$0] == nil ? nil : $0 } ?? currentSpaceId
        let changed = idsAndIndexes.map { $0.0 } != next.all || visibleSpaces != visible || currentSpaceId != current
        var screens = [ScreenUuid: [CGSSpaceID]]()
        for display in next.displays { screens[display.identifier as CFString, default: []] += display.spaces }
        screenSpacesMap = screens
        indexById = next.index
        idsAndIndexes = next.all.enumerated().map { ($0.element, $0.offset + 1) }
        visibleSpaces = visible
        currentSpaceId = current
        currentSpaceIndex = next.index[current] ?? 1
        return (changed, stale)
    }

    static func refresh() {
        let request = beginQuery()
        applyTopology(query(mainScreenUuid()) { _ in [:] }, request: request)
    }
}

typealias SpaceIndex = Int
