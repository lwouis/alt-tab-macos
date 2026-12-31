import CoreGraphics
import Foundation

extension CGRect {
    var isUsableWindowFrame: Bool {
        size.width > 0 && size.height > 0 && !isInfinite &&
            origin.x.isFinite && origin.y.isFinite && maxX.isFinite && maxY.isFinite
    }
}

struct FocusTime: Comparable {
    static let unobserved = Self()
    private(set) var uptime: TimeInterval?

    private init() {}

    init(_ uptime: TimeInterval) {
        if uptime.isFinite, uptime >= 0 { self.uptime = uptime }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        guard let right = rhs.uptime else { return false }
        return lhs.uptime.map { $0 < right } ?? true
    }
}

struct TrackedWindow: Equatable {
    struct Key: Equatable {
        let wid: CGWindowID?
        let pid: pid_t
        let id: String

        init(wid: CGWindowID, pid: pid_t) {
            self.wid = wid
            self.pid = pid
            id = "wid-\(wid)"
        }

        init(windowlessApp pid: pid_t) {
            self.wid = nil
            self.pid = pid
            id = "pid-\(pid)"
        }
    }

    enum Fullscreen {
        case windowed, observed, mirrored

        init(observed: Bool) { self = observed ? .observed : .windowed }
    }

    let key: Key
    var id: String { key.id }
    var wid: CGWindowID? { key.wid }
    var pid: pid_t { key.pid }
    var isWindowlessApp: Bool { key.wid == nil }
    var title = ""
    var size: CGSize?
    var position: CGPoint?
    var placement = SpacePlacement()
    var spaceIds: [UInt64] { placement.ids }
    var spaceIndexes: [Int] { placement.indexes }
    var isOnAllSpaces: Bool { spaceIds.count > 1 }
    var spaceIsBorrowed: Bool { placement.isBorrowed }
    var fullscreen = Fullscreen.windowed
    var isFullscreen: Bool { fullscreen != .windowed }
    var isMinimized = false
    var isMainWindow = false
    var cgsPhantomLatch = false
    // An order-in also accompanies Space changes and unhide. It alone says nothing about keyboard focus.
    var isOrderedIn = false
    var alpha: Float = 1
    // Background tabs can retain the size and position of another window. Their last Space can disambiguate them.
    var lastLeftSpaceId: UInt64?
    var replacedByWid: CGWindowID?
    var replacedWid: CGWindowID?
    var tabCount = 0
    var tabGroupObservation = TabGroupObservation.unknown
    var untrackedTabTitles = [String]()
    var spaceMembershipObservation = SpaceMembershipObservation.unavailable
    var focusedAt = FocusTime.unobserved
    var lastFocusOrder = 0
    var creationOrder = 0
    var hasThumbnail = false
    var lifecycle = WindowLifecycleState.alive
    var trackingSource: WindowTrackingSource {
        switch lifecycle {
        case .native: .native
        case .unverified: .attentionCandidate
        case .alive, .axElementEnded, .replacementPending, .surfaceEnded, .confirmedClosed: .accessibility
        }
    }

    mutating func apply(_ snapshot: WsWindowSnapshot) {
        precondition(wid == snapshot.wid)
        if let frame = snapshot.frame {
            position = frame.origin
            size = frame.size
        }
        if let opacity = snapshot.alpha { alpha = opacity }
        fullscreen = .init(observed: snapshot.isFullscreen)
        isMinimized = snapshot.isMinimized
    }

    // Electron can keep a closed surface for 150 ms or longer. Hiding WeChat can invalidate a live element (#6020).
    func isClosingOffScreen(appHidden: Bool) -> Bool {
        lifecycle == .axElementEnded && !isOrderedIn && !appHidden
    }

    func visibility(for app: ApplicationState, groups: TabGroupsTable, held: Set<CGWindowID>,
                    hasSpace: (CGWindowID) -> Bool) -> WindowState {
        var facts = rawVisibility(isTabbed: false)
        facts.isHeldVisibleForTab = wid.map(held.contains) ?? false
        if trackingSource == .native || facts.isHeldVisibleForTab {
            facts.isPhantom = false
        } else if let wid, let group = groups.groupId(of: wid),
                  groups.hasScreenClaim(group, memberHasClaim: { held.contains($0) || hasSpace($0) }) {
            facts.isPhantom = false
        } else {
            facts.isPhantom = PhantomWindowDetector.syncVerdict(facts, app, isOrderedIn: isOrderedIn, alpha: alpha)
        }
        facts.isTabbed = wid.map(groups.isTabbed) ?? false
        return facts
    }

    func rawVisibility(isTabbed: Bool) -> WindowState {
        WindowState(isPhantom: cgsPhantomLatch, isWindowlessApp: isWindowlessApp,
                    isFullscreen: isFullscreen, isMinimized: isMinimized, isTabbed: isTabbed,
                    spaceIds: spaceIds, title: title)
    }
}

enum WindowLifecycleState: Equatable {
    case native
    case unverified
    case alive
    case axElementEnded
    case replacementPending
    case surfaceEnded
    case confirmedClosed

    var acceptsLivenessCheck: Bool {
        switch self {
        case .alive, .replacementPending: true
        case .native, .unverified, .axElementEnded, .surfaceEnded, .confirmedClosed: false
        }
    }
}

enum AxElementEndVerdict: Equatable {
    case replacementFound
    case inconclusive
    case confirmedClosed
}

typealias TabGroupToken = UInt64

enum TabGroupObservation: Equatable {
    case unknown
    case standalone
    case group(titles: [String], token: TabGroupToken?)

