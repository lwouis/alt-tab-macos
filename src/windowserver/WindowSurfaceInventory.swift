import Cocoa

struct WindowQueryGuard {
    private var remaining: Set<CGWindowID>
    private(set) var rowsRead = 0
    let ids: [CGWindowID]
    var count: Int { ids.count }

    init(_ requested: [CGWindowID]) {
        remaining = Set(requested)
        remaining.remove(0)
        remaining.remove(.max)
        ids = remaining.count == requested.count ? requested : Array(remaining)
    }

    var canReadAnotherRow: Bool { rowsRead < count }

    mutating func beginRow() -> Bool {
        guard canReadAnotherRow else { return false }
        rowsRead += 1
        return true
    }

    mutating func accepts(_ wid: CGWindowID) -> Bool {
        remaining.remove(wid) != nil
    }
}

struct WindowParentChain {
    enum Stop: Equatable {
        case root
        case missing
        case cycle
        case crossProcess
        case depthLimit
    }

    struct Resolution: Equatable {
        let rows: [WsRawWindow]
        let stop: Stop
    }

    static let maxDepth = 32

    static func resolve(_ start: CGWindowID, fetch: (CGWindowID) -> WsRawWindow?) -> Resolution {
        var rows = [WsRawWindow]()
        var visited = Set<CGWindowID>()
        var current = start
        var owner: pid_t?
        for _ in 0..<maxDepth {
            guard visited.insert(current).inserted else { return Resolution(rows: rows, stop: .cycle) }
            guard WindowNumber.isValid(current), let row = fetch(current), row.wid == current else { return Resolution(rows: rows, stop: .missing) }
            guard owner == nil || owner == row.pid else { return Resolution(rows: rows, stop: .crossProcess) }
            owner = row.pid
            rows.append(row)
            guard row.parentWid != 0 else { return Resolution(rows: rows, stop: .root) }
            current = row.parentWid
        }
        return Resolution(rows: rows, stop: .depthLimit)
    }
}

// ScreenCaptureKit includes visible children by default. A Save sheet can extend past its parent in both axes.
enum CaptureArea {
    static func bounds(_ windowFrame: CGRect, _ wid: CGWindowID, _ pid: pid_t, _ surfaces: [WsRawWindow]) -> CGRect {
        let byWid = Dictionary(surfaces.map { ($0.wid, $0) }, uniquingKeysWith: { first, _ in first })
        return surfaces.reduce(windowFrame) { area, surface in
            isDrawnWith(surface, wid, pid, byWid) ? area.union(surface.bounds) : area
        }
    }

    private static func isDrawnWith(_ surface: WsRawWindow, _ wid: CGWindowID, _ pid: pid_t, _ byWid: [CGWindowID: WsRawWindow]) -> Bool {
        guard surface.wid != wid, surface.pid == pid, WsWindowState.isVisible(surface), surface.bounds.isUsableWindowFrame else { return false }
        let chain = WindowParentChain.resolve(surface.wid) { $0 == wid ? nil : byWid[$0] }
        return chain.stop == .missing && chain.rows.last?.parentWid == wid
    }
}

enum WindowSurfaceInventory {
    private(set) static var byWindowId = [CGWindowID: WsRawWindow]()
    final class Snapshot {
        fileprivate var changed = Set<CGWindowID>()
        fileprivate var exited = Set<pid_t>()
        fileprivate var invalidated = Set<CGWindowID>()

        func includingSubsequentChanges(_ ids: Set<CGWindowID>) -> Set<CGWindowID> {
            guard !changed.isEmpty else { return ids }
            var live = ids
            for wid in changed {
                if WindowSurfaceInventory.raw(wid) == nil { live.remove(wid) } else { live.insert(wid) }
            }
            return live
        }

        func current(_ ids: Set<CGWindowID>) -> Set<CGWindowID> {
            guard !changed.isEmpty || !invalidated.isEmpty else { return ids }
            return ids.subtracting(changed).subtracting(invalidated)
        }
    }
    final class Representation {
        fileprivate let target: WindowIdentity
        fileprivate var completions = [(Bool) -> Void]()
        fileprivate var removed = Set<CGWindowID>()

