import CoreGraphics

struct TabWindow: Equatable {
    var pid: pid_t
    var wid: CGWindowID
    var size: CGSize?
    var position: CGPoint?
    var spaceIds: [UInt64]
    var title: String
    var isTabbed: Bool
    var isFullscreen: Bool
    var isMinimized: Bool
    var tabbedSiblingWids: [CGWindowID]?
    var isHeld: Bool = false
    var spaceIsBorrowed: Bool = false
    // On macOS 26, a background tab is ordered out. A real window can lose its Space before it is ordered out.
    var isOrderedIn = false
    var lastFocusOrder: Int = 0
    // WindowServer 1326 names the departed Space even after the current Space list goes empty.
    var lastLeftSpaceId: UInt64?
    var replacedByWid: CGWindowID?
    var replacedWid: CGWindowID?
    var tabCount = 0
    // AX tab bars are shared across selections. Merge All Windows and fullscreen transitions can replace the bar.
    var tabGroupToken: TabGroupToken?
}

struct GeometryGroup: Equatable {
    var visibleWid: CGWindowID
    var backgroundWids: [CGWindowID]
    // periphery:ignore - assertion accessor for the tab-group tests
    var siblingWids: [CGWindowID] { [visibleWid] + backgroundWids }
}

struct SiblingMatch: Equatable {
    let activeWid: CGWindowID
    let matchedWids: [CGWindowID]
    let untrackedTitles: [String]
    let toUntabWids: [CGWindowID]
    var siblingWids: [CGWindowID] { [activeWid] + matchedWids }
}

struct TabWindowOrigin: Hashable {
    private let x: CGFloat
    private let y: CGFloat

    init?(_ point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        x = point.x.rounded()
        y = point.y.rounded()
    }

    static func same(_ a: CGPoint, _ b: CGPoint) -> Bool {
        guard let origin = Self(a) else { return false }
        return origin == Self(b)
    }
}

enum TabGroupResolver {
    // Entering or leaving fullscreen can briefly place one window on two Spaces.
    private static func settledSpace(_ window: TabWindow) -> UInt64? {
        window.spaceIds.count == 1 ? window.spaceIds.first : nil
    }

    private static func spacesSpanned(_ windows: [TabWindow]) -> Set<UInt64> {
        Set(windows.compactMap { settledSpace($0) })
    }

    private static func spaceIsOurAnnotation(_ window: TabWindow) -> Bool {
        window.isHeld || window.spaceIsBorrowed
    }

    private static func hasGenuineSpace(_ window: TabWindow) -> Bool {
        !window.spaceIds.isEmpty && !spaceIsOurAnnotation(window)
    }

    private static func genuineSettledSpace(_ window: TabWindow) -> UInt64? {
        spaceIsOurAnnotation(window) ? nil : settledSpace(window)
    }

    static func geometryGroups(_ windows: [TabWindow], newlyDiscovered: CGWindowID? = nil) -> [GeometryGroup] {
        guard windows.count > 1 else { return [] }
        var bySize = [SizeGroup: [TabWindow]]()
        for window in windows where !window.isMinimized {
            guard let size = window.size.flatMap(TabSize.init),
                  window.position.map({ TabWindowOrigin($0) != nil }) ?? true else { continue }
            bySize[SizeGroup(pid: window.pid, size: size), default: []].append(window)
        }
        var groups = [GeometryGroup]()
        let clusters = bySize.values.lazy.filter { $0.count > 1 }.flatMap(framePartitions)
        for cluster in clusters where cluster.count > 1 {
            let spaces = spacesSpanned(cluster)
            if cluster.contains(where: { $0.isFullscreen }) && spaces.count > 1 {
                for space in spaces.sorted() {
                    if let g = resolveGroup(cluster.filter {
                                                settledSpace($0) == space
                                                    || ($0.spaceIds.isEmpty && $0.lastLeftSpaceId == space)
                                            },
                                            newlyDiscovered: newlyDiscovered, foldEveryMember: true) {
                        groups.append(g)
                    }
                }
                continue
            }
            if let g = resolveGroup(cluster, newlyDiscovered: newlyDiscovered,
                                    foldEveryMember: cluster.contains { $0.isFullscreen } && spaces.count == 1) {
                groups.append(g)
            }
        }
        return groups.sorted { $0.visibleWid < $1.visibleWid }
    }

    private static func framePartitions(_ cluster: [TabWindow]) -> [[TabWindow]] {
        guard !cluster.contains(where: { $0.isFullscreen }) else { return [cluster] }
        guard !tabCountAccountsForEveryMember(cluster) else { return [cluster] }
        return Array(Dictionary(grouping: cluster) { $0.position.flatMap(TabWindowOrigin.init) }.values)
    }