    var titles: [String]? {
        guard case .group(let titles, _) = self else { return nil }
        return titles
    }

    var token: TabGroupToken? {
        guard case .group(_, let token) = self else { return nil }
        return token
    }
}

struct SpaceMembershipObservation: Equatable {
    let spaceIds: [UInt64]?

    private init(_ ids: [UInt64]?) { spaceIds = ids }

    static let unavailable = Self(nil)

    static func valid(_ ids: [UInt64]) -> Bool { ids.allSatisfy { $0 != 0 && $0 != .max } }

    static func known(_ ids: [UInt64]) -> Self {
        guard valid(ids) else { return .unavailable }
        guard ids.count > 1 else { return Self(ids) }
        var seen = Set<UInt64>()
        return Self(ids.filter { seen.insert($0).inserted })
    }

    func covered(by visible: [UInt64]) -> Bool {
        guard let spaceIds else { return false }
        return spaceIds.isEmpty || spaceIds.contains(where: visible.contains)
    }
}

struct SpaceReadings: Equatable {
    enum Answer: Equatable {
        case reported(SpaceMembershipObservation)
        case contradicted
    }

    private let enumeration: [CGWindowID: [UInt64]]
    private(set) var probes = [CGWindowID: Answer]()
    private var superseded = Set<CGWindowID>()

    init(_ enumeration: [CGWindowID: [UInt64]], tracked: some Sequence<CGWindowID>,
         read: (CGWindowID) -> [UInt64]?, placed: ([CGWindowID]) -> Set<CGWindowID>?) {
        self.enumeration = enumeration
        var unplaced = [CGWindowID]()
        for wid in tracked where WindowNumber.isValid(wid) && probes[wid] == nil {
            if let ids = enumeration[wid], !ids.isEmpty, SpaceMembershipObservation.valid(ids) { continue }
            let result = read(wid).map(SpaceMembershipObservation.known) ?? .unavailable
            probes[wid] = .reported(result)
            if result.spaceIds?.isEmpty == true { unplaced.append(wid) }
        }
        // CGS can return [] for IDs it does not recognize. A conflicting WindowServer placement
        // prevents erasure without proving that the window is still alive (#5954).
        if !unplaced.isEmpty {
            guard let reported = placed(unplaced) else {
                for wid in unplaced { probes[wid] = .reported(.unavailable) }
                return
            }
            for wid in unplaced where reported.contains(wid) { probes[wid] = .contradicted }
        }
    }

    mutating func exclude(_ newer: Set<CGWindowID>) { superseded.formUnion(newer) }

    subscript(wid: CGWindowID) -> Answer? {
        guard WindowNumber.isValid(wid), !superseded.contains(wid) else { return nil }
        if let answer = probes[wid] { return answer }
        guard let ids = enumeration[wid], !ids.isEmpty else { return nil }
        return .reported(.known(ids))
    }
}

struct SpacePlacement: Equatable {
    let ids: [UInt64]
    let indexes: [Int]
    private(set) var isBorrowed = false

    init(_ ids: [UInt64] = [], indexById: [UInt64: Int] = [:]) {
        self.ids = SpaceMembershipObservation.known(ids).spaceIds ?? []
        indexes = self.ids.compactMap { indexById[$0] }
    }

    func matches(_ reported: [UInt64], indexById: [UInt64: Int]) -> Bool {
        guard !isBorrowed, ids == reported else { return false }
        var position = 0
        for id in reported {
            guard let index = indexById[id] else { continue }
            guard position < indexes.count, indexes[position] == index else { return false }
            position += 1
        }
        return position == indexes.count
    }

    var canBorrow: Bool { ids.isEmpty || isBorrowed }

    var borrowed: Self {
        var copy = self
        copy.isBorrowed = !ids.isEmpty
        return copy
    }
}

struct WindowReference<Owner: AnyObject> {
    let wid: CGWindowID
    private weak var owner: Owner?

    init?(_ wid: CGWindowID, in windows: [CGWindowID: Owner]) {
        guard let owner = windows[wid] else { return nil }
        self.wid = wid
        self.owner = owner
    }

    func isCurrent(in windows: [CGWindowID: Owner]) -> Bool {
        guard let owner else { return false }
        return windows[wid] === owner
    }
}

struct TabGroupsTable: Equatable {
    struct Replacement<Owner: AnyObject> {
        private let id: Int
        private let wasRepresentative: Bool
        private let peers: [WindowReference<Owner>]

        init?(removing wid: CGWindowID, from table: TabGroupsTable, windows: [CGWindowID: Owner]) {
            guard let id = table.groupId(of: wid), let group = table.records[id] else { return nil }
            self.id = id
            wasRepresentative = group.representative == wid
            peers = group.members.compactMap { $0 == wid ? nil : WindowReference($0, in: windows) }
        }

        func restoring(_ newWid: CGWindowID, in table: TabGroupsTable,
                       windows: [CGWindowID: Owner]) -> (members: [CGWindowID], representative: CGWindowID)? {
            guard table.groupId(of: newWid) == nil, windows[newWid] != nil else { return nil }
            if let group = table.records[id] {
                guard peers.contains(where: { $0.isCurrent(in: windows) && table.groupId(of: $0.wid) == id }) else { return nil }
                return ([newWid] + group.members, wasRepresentative ? newWid : group.representative)
            }
            let survivors = peers.filter { $0.isCurrent(in: windows) }
            guard survivors.count == 1, let wid = survivors.first?.wid, wid != newWid,
                  table.groupId(of: wid) == nil else { return nil }
            return ([newWid, wid], wasRepresentative ? newWid : wid)
        }
    }