        fileprivate init(_ target: WindowIdentity) { self.target = target }
    }

    private static var representations = [WindowIdentity: Representation]()

    static func beginRepresentation(_ target: WindowIdentity, completion: @escaping (Bool) -> Void) -> Representation? {
        if let pending = representations[target] {
            pending.completions.append(completion)
            return nil
        }
        let request = Representation(target)
        request.completions.append(completion)
        representations[target] = request
        return request
    }

    static func finishRepresentation(_ request: Representation, _ chain: WindowParentChain.Resolution,
                                     install: (WsRawWindow) -> Bool) {
        let target = request.target
        guard representations[target] === request else { return }
        representations[target] = nil
        let accepted: Bool
        if chain.stop == .root, let root = chain.rows.last, chain.rows.first?.wid == target.wid,
           root.pid == target.process.pid, chain.rows.allSatisfy({ !request.removed.contains($0.wid) }) {
            upsert(chain.rows)
            accepted = install(root)
        } else {
            accepted = false
        }
        for complete in request.completions { complete(accepted) }
    }

    private static var pendingSnapshot: Snapshot?

    private(set) static var hasFullSnapshot = false

    enum Origin { case surface, inactiveTab }

    final class Acquisition {
        fileprivate final class Lookup {}
        fileprivate enum Stage {
            case lookingUp([CGWindowID: Lookup])
            case describing(pid_t, Origin)
        }
        fileprivate let stage: Stage
        fileprivate var delaysFirstSummon: Bool

        fileprivate init(_ stage: Stage, delaysFirstSummon: Bool) {
            self.stage = stage
            self.delaysFirstSummon = delaysFirstSummon
        }

        fileprivate var owner: pid_t? {
            guard case .describing(let pid, _) = stage else { return nil }
            return pid
        }

        func includes(_ wid: CGWindowID) -> Bool { lookup(wid) != nil }

        fileprivate func lookup(_ wid: CGWindowID) -> Lookup? {
            guard case .lookingUp(let requests) = stage else { return nil }
            return requests[wid]
        }
    }
    private static var pendingAcquisitions = [CGWindowID: Acquisition]()

    static var isDiscoveryPending: Bool {
        !hasFullSnapshot || pendingAcquisitions.values.contains { $0.delaysFirstSummon }
    }

    static func beginAcquisitions(_ wids: [CGWindowID]) -> Acquisition {
        var requests = [CGWindowID: Acquisition.Lookup](minimumCapacity: wids.count)
        for wid in wids {
            let previous = pendingAcquisitions[wid]
            guard previous?.owner == nil else { continue }
            requests[wid] = previous?.lookup(wid) ?? Acquisition.Lookup()
        }
        let batch = Acquisition(.lookingUp(requests), delaysFirstSummon: true)
        pendingAcquisitions = pendingAcquisitions.filter { $0.value.owner != nil }
        for wid in requests.keys { pendingAcquisitions[wid] = batch }
        return batch
    }

    static func isCurrent(_ wid: CGWindowID, _ request: Acquisition) -> Bool {
        pendingAcquisitions[wid] === request
    }

    enum LookupResult {
        case accept, stillWaiting, discard
    }

    static func lookupResult(_ wid: CGWindowID, pid: pid_t, batch: Acquisition, found: Bool) -> LookupResult {
        guard byWindowId[wid]?.pid == pid, let current = pendingAcquisitions[wid],
              let request = current.lookup(wid), request === batch.lookup(wid) else { return .discard }
        if current === batch || found { return .accept }
        // A slow app can stay one inventory behind indefinitely. Keep its icon without spending the newer attempt.
        return .stillWaiting
    }

    static func beginDescription(_ wid: CGWindowID, pid: pid_t, origin: Origin = .surface) -> Acquisition? {
        guard WindowNumber.isValid(wid), pid > 0 else { return nil }
        if let row = byWindowId[wid] {
            guard row.pid == pid else { return nil }
        } else if origin == .surface {
            return nil
        }
        let gate = pendingAcquisitions[wid]?.delaysFirstSummon == true
        let description = Acquisition(.describing(pid, origin), delaysFirstSummon: gate)
        pendingAcquisitions[wid] = description
        return description
    }