    // Merge All Windows leaves absorbed windows at their old origins. Only the active tab exposes a current count.
    private static func tabCountAccountsForEveryMember(_ cluster: [TabWindow]) -> Bool {
        let onScreen = cluster.filter { hasGenuineSpace($0) }
        guard onScreen.count == 1, onScreen[0].tabCount == cluster.count else { return false }
        guard !cluster.contains(where: { isAnotherWindowsActiveTab($0, onScreen[0]) }) else { return false }
        guard let links = cluster.lazy.compactMap(\.tabbedSiblingWids).first else { return true }
        let wids = Set(cluster.map(\.wid))
        return links.allSatisfy(wids.contains) && cluster.allSatisfy {
            guard let members = $0.tabbedSiblingWids else { return true }
            return sameMembers(links, members)
        }
    }

    private static func sameMembers(_ a: [CGWindowID], _ b: [CGWindowID]) -> Bool {
        a == b || Set(a) == Set(b)
    }

    private static func isAnotherWindowsActiveTab(_ member: TabWindow, _ onScreen: TabWindow) -> Bool {
        guard member.wid != onScreen.wid, member.tabCount > 0, member.tabbedSiblingWids == nil,
              let mine = member.position, let theirs = onScreen.position else { return false }
        return !samePosition(mine, theirs)
    }

    private static func samePosition(_ a: CGPoint, _ b: CGPoint) -> Bool {
        TabWindowOrigin.same(a, b)
    }

    private static func resolveGroup(_ members: [TabWindow], newlyDiscovered: CGWindowID?,
                                     foldEveryMember: Bool) -> GeometryGroup? {
        guard members.count > 1 else { return nil }
        let onScreen = members.filter { !$0.isTabbed && !$0.spaceIds.isEmpty }
        guard let visible = members.first(where: { $0.wid == newlyDiscovered && !$0.isTabbed })
                ?? onScreen.first(where: { $0.tabbedSiblingWids == nil && hasGenuineSpace($0) })
                ?? onScreen.first(where: { hasGenuineSpace($0) })
                ?? onScreen.first else { return nil }
        var background = members.filter { !hasGenuineSpace($0) && !$0.isOrderedIn && $0.wid != visible.wid }
        if foldEveryMember && visible.spaceIds.count <= 1 {
            let foldSpace = members.lazy.compactMap(settledSpace).first
            for other in members where other.wid != visible.wid && hasGenuineSpace(other)
                && settledSpace(other) == foldSpace && !other.isOrderedIn && !isSplitViewPartner(other, visible: visible) {
                background.append(other)
            }
        }
        guard !background.isEmpty else { return nil }
        let elsewhere = Set(members.compactMap { member -> CGWindowID? in
            guard !visible.spaceIds.isEmpty, member.wid != visible.wid,
                  let space = genuineSettledSpace(member), !visible.spaceIds.contains(space) else { return nil }
            return member.wid
        })
        let ambiguous = hasTwinOnAnotherSpace(visible, among: members)
        background.removeAll { candidate in
            if candidate.spaceIds.count > 1 || (ambiguous && candidate.tabbedSiblingWids == nil) { return true }
            if belongsToTheWindowThatReplacedIt(candidate, among: members, visible: visible) { return true }
            if let left = candidate.lastLeftSpaceId, !visible.spaceIds.isEmpty, !visible.spaceIds.contains(left) { return true }
            guard !elsewhere.isEmpty, let links = candidate.tabbedSiblingWids, links.count > 1 else { return false }
            return links.contains { $0 != candidate.wid && elsewhere.contains($0) }
        }
        let visibleJustFocused = !members.contains { $0.lastFocusOrder < visible.lastFocusOrder }
        if !visibleJustFocused {
            background = background.filter { m in
                if m.lastFocusOrder < visible.lastFocusOrder, let mp = m.position, let vp = visible.position,
                   !samePosition(mp, vp) { return false }
                guard let links = m.tabbedSiblingWids, links.count > 1 else { return true }
                return links.contains(visible.wid)
            }
        }
        guard !background.isEmpty else { return nil }
        let confirmedIndependentlyOfCount = visible.tabbedSiblingWids != nil
                || background.contains(where: { isOrphanedTab($0, among: members, visible: visible) })
                || members.contains(where: { $0.isFullscreen })
        guard confirmedIndependentlyOfCount || visible.tabCount > 1 else { return nil }
        if !confirmedIndependentlyOfCount, background.count >= visible.tabCount { return nil }
        return GeometryGroup(visibleWid: visible.wid, backgroundWids: background.map { $0.wid })
    }