    struct Group: Equatable {
        fileprivate(set) var members: [CGWindowID]
        private(set) var representative: CGWindowID

        fileprivate init?(_ candidates: [CGWindowID], representative: CGWindowID) {
            var seen = Set<CGWindowID>()
            let members = candidates.filter { seen.insert($0).inserted }
            guard members.count > 1, seen.contains(representative) else { return nil }
            self.members = members
            self.representative = representative
        }

        fileprivate mutating func select(_ wid: CGWindowID) -> Bool {
            guard representative != wid, members.contains(wid) else { return false }
            representative = wid
            return true
        }
    }

    private(set) var records = [Int: Group]()
    private var groupByWid = [CGWindowID: Int]()
    private var nextGroupId = 1
    private(set) var tokenByWid = [CGWindowID: TabGroupToken]()

    struct Mutation {
        var changed = false
        var ungroupedWids = [CGWindowID]()
        var logs = [String]()
    }

    typealias RepresentativePicker = ([CGWindowID], TabGroupsTable) -> CGWindowID?

    func groupId(of wid: CGWindowID) -> Int? { groupByWid[wid] }

    func group(of wid: CGWindowID) -> Group? {
        groupByWid[wid].flatMap { records[$0] }
    }

    // AX only exposes a bar's token on the selected tab. Missing reads are routine in fullscreen.
    mutating func recordToken(_ token: TabGroupToken?, for wid: CGWindowID) {
        if let token { tokenByWid[wid] = token }
    }

    func siblingWids(of wid: CGWindowID) -> [CGWindowID]? { group(of: wid)?.members }

    func isTabbed(_ wid: CGWindowID) -> Bool {
        guard let group = group(of: wid) else { return false }
        return group.representative != wid
    }

    func hasScreenClaim(_ gid: Int, memberHasClaim: (CGWindowID) -> Bool) -> Bool {
        records[gid]?.members.contains(where: memberHasClaim) == true
    }

    mutating func admitInactive(_ wid: CGWindowID, to existingGroup: Int) -> Bool {
        guard groupByWid[wid] == nil, records[existingGroup] != nil else { return false }
        records[existingGroup]?.members.append(wid)
        groupByWid[wid] = existingGroup
        return true
    }

    mutating func form(_ wids: [CGWindowID], representative: CGWindowID, reason: String,
                       repPicker: RepresentativePicker) -> Mutation {
        guard let group = Group(wids, representative: representative) else { return Mutation() }
        var incumbent: Int?
        var retained = 0
        for member in group.members {
            guard let id = groupByWid[member] else { continue }
            if let incumbent, incumbent != id {
                retained = 0
                break
            }
            incumbent = id
            retained += 1
        }
        if let id = incumbent, let current = records[id], current.members.count == retained {
            records[id] = group
            if retained != group.members.count {
                for member in group.members { groupByWid[member] = id }
                return Mutation(changed: true, logs: ["group grow g\(id) rep=#\(representative) members=\(group.members) reason=\(reason)"])
            }
            guard current.representative != representative else { return Mutation() }
            return Mutation(changed: true, logs: ["group rep g\(id) rep=#\(representative) reason=\(reason)"])
        }
        let previous = Set(group.members.compactMap { groupByWid[$0] })
        let gid = nextGroupId
        nextGroupId += 1
        records[gid] = group
        for wid in group.members { groupByWid[wid] = gid }
        var result = retainSurvivors(previous.sorted(), reason: "\(reason)→g\(gid)", repPicker: repPicker)
        result.logs.append("group form g\(gid) rep=#\(representative) members=\(group.members) reason=\(reason)")
        return result
    }

    mutating func remove(_ wid: CGWindowID, reason: String, repPicker: RepresentativePicker) -> Mutation {
        tokenByWid[wid] = nil
        guard let gid = groupByWid.removeValue(forKey: wid) else { return Mutation() }
        var result = retainSurvivors([gid], reason: "\(reason) -#\(wid)", repPicker: repPicker)
        result.ungroupedWids.insert(wid, at: 0)
        return result
    }

    mutating func setRepresentative(_ wid: CGWindowID, reason: String) -> Mutation {
        guard let gid = groupByWid[wid], records[gid]?.select(wid) == true else { return Mutation() }
        return Mutation(changed: true, logs: ["group rep g\(gid) rep=#\(wid) reason=\(reason)"])
    }

    private mutating func retainSurvivors(_ affected: [Int], reason: String, repPicker: RepresentativePicker) -> Mutation {
        var result = Mutation(changed: true)
        var needRepresentative = [Int]()
        for gid in affected {
            guard let group = records[gid] else { continue }
            let survivors = group.members.filter { groupByWid[$0] == gid }
            if survivors.count < 2 {
                records[gid] = nil
                if let last = survivors.first {
                    groupByWid[last] = nil
                    tokenByWid[last] = nil
                    result.ungroupedWids.append(last)
                }
                result.logs.append("group dissolve g\(gid) reason=\(reason)")
                continue
            }
            let retained = groupByWid[group.representative] == gid
            records[gid] = Group(survivors, representative: retained ? group.representative : survivors[0])
            if !retained { needRepresentative.append(gid) }
        }
        for gid in needRepresentative {
            guard let members = records[gid]?.members, let pick = repPicker(members, self) else { continue }
            _ = records[gid]?.select(pick)
        }
        for gid in affected {
            guard let group = records[gid] else { continue }
            result.logs.append("group shrink g\(gid) members=\(group.members) rep=#\(group.representative) reason=\(reason)")
        }
        return result
    }
}