    // A busy app can retry for several seconds. Only the first attempt may delay the first frame.
    static func retrying(_ request: Acquisition) {
        guard case .describing = request.stage else { return }
        request.delaysFirstSummon = false
    }

    static func finishAcquisition(_ wid: CGWindowID, _ request: Acquisition) {
        if isCurrent(wid, request) { cancelAcquisition(wid) }
    }

    static func cancelAcquisition(_ wid: CGWindowID) {
        pendingAcquisitions[wid] = nil
    }

    static func beginSnapshot() -> Snapshot {
        let snapshot = Snapshot()
        pendingSnapshot = snapshot
        return snapshot
    }

    static func invalidateMembership(_ ids: Set<CGWindowID>) {
        pendingSnapshot?.invalidated.formUnion(ids)
    }

    static func abandon(_ snapshot: Snapshot) {
        if pendingSnapshot === snapshot { pendingSnapshot = nil }
    }

    @discardableResult
    static func replace(_ rows: [WsRawWindow], listed: Set<CGWindowID>? = nil, issuedAt snapshot: Snapshot) -> Bool {
        guard pendingSnapshot === snapshot else { return false }
        pendingSnapshot = nil
        let present = listed ?? Set(rows.map(\.wid))
        for row in rows {
            guard !snapshot.changed.contains(row.wid) else { continue }
            guard !snapshot.exited.contains(row.pid) else {
                snapshot.changed.insert(row.wid)
                continue
            }
            record(row)
        }
        for wid in byWindowId.keys where !present.contains(wid) && !snapshot.changed.contains(wid) {
            byWindowId.removeValue(forKey: wid)
        }
        for (wid, request) in pendingAcquisitions where byWindowId[wid] == nil {
            if case .describing(_, .inactiveTab) = request.stage { continue }
            cancelAcquisition(wid)
        }
        hasFullSnapshot = true
        return true
    }

    static func visibleSurfaces(pid: pid_t) -> [WsRawWindow]? {
        guard hasFullSnapshot else { return nil }
        return byWindowId.values.filter { $0.pid == pid && WsWindowState.isVisible($0) }
    }

    private static func record(_ row: WsRawWindow) {
        if let owner = pendingAcquisitions[row.wid]?.owner ?? byWindowId[row.wid]?.pid,
           owner != row.pid { cancelAcquisition(row.wid) }
        byWindowId[row.wid] = row
    }

    static func upsert(_ rows: [WsRawWindow]) {
        for row in rows {
            record(row)
            pendingSnapshot?.changed.insert(row.wid)
        }
    }

    static func remove(pid: pid_t) {
        for target in representations.keys where target.process.pid == pid { representations[target] = nil }
        pendingSnapshot?.exited.insert(pid)
        for (wid, request) in pendingAcquisitions where request.owner == pid { cancelAcquisition(wid) }
        for wid in byWindowId.values.filter({ $0.pid == pid }).map({ $0.wid }) {
            byWindowId.removeValue(forKey: wid)
            cancelAcquisition(wid)
            pendingSnapshot?.changed.insert(wid)
        }
    }

    static func remove(_ wid: CGWindowID) {
        byWindowId.removeValue(forKey: wid)
        cancelAcquisition(wid)
        pendingSnapshot?.changed.insert(wid)
        for request in representations.values {
            if request.target.wid == wid {
                representations[request.target] = nil
                for complete in request.completions { complete(false) }
            } else {
                request.removed.insert(wid)
            }
        }
    }

    static func raw(_ wid: CGWindowID) -> WsRawWindow? {
        byWindowId[wid]
    }

    static func representativeWid(_ wid: CGWindowID) -> CGWindowID {
        guard let first = byWindowId[wid], first.parentWid != 0 else { return wid }
        var current = first
        var visited = Set([wid])
        while visited.count < WindowParentChain.maxDepth, current.parentWid != 0,
              !visited.contains(current.parentWid),
              let parent = byWindowId[current.parentWid], parent.pid == first.pid {
            visited.insert(parent.wid)
            current = parent
        }
        return current.wid
    }
}