    // Split View puts two ordered-in windows on the same fullscreen Space at different origins.
    private static func isSplitViewPartner(_ m: TabWindow, visible: TabWindow) -> Bool {
        guard hasGenuineSpace(m), let pm = m.position, let pv = visible.position else { return false }
        return !samePosition(pm, pv)
    }

    private static func belongsToAWindowOnAnotherSpace(_ candidate: TabWindow, activeOn active: TabWindow) -> Bool {
        guard candidate.isTabbed, let activeSpace = settledSpace(active) else { return false }
        if let own = genuineSettledSpace(candidate) {
            return own != activeSpace
        }
        guard let left = candidate.lastLeftSpaceId else { return false }
        return left != activeSpace
    }

    private static func belongsToTheWindowThatReplacedIt(_ candidate: TabWindow, among members: [TabWindow],
                                                         visible: TabWindow) -> Bool {
        guard let successor = candidate.replacedByWid, successor != visible.wid else { return false }
        return members.contains { $0.wid == successor }
    }

    private static func hasTwinOnAnotherSpace(_ visible: TabWindow, among members: some Sequence<TabWindow>) -> Bool {
        guard let home = genuineSettledSpace(visible) else { return false }
        return members.contains { m in
            m.wid != visible.wid && !m.isTabbed && genuineSettledSpace(m).map { $0 != home } ?? false
        }
    }

    private static func isOrphanedTab(_ candidate: TabWindow, among members: [TabWindow],
                                      visible: TabWindow) -> Bool {
        guard let links = candidate.tabbedSiblingWids, links.count > 1 else { return false }
        return !members.contains { $0.wid != visible.wid && links.contains($0.wid) && !$0.spaceIds.isEmpty }
    }

    private struct TabSize: Hashable {
        let width: CGFloat
        let height: CGFloat

        init?(_ size: CGSize) {
            guard size.width.isFinite, size.height.isFinite, size.width >= 0, size.height >= 0 else { return nil }
            width = size.width.rounded()
            height = size.height.rounded()
        }
    }

    private struct SizeGroup: Hashable {
        let pid: pid_t
        let size: TabSize
    }

    private static func sizesMatch(_ a: TabWindow, _ b: TabWindow) -> Bool {
        guard let size = a.size.flatMap(TabSize.init) else { return false }
        return size == b.size.flatMap(TabSize.init)
    }

    private struct Candidates {
        var existing = [CGWindowID]()
        var other = [CGWindowID]()

        mutating func add(_ candidate: TabWindow, to active: CGWindowID) {
            if candidate.tabbedSiblingWids?.contains(active) == true { existing.append(candidate.wid) }
            else { other.append(candidate.wid) }
        }

        mutating func take() -> CGWindowID? { existing.popLast() ?? other.popLast() }
    }