struct TrackedWindows: RandomAccessCollection, Equatable {
    private var rows: [TrackedWindow]
    private let byID: [CGWindowID: Int]
    private var writes = [UInt64]()

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.rows == rhs.rows }

    init(_ rows: [TrackedWindow] = []) {
        self.rows = rows
        var byID = [CGWindowID: Int](minimumCapacity: rows.count)
        for i in rows.indices.reversed() {
            if let wid = rows[i].wid { byID[wid] = i }
        }
        self.byID = byID
    }

    var startIndex: Int { rows.startIndex }
    var endIndex: Int { rows.endIndex }

    func index(of wid: CGWindowID) -> Int? { byID[wid] }

    private mutating func markWritten(_ index: Int) {
        if writes.isEmpty { writes = [UInt64](repeating: 0, count: (rows.count + 63) / 64) }
        writes[index >> 6] |= 1 << (index & 63)
    }

    private mutating func applyWrites(_ visit: (Int, inout TrackedWindow) -> Void) {
        for word in writes.indices where writes[word] != 0 {
            var bits = writes[word]
            while bits != 0 {
                let index = word * 64 + bits.trailingZeroBitCount
                let key = rows[index].key
                visit(index, &rows[index])
                precondition(rows[index].key == key)
                bits &= bits - 1
            }
            writes[word] = 0
        }
    }

    final class Projection {
        private var cached: TrackedWindows?

        func invalidate() { cached = nil }

        func take(_ read: @autoclosure () -> [TrackedWindow]) -> TrackedWindows {
            defer { cached = nil }
            return cached ?? TrackedWindows(read())
        }

        func store(_ reduced: inout TrackedWindows, applying: (Int, inout TrackedWindow) -> Void) {
            reduced.applyWrites(applying)
            cached = reduced
        }

        func update(_ row: TrackedWindow) {
            guard cached != nil else { return }
            guard let wid = row.wid, let i = cached?.index(of: wid),
                  cached?.rows[i].key == row.key else { return invalidate() }
            cached?.rows[i] = row
        }
    }

    fileprivate mutating func promote(_ i: Int, at time: FocusTime) -> [CGWindowID]? {
        guard let wid = rows[i].wid, let ranked = indicesByFocusRank() else { return nil }
        var previous = time
        for index in ranked {
            let focus = rows[index].focusedAt
            guard previous >= focus else { return nil }
            previous = focus
        }
        let oldRank = rows[i].lastFocusOrder
        let displaced = oldRank > 0 ? rows[ranked[0]].wid : nil
        for rank in 0..<oldRank {
            let index = ranked[rank]
            markWritten(index)
            rows[index].lastFocusOrder = rank + 1
        }
        markWritten(i)
        rows[i].lastFocusOrder = 0
        rows[i].focusedAt = time
        return displaced.map { [wid, $0] } ?? [wid]
    }

    private func indicesByFocusRank() -> [Int]? {
        var order = [Int](repeating: endIndex, count: count)
        for i in rows.indices {
            let rank = rows[i].lastFocusOrder
            guard order.indices.contains(rank), order[rank] == endIndex else { return nil }
            order[rank] = i
        }
        return order
    }

    subscript(index: Int) -> TrackedWindow {
        _read { yield rows[index] }
        _modify {
            markWritten(index)
            let identity = rows[index].key
            defer { precondition(rows[index].key == identity) }
            yield &rows[index]
        }
    }
}

struct TrackedWindowState: Equatable {
    var windows = TrackedWindows()
    var apps = [pid_t: ApplicationState]()
    var groups = TabGroupsTable()
    var held = Set<CGWindowID>()

    enum UntrackedMembership: Equatable {
        case joined(UInt64)
        case departed(UInt64, successorGroup: Int? = nil)

        func wasRemoved(before observation: SpaceMembershipObservation) -> Bool {
            guard case .departed(let space, _) = self, let ids = observation.spaceIds else { return false }
            return ids.isEmpty || ids == [space]
        }
    }

    mutating func recordSuccessor(_ id: Int, for wid: CGWindowID) {
        guard case .departed(let space, _) = carried.untrackedMembership[wid],
              let group = groups.records[id], let active = window(group.representative) else { return }
        guard active.spaceIds.contains(space) || (active.fullscreen == .observed && group.members.contains { member in
            guard let tab = window(member) else { return false }
            if tab.spaceIsBorrowed { return tab.spaceIds.contains(space) }
            return tab.spaceIds.isEmpty && held.contains(member) && tab.lastLeftSpaceId == space
        }) else { return }
        carried.untrackedMembership[wid] = .departed(space, successorGroup: id)
    }

    enum FocusPromotion: Equatable {
        case visibleSpaceJoin
        case orderedIn(at: TimeInterval, frontmostPid: pid_t)

        func timeForDiscovery(pid: pid_t, created: Bool, replacedAnother: Bool, now: TimeInterval) -> TimeInterval? {
            guard !created || replacedAnother else { return nil }
            switch self {
            case .visibleSpaceJoin: return now
            case let .orderedIn(at, frontmostPid): return frontmostPid == pid ? at : nil
            }
        }
    }

    var now: TimeInterval = 0

    struct WindowMoment: Equatable {
        let wid: CGWindowID
        let at: TimeInterval

        func recent(at now: TimeInterval) -> Self? {
            (0..<WindowEventReducer.recentPairingWindow).contains(now - at) ? self : nil
        }
    }

    // Finder can switch tabs without sending a creation event. Only discovery tells us the new ID's process.
    enum PendingHandoverEdge: Equatable {
        case joined(after: CGWindowID)
        case left(before: CGWindowID)

        var partnerWid: CGWindowID {
            switch self {
            case .joined(let wid), .left(let wid): wid
            }
        }
    }

    // The bridge rebuilds all other state from the live model on every dispatch.
    struct Carried: Equatable {
        enum CreationPhase { case created, orderedIn, geometryChanged }
        var recentlyCreated = [CGWindowID: CreationPhase]()
        var pendingFocusPromotion = [CGWindowID: FocusPromotion]()
        var moveDiscoveryAt = [CGWindowID: TimeInterval]()
        var standaloneSpaceDepartures = [CGWindowID: TimeInterval]()
        var newTabBarObservedAt = [CGWindowID: TimeInterval]()
        var offScreen = Set<CGWindowID>()
        var transparentRereads = [CGWindowID: Int]()
        var lastCreation: WindowMoment?
        // Hidden Spaces still receive tab handovers, but only visible joins can keep a tile on screen.
        var lastUntrackedJoin: WindowMoment?
        var lastVisibleJoin: WindowMoment?
        var pendingGroupInheritance = [CGWindowID: [CGWindowID]]()
        // Entering fullscreen can join the new Space before leaving the previous one.
        var untrackedMembership = [CGWindowID: UntrackedMembership]()
        var deferredSpaceJoins: Set<CGWindowID>?
        var lastSpaceJoin = [UInt64: WindowMoment]()
        var lastSpaceLeave = [UInt64: WindowMoment]()
        var pendingHandoverEdge = [CGWindowID: PendingHandoverEdge]()

        func successor(to wid: CGWindowID, on spaceId: UInt64, at now: TimeInterval,
                       isUntracked: (CGWindowID) -> Bool) -> CGWindowID? {
            var next: WindowMoment?
            if let join = lastUntrackedJoin?.recent(at: now), join.wid != wid,
               untrackedMembership[join.wid] == .joined(spaceId), isUntracked(join.wid) {
                next = join
            }
            if let creation = lastCreation?.recent(at: now), creation.wid != wid,
               isUntracked(creation.wid), next.map({ creation.at > $0.at }) ?? true {
                return creation.wid
            }
            return next?.wid
        }

        mutating func retire(_ wid: CGWindowID) {
            deferredSpaceJoins?.remove(wid)
            moveDiscoveryAt[wid] = nil
            standaloneSpaceDepartures[wid] = nil
            newTabBarObservedAt[wid] = nil
            transparentRereads[wid] = nil
            offScreen.remove(wid)
            untrackedMembership[wid] = nil
            recentlyCreated[wid] = nil
            pendingFocusPromotion[wid] = nil
            if lastCreation?.wid == wid { lastCreation = nil }
            if lastUntrackedJoin?.wid == wid { lastUntrackedJoin = nil }
            if lastVisibleJoin?.wid == wid { lastVisibleJoin = nil }
            for (space, join) in lastSpaceJoin where join.wid == wid { lastSpaceJoin[space] = nil }
            for (space, leave) in lastSpaceLeave where leave.wid == wid { lastSpaceLeave[space] = nil }
            pendingHandoverEdge[wid] = nil
            for (key, edge) in pendingHandoverEdge where edge.partnerWid == wid {
                pendingHandoverEdge[key] = nil
            }
            pendingGroupInheritance[wid] = nil
            for (key, group) in pendingGroupInheritance where group.contains(wid) {
                let remaining = group.filter { $0 != wid }
                pendingGroupInheritance[key] = remaining.isEmpty ? nil : remaining
            }
        }
    }
    var carried = Carried()

    var visibleSpaces = [UInt64]()
    // periphery:ignore - projection no reducer reads today; `TrackedWindowStateFieldsTests` pins the set
    var currentSpaceId: UInt64 = 0
    var spaceIndexById = [UInt64: Int]()
    var frontmostPid: pid_t?

    func window(_ wid: CGWindowID) -> TrackedWindow? {
        windowIndex(wid).map { windows[$0] }
    }

    func windowIndex(_ wid: CGWindowID) -> Int? {
        windows.index(of: wid)
    }

    func appState(_ pid: pid_t) -> ApplicationState {
        apps[pid] ?? ApplicationState(pid: pid, bundleIdentifier: nil, localizedName: nil, isHidden: false)
    }

    func isTabbed(_ w: TrackedWindow) -> Bool {
        w.wid.map { groups.isTabbed($0) } ?? false
    }

    func isPhantom(_ w: TrackedWindow) -> Bool {
        w.visibility(for: appState(w.pid), groups: groups, held: held) {
            window($0)?.spaceIds.isEmpty == false
        }.isPhantom
    }

    func tabWindow(_ w: TrackedWindow) -> TabWindow {
        tabWindow(w, in: groups)
    }

    func tabWindow(_ w: TrackedWindow, in table: TabGroupsTable) -> TabWindow {
        let wid = w.wid ?? 0
        return TabWindow(pid: w.pid, wid: wid, size: w.size, position: w.position,
            spaceIds: w.spaceIds, title: w.title, isTabbed: table.isTabbed(wid),
            isFullscreen: w.fullscreen == .observed,
            isMinimized: w.isMinimized, tabbedSiblingWids: table.siblingWids(of: wid),
            isHeld: held.contains(wid),
            spaceIsBorrowed: w.spaceIsBorrowed,
            isOrderedIn: w.isOrderedIn,
            lastFocusOrder: w.lastFocusOrder,
            lastLeftSpaceId: w.lastLeftSpaceId,
            replacedByWid: w.replacedByWid,
            replacedWid: w.replacedWid,
            tabCount: w.tabCount,
            tabGroupToken: table.tokenByWid[wid])
    }