    // An AXTabButton reports the selected window’s ID for every tab. Finder can rebuild all buttons on a single Cmd+T.
    static func matchSiblings(active: TabWindow, axTitles: [String], sameAppWindows: [TabWindow],
                              activeIsNewlyDiscovered: Bool = false) -> SiblingMatch {
        var remainingTitles = axTitles
        if let i = remainingTitles.firstIndex(of: active.title) { remainingTitles.remove(at: i) }
        let needed = frequencies(remainingTitles)
        let zeroSizedMergeWids = zeroSizedMergeClaim(active, needed, sameAppWindows)
        func claimable(_ window: TabWindow) -> Bool {
            window.wid != active.wid && !((window.isOrderedIn || hasGenuineSpace(window)) && wasReadInAnotherTabGroup(window, active))
        }
        var ambiguous = Set<String>()
        if hasTwinOnAnotherSpace(active, among: sameAppWindows.lazy.filter({ sameFrame($0, active) })) {
            let unclaimed = frequencies(sameAppWindows.compactMap {
                $0.wid != active.wid && $0.spaceIds.isEmpty && $0.tabbedSiblingWids == nil ? $0.title : nil
            })
            for (title, count) in needed where (unclaimed[title] ?? 0) > count { ambiguous.insert(title) }
        }
        var claimed: Set<CGWindowID> = [active.wid]
        var matched = [CGWindowID]()
        matched.reserveCapacity(remainingTitles.count)
        func claimTitles(where eligible: (TabWindow) -> Bool) {
            guard !remainingTitles.isEmpty else { return }
            var buckets = [String: Candidates]()
            buckets.reserveCapacity(needed.count)
            for window in sameAppWindows.reversed() where needed[window.title] != nil && !claimed.contains(window.wid) {
                guard !window.isFullscreen, claimable(window), eligible(window),
                      !belongsToAnotherVisibleGroup(window, active, sameAppWindows) else { continue }
                buckets[window.title, default: Candidates()].add(window, to: active.wid)
            }
            remainingTitles.removeAll { title in
                while let wid = buckets[title]?.take() {
                    guard claimed.insert(wid).inserted else { continue }
                    matched.append(wid)
                    return true
                }
                return false
            }
        }
        claimTitles { window in
            let merged = zeroSizedMergeWids.contains(window.wid)
            let borrowed = spaceIsOurAnnotation(window) && (merged || sizesMatch(active, window))
            guard window.isTabbed || ((window.spaceIds.isEmpty || borrowed) && !window.isOrderedIn),
                  !belongsToAWindowOnAnotherSpace(window, activeOn: active),
                  merged || positionsCompatible(active, window) else { return false }
            return window.tabbedSiblingWids != nil || !ambiguous.contains(window.title)
        }
        // A newly selected tab can arrive before WindowServer orders its predecessor out.
        if activeIsNewlyDiscovered && !remainingTitles.isEmpty {
            claimTitles { sizesMatch(active, $0) && positionsCompatible(active, $0) }
        }
        let matchedByTitle = matched.count
        func claim(_ window: TabWindow) {
            if claimed.insert(window.wid).inserted { matched.append(window.wid) }
        }
        if let token = active.tabGroupToken {
            for window in sameAppWindows where window.tabGroupToken == token && !window.isFullscreen {
                let inactive = window.isTabbed || (!window.isOrderedIn && (window.spaceIds.isEmpty || spaceIsOurAnnotation(window)))
                if activeIsNewlyDiscovered || inactive { claim(window) }
            }
            let joined = Set(matched.dropFirst(matchedByTitle))
            if !joined.isEmpty {
                for window in sameAppWindows where activeIsNewlyDiscovered || window.isTabbed || !window.isOrderedIn {
                    if claimable(window), window.tabbedSiblingWids?.contains(where: joined.contains) == true { claim(window) }
                }
            }
        }
        var detached = [CGWindowID]()
        for window in sameAppWindows where !claimed.contains(window.wid) && window.tabbedSiblingWids?.contains(active.wid) == true {
            let newer = !window.spaceIds.isEmpty && window.lastFocusOrder < active.lastFocusOrder
            if !wasReadInAnotherTabGroup(window, active),
               window.isTabbed || activeIsNewlyDiscovered || !isPresentable(active) || newer {
                claim(window)
            } else {
                detached.append(window.wid)
            }
        }
        // Terminal can compose window titles differently from tab labels. Each independent
        // membership claim accounts for one unmatched label, even with repeated “~” titles.
        remainingTitles.removeFirst(min(remainingTitles.count, matched.count - matchedByTitle))
        return SiblingMatch(activeWid: active.wid, matchedWids: matched, untrackedTitles: remainingTitles, toUntabWids: detached)
    }

    private static func wasReadInAnotherTabGroup(_ member: TabWindow, _ active: TabWindow) -> Bool {
        guard let theirs = member.tabGroupToken, let mine = active.tabGroupToken else { return false }
        return theirs != mine
    }