    private func repPicker(_ remaining: [CGWindowID], _ table: TabGroupsTable) -> CGWindowID? {
        TabGroupResolver.groupRepresentative(remaining.compactMap { wid in window(wid).map { tabWindow($0, in: table) } })
    }

    @discardableResult
    mutating func formGroup(_ wids: [CGWindowID], representative: CGWindowID, reason: String) -> (changed: Bool, logs: [String]) {
        guard let owner = window(representative)?.pid, wids.allSatisfy({ window($0)?.pid == owner }) else {
            return (false, [])
        }
        var table = groups
        let m = table.form(wids, representative: representative, reason: reason, repPicker: repPicker)
        groups = table
        return (m.changed, m.logs)
    }

    @discardableResult
    mutating func removeFromGroup(_ wid: CGWindowID, reason: String) -> [String] {
        var table = groups
        let m = table.remove(wid, reason: reason, repPicker: repPicker)
        groups = table
        return m.logs
    }

    @discardableResult
    mutating func setGroupRepresentative(_ wid: CGWindowID, reason: String) -> (changed: Bool, logs: [String]) {
        var table = groups
        let m = table.setRepresentative(wid, reason: reason)
        groups = table
        return (m.changed, m.logs)
    }

    // periphery:ignore - assertion accessor for MRU tests
    var mruFrontWid: CGWindowID? { windows.first { $0.lastFocusOrder == 0 }?.wid }

    // If a close arrives after the user switched apps, a new placeholder must retain the previous focus time.
    mutating func inheritWindowlessFocus(_ id: String, replacing removed: [TrackedWindow] = [],
                                        previousWindowlessFocus: FocusTime = .unobserved) {
        guard let i = windows.firstIndex(where: { $0.id == id && $0.isWindowlessApp }) else { return }
        let pid = windows[i].pid
        let departed = removed.filter { $0.pid == pid && !$0.isWindowlessApp }
        let candidates = departed.isEmpty ? windows.filter { $0.pid == pid && !$0.isWindowlessApp } : departed
        guard let previous = candidates.min(by: { $0.lastFocusOrder < $1.lastFocusOrder }),
              previous.focusedAt >= previousWindowlessFocus else {
            guard previousWindowlessFocus != .unobserved else { return }
            windows[i].focusedAt = previousWindowlessFocus
            recomputeFocusRanks()
            return
        }
        let removedBefore = departed.isEmpty ? 0 : removed.filter { $0.lastFocusOrder < previous.lastFocusOrder }.count
        let restoredBefore = departed.isEmpty ? 0 : windows.filter { w in
            w.id != id && w.isWindowlessApp && removed.contains {
                $0.pid == w.pid && !$0.isWindowlessApp && $0.lastFocusOrder < previous.lastFocusOrder
            }
        }.count
        let inheritedRank = min(max(0, previous.lastFocusOrder - removedBefore + restoredBefore), windows.count - 1)
        let appendedRank = windows[i].lastFocusOrder
        for j in windows.indices where j != i && windows[j].lastFocusOrder >= inheritedRank
            && windows[j].lastFocusOrder < appendedRank {
            windows[j].lastFocusOrder += 1
        }
        windows[i].focusedAt = previous.focusedAt
        windows[i].lastFocusOrder = inheritedRank
        recomputeFocusRanks()
    }

    mutating func noteWindowlessFocus(_ pid: pid_t, at: TimeInterval) -> [CGWindowID]? {
        guard let i = windows.firstIndex(where: { $0.pid == pid && $0.isWindowlessApp }),
              !windows.contains(where: { $0.pid == pid && !$0.isWindowlessApp && !isPhantom($0) }) else { return nil }
        let previous = mruFrontWid
        windows[i].focusedAt = max(windows[i].focusedAt, FocusTime(at))
        recomputeFocusRanks()
        return windows[i].lastFocusOrder == 0 ? previous.map { [$0] } ?? [] : []
    }

    // A changed rank alone says nothing about a window’s pixels. Only active and inactive appearances may have changed.
    mutating func noteFocus(_ wid: CGWindowID, at: TimeInterval) -> [CGWindowID] {
        let time = FocusTime(at)
        guard time != .unobserved, let fi = windowIndex(wid), time >= windows[fi].focusedAt else { return [wid] }
        if let captures = windows.promote(fi, at: time) { return captures }
        let previous = mruFrontWid
        windows[fi].focusedAt = time
        recomputeFocusRanks(preferring: wid)
        guard windows[fi].lastFocusOrder == 0, let previous, previous != wid else { return [wid] }
        return [wid, previous]
    }

    mutating func recomputeFocusRanks(preferring preferred: CGWindowID? = nil) {
        let preferredIndex = preferred.flatMap(windowIndex)
        func precedes(_ a: Int, _ b: Int) -> Bool {
            let lhs = windows[a].focusedAt, rhs = windows[b].focusedAt
            if lhs != rhs { return lhs > rhs }
            if a == preferredIndex || b == preferredIndex { return a == preferredIndex && b != preferredIndex }
            return windows[a].lastFocusOrder < windows[b].lastFocusOrder
        }
        let ranked = windows.indices.sorted(by: precedes)
        for (rank, i) in ranked.enumerated() where windows[i].lastFocusOrder != rank {
            windows[i].lastFocusOrder = rank
        }
    }

    mutating func seedFocusOrderFromZOrder(_ widsTopFirst: [CGWindowID]) -> [CGWindowID] {
        var ranks = [Int](repeating: Int.max, count: windows.count)
        for (stack, wid) in widsTopFirst.enumerated() {
            if let i = windowIndex(wid) { ranks[i] = stack }
        }
        let ordered = windows.indices.sorted { a, b in
            let lhs = windows[a].focusedAt, rhs = windows[b].focusedAt
            if lhs != rhs { return lhs > rhs }
            if ranks[a] != ranks[b] { return ranks[a] < ranks[b] }
            return windows[a].lastFocusOrder < windows[b].lastFocusOrder
        }
        for (rank, i) in ordered.enumerated() { ranks[i] = rank }
        var changed = [CGWindowID]()
        for i in windows.indices where windows[i].lastFocusOrder != ranks[i] {
            windows[i].lastFocusOrder = ranks[i]
            if let wid = windows[i].wid { changed.append(wid) }
        }
        return changed
    }

    func mruBumpLog(_ wid: CGWindowID, _ source: AttentionWriteSource) -> String {
        let w = window(wid)
        let by = source == .attentionReducer ? "attention" : "repair"
        return "mru bump #\(wid) \(apps[w?.pid ?? 0]?.localizedName ?? "?") by=\(by) from=\(w?.lastFocusOrder ?? 0) sp\(w?.spaceIds ?? [])"
    }

    func removalLog(_ wid: CGWindowID, reason: String) -> String {
        let w = window(wid)
        return "remove #\(wid) \(apps[w?.pid ?? 0]?.localizedName ?? "?") reason=\(reason)"
            + " mru=\(w?.lastFocusOrder ?? -1) sp\(w?.spaceIds ?? []) tabbed=\(w.map { isTabbed($0) } ?? false)"
            + " held=\(held.contains(wid)) title='\(w?.title ?? "")'"
    }

    func activeTabSibling(of w: TrackedWindow) -> TrackedWindow? {
        guard let wid = w.wid, let active = groups.group(of: wid)?.representative, active != wid else { return nil }
        return window(active)
    }

    mutating func applyWindowSpaces(_ wid: CGWindowID, spaceIds queried: [UInt64])
        -> (changed: Bool, unphantomedRealWindow: Bool) {
        guard let index = windowIndex(wid) else { return (false, false) }
        return applyWindowSpaces(at: index, observation: .known(queried))
    }

    mutating func applyWindowSpaces(at i: Int, observation: SpaceMembershipObservation)
        -> (changed: Bool, unphantomedRealWindow: Bool) {
        guard let ids = observation.spaceIds else { return (false, false) }
        let before = windows[i].placement
        let next: SpacePlacement
        if ids.isEmpty, let activeTab = activeTabSibling(of: windows[i]) {
            next = activeTab.placement.borrowed
        } else if before.matches(ids, indexById: spaceIndexById) {
            next = before
        } else {
            next = SpacePlacement(ids, indexById: spaceIndexById)
        }
        let changed = before.ids != next.ids
        let wasPhantom = changed && isPhantom(windows[i])
        if windows[i].spaceMembershipObservation != observation { windows[i].spaceMembershipObservation = observation }
        if before != next { windows[i].placement = next }
        if before.ids.isEmpty, !next.ids.isEmpty { windows[i].cgsPhantomLatch = false }
        let unphantomed = wasPhantom && !isPhantom(windows[i]) && !windows[i].isWindowlessApp
        return (changed, unphantomed)
    }

    mutating func applySpaceMembershipDelta(_ wid: CGWindowID, spaceId: UInt64, added: Bool)
        -> (changed: Bool, unphantomedRealWindow: Bool) {
        guard spaceId != 0, spaceId != .max, let i = windowIndex(wid) else { return (false, false) }
        let wasEmpty = windows[i].spaceIds.isEmpty
        let wasPhantom = isPhantom(windows[i])
        // An incoming delta replaces any borrowed membership. A union would pass the borrowed IDs off as observed.
        var ids = windows[i].spaceIsBorrowed ? [] : windows[i].spaceIds
        if added {
            guard !ids.contains(spaceId) else { return (false, false) }
            ids.append(spaceId)
        } else {
            guard let j = ids.firstIndex(of: spaceId) else { return (false, false) }
            ids.remove(at: j)
        }
        windows[i].placement = SpacePlacement(ids, indexById: spaceIndexById)
        windows[i].spaceMembershipObservation = .known(ids)
        // Minimized windows can occupy a Space without being on screen.
        if ids.isEmpty { windows[i].isOrderedIn = false }
        if wasEmpty, !ids.isEmpty { windows[i].cgsPhantomLatch = false }
        let unphantomed = wasPhantom && !isPhantom(windows[i]) && !windows[i].isWindowlessApp
        return (true, unphantomed)
    }

    mutating func clearPhantomOnFocus(_ wid: CGWindowID) -> Bool {
        guard let i = windowIndex(wid) else { return false }
        let wasPhantom = isPhantom(windows[i])
        windows[i].cgsPhantomLatch = false
        return wasPhantom && !isPhantom(windows[i]) && !windows[i].isWindowlessApp
    }
}

struct WsWindowSnapshot: Equatable {
    let wid: CGWindowID
    let frame: CGRect?
    let isFullscreen: Bool
    let isVisible: Bool
    let isMinimized: Bool
    let alpha: Float?

    init(wid: CGWindowID, position: CGPoint, size: CGSize, isFullscreen: Bool, isVisible: Bool,
         isMinimized: Bool = false, alpha: Float = 1) {
        self.wid = wid
        let frame = CGRect(origin: position, size: size)
        self.frame = frame.isUsableWindowFrame ? frame : nil
        self.isFullscreen = isFullscreen
        self.isVisible = isVisible
        self.isMinimized = isMinimized
        self.alpha = (0...1).contains(alpha) ? alpha : nil
    }
}