    private static func frequencies(_ titles: [String]) -> [String: Int] {
        titles.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    // Merge All Windows can leave the new active tab at 0 × 0 until the next resize.
    private static func zeroSizedMergeClaim(_ active: TabWindow, _ needed: [String: Int],
                                             _ windows: [TabWindow]) -> Set<CGWindowID> {
        guard let size = active.size, size.width == 0 || size.height == 0,
              active.tabCount > 1, active.tabCount == needed.values.reduce(1, +) else { return [] }
        let candidates = windows.filter {
            $0.wid != active.wid && !$0.isFullscreen && (!$0.isOrderedIn || spaceIsOurAnnotation($0))
                && needed[$0.title] != nil && !belongsToAnotherVisibleGroup($0, active, windows)
        }
        guard frequencies(candidates.map(\.title)) == needed else { return [] }
        return Set(candidates.map(\.wid))
    }

    private static func belongsToAnotherVisibleGroup(_ candidate: TabWindow, _ active: TabWindow,
                                                      _ windows: [TabWindow]) -> Bool {
        guard let members = candidate.tabbedSiblingWids, members.count > 1,
              !members.contains(active.wid) else { return false }
        return windows.contains {
            members.contains($0.wid) && !$0.isTabbed && ($0.isOrderedIn || hasGenuineSpace($0))
        }
    }

    static func positionsCompatible(_ a: TabWindow, _ b: TabWindow) -> Bool {
        if b.tabbedSiblingWids?.contains(a.wid) == true { return true }
        guard let pa = a.position, let pb = b.position, !a.isFullscreen, !b.isFullscreen else { return true }
        return samePosition(pa, pb)
    }

    // A new tab has been observed at 0 × 0 for 640 ms. Its predecessor can supply the tile in the meantime.
    static func groupRepresentative(_ members: [TabWindow]) -> CGWindowID? {
        guard let first = members.first else { return nil }
        let links = first.tabbedSiblingWids ?? []
        var candidate = first
        for member in members.dropFirst() {
            guard sameMembers(links, member.tabbedSiblingWids ?? []) else { return nil }
            let drawable = isPresentable(member)
            let preferred = drawable == isPresentable(candidate) ? member.lastFocusOrder < candidate.lastFocusOrder : drawable
            if preferred {
                candidate = member
            }
        }
        return candidate.wid
    }

    enum TabDeparture {
        case detached
        case keepGrouped
        case retry
    }

    static func dragOutVerdict(joiner: TabWindow, previousRepresentative: TabWindow,
                               groupMembers: Set<CGWindowID> = [], pairingWindowElapsed: Bool = false) -> TabDeparture {
        if joiner.isFullscreen || previousRepresentative.isFullscreen { return .keepGrouped }
        if let replaced = joiner.replacedWid {
            return replaced == previousRepresentative.wid || groupMembers.contains(replaced) ? .keepGrouped : .detached
        }
        // The outgoing 1326 can trail the incoming 1325. A dragged-out tab may land at exactly its parent’s origin.
        if pairingWindowElapsed, !previousRepresentative.spaceIds.isEmpty,
           joiner.spaceIds.contains(where: { previousRepresentative.spaceIds.contains($0) }) {
            return .detached
        }
        guard visibleFrame(joiner) != nil, visibleFrame(previousRepresentative) != nil else { return .retry }
        return sameFrame(joiner, previousRepresentative) ? .keepGrouped : .detached
    }

    static func visibleFrame(_ window: TabWindow) -> CGRect? {
        guard !window.isFullscreen, let size = window.size, isPresentable(window),
              let origin = window.position, TabWindowOrigin(origin) != nil else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func isPresentable(_ window: TabWindow) -> Bool {
        guard let size = window.size else { return false }
        return size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }

    static func shouldHoldVisibleThroughDiscovery(isTabbed: Bool, becomesSpaceless: Bool,
                                                  hadRecentWindowCreate: Bool,
                                                  hadRecentUntrackedSpaceJoin: Bool = false) -> Bool {
        !isTabbed && becomesSpaceless && (hadRecentWindowCreate || hadRecentUntrackedSpaceJoin)
    }

    static func shouldReleaseHold(isTabbed: Bool, hasPresentableReplacement: Bool, attemptsExhausted: Bool) -> Bool {
        isTabbed || hasPresentableReplacement || attemptsExhausted
    }

    static func hasPresentableReplacement(for held: TabWindow, among windows: [TabWindow]) -> Bool {
        windows.contains { w in
            w.wid != held.wid && w.pid == held.pid && !w.isTabbed && !w.spaceIds.isEmpty
                && isPresentable(w) && sameFrame(w, held)
                && !isSettledElsewhere(w, than: held)
        }
    }

    private static func isSettledElsewhere(_ w: TabWindow, than held: TabWindow) -> Bool {
        guard let space = settledSpace(w) else { return false }
        if !held.spaceIds.isEmpty { return !held.spaceIds.contains(space) }
        guard let left = held.lastLeftSpaceId else { return false }
        return space != left
    }

    private static func sameFrame(_ a: TabWindow, _ b: TabWindow) -> Bool {
        guard sizesMatch(a, b), let pa = a.position, let pb = b.position else { return false }
        return samePosition(pa, pb)
    }

    static func isShownElsewhere(_ member: TabWindow, than visible: TabWindow) -> Bool {
        guard member.isOrderedIn, hasGenuineSpace(member),
              visibleFrame(member) != nil, visibleFrame(visible) != nil else { return false }
        return !sameFrame(member, visible)
    }

    static func membersThatLeftGroup(visible: TabWindow, members: [TabWindow]) -> [CGWindowID] {
        guard visible.isFullscreen, let home = genuineSettledSpace(visible) else { return [] }
        return members.filter { m in
            m.wid != visible.wid && m.isFullscreen && genuineSettledSpace(m).map { $0 != home } ?? false
        }.map { $0.wid }
    }
}