enum WindowDiscovery: Equatable {
    enum Change { case inserted, existing }

    enum Presence: Equatable {
        case inactiveTab
        case onScreen(SpaceMembershipObservation)
        case offScreen(SpaceMembershipObservation)

        init(orderedIn: Bool, spaces: SpaceMembershipObservation) {
            self = orderedIn ? .onScreen(spaces) : .offScreen(spaces)
        }

        var spaces: SpaceMembershipObservation {
            switch self {
            case .inactiveTab: return .unavailable
            case .onScreen(let spaces), .offScreen(let spaces): return spaces
            }
        }

        var isOrderedIn: Bool {
            if case .onScreen = self { return true }
            return false
        }
    }

    case rejected
    case admitted(Change, Presence, TabGroupObservation)
}

enum ReducerInput: Equatable {
    case windowCreated(wid: CGWindowID, now: TimeInterval, inSpaceTransition: Bool)
    case windowDestroyed(wid: CGWindowID)
    case windowMovedOrResized(wid: CGWindowID, resized: Bool = false, inSpaceTransition: Bool)
    case windowOrderedIn(wid: CGWindowID, now: TimeInterval, inSpaceTransition: Bool)
    case windowOrderedOut(wid: CGWindowID, inSpaceTransition: Bool)
    case windowFocused(wid: CGWindowID, now: TimeInterval)
    case spaceMembershipChanged(wid: CGWindowID, spaceId: UInt64, added: Bool,
                                now: TimeInterval, inSpaceTransition: Bool)
    case spaceTransitionStarted
    case spaceChangeSettled
    case appActivated(pid: pid_t, now: TimeInterval)

    case discoveryLanded(wid: CGWindowID, _ discovery: WindowDiscovery)
    case titleAndTabsRead(wid: CGWindowID, tabGroup: TabGroupObservation,
                          reconcileTabs: Bool, changedSoFar: Bool, requestedAt: TimeInterval? = nil)
    case windowServerStateRead([WsWindowSnapshot])
    case spacesSynced(SpaceReadings, topologyChanged: Bool)
    case axFocusedWindowRead(pid: pid_t, wid: CGWindowID, viaActivationRead: Bool)
    case axFocusedWindowReadFailed(pid: pid_t)
    case livenessConfirmedDead(wid: CGWindowID)
    case axElementEnded(wid: CGWindowID)
    case axElementReconciled(wid: CGWindowID, verdict: AxElementEndVerdict)
    case cgsWindowListsRead(visible: Set<CGWindowID>, all: Set<CGWindowID>, queried: Set<CGWindowID>)
    case zOrderRead(widsTopFirst: [CGWindowID])

    case attentionCommitted(wid: CGWindowID, observed: CGWindowID, at: TimeInterval)

    case holdReleaseCheck(wid: CGWindowID, attempt: Int)
    case dragOutCheck(wid: CGWindowID, previousRepWid: CGWindowID, attempt: Int, attendedWid: CGWindowID? = nil)
    case standaloneTabCheck(wid: CGWindowID, siblingWid: CGWindowID, phase: StandaloneTabCheck)
}

extension BatchCoalescer where Key == CGWindowID {
    func invalidate(for input: ReducerInput) {
        // Focus supersedes visibility but carries no fullscreen state. The Space's final read
        // can be the last opportunity to learn it, even when the window is already visible.
        if case .attentionCommitted = input {
            invalidate(input.invalidatedWindowStateReads, retryInFlight: true)
        } else {
            invalidate(input.invalidatedWindowStateReads)
        }
    }
}

extension ReducerInput {
    var invalidatedWindowStateReads: Set<CGWindowID> {
        switch self {
        case .windowOrderedIn(let wid, _, _), .windowOrderedOut(let wid, _), .windowDestroyed(let wid),
             .spaceMembershipChanged(let wid, _, _, _, _), .discoveryLanded(let wid, _),
             .livenessConfirmedDead(let wid):
            return [wid]
        case .attentionCommitted(let wid, let observed, _):
            return [wid, observed]
        default:
            return []
        }
    }

}

enum ReducerEffect: Equatable {
    case discoverWindow(wid: CGWindowID)
    case probeWindowLiveness(CGWindowID)
    case readTitleAndTabs(wid: CGWindowID, readTabs: Bool)
    case queryWindowServerState(wids: [CGWindowID])
    case queryWindowServerStateLater(wids: [CGWindowID])
    case discoverInactiveTabs(requesterWid: CGWindowID)
    case applyFocus(CGWindowID)
    case refreshUi(wids: [CGWindowID], onlyWhileSwitcherOpen: Bool)
    case refreshUiImmediately(wids: [CGWindowID])
    case removeWindow(CGWindowID)
    case reconcileAxElementEnd(CGWindowID)
    case retireSurface(CGWindowID)
    case copyThumbnail(from: CGWindowID, to: CGWindowID)
    case deferCaptureUntilRestoreEnds(wid: CGWindowID)
    case scheduleHoldReleaseCheck(wid: CGWindowID, attempt: Int)
    case scheduleDragOutCheck(wid: CGWindowID, previousRepWid: CGWindowID, attempt: Int)
    case scheduleStandaloneTabCheck(wid: CGWindowID, siblingWid: CGWindowID, phase: StandaloneTabCheck)
    case refreshSpacesTopology
    case refreshSpacesTopologyAndSync
    case updateScreenId(CGWindowID)
    case removeWindowlessPlaceholder(pid: pid_t)
    case addWindowlessPlaceholder(pid: pid_t)
    case readFocusedWindowOnActivation(pid: pid_t)
    case checkShortcutsForFocusedWindow
    case log(String)
}
