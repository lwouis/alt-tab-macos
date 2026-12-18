import Cocoa

struct WindowQueryGuard {
    private let requested: Set<CGWindowID>
    private(set) var rowsRead = 0
    private var seen = Set<CGWindowID>()

    init(_ requested: [CGWindowID]) {
        self.requested = Set(requested)
    }

    var canReadAnotherRow: Bool { rowsRead < requested.count }

    mutating func beginRow() -> Bool {
        guard canReadAnotherRow else { return false }
        rowsRead += 1
        return true
    }

    mutating func accepts(_ wid: CGWindowID) -> Bool {
        requested.contains(wid) && seen.insert(wid).inserted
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

    /// Follow private WindowServer parent ids without trusting them to be a finite, same-process tree. The
    /// final row is the last trustworthy representative; a malformed next edge never discards the rows that
    /// were already validated.
    static func resolve(_ start: CGWindowID, fetch: (CGWindowID) -> WsRawWindow?) -> Resolution {
        var rows = [WsRawWindow]()
        var visited = Set<CGWindowID>()
        var current = start
        var owner: pid_t?
        for _ in 0..<maxDepth {
            guard visited.insert(current).inserted else { return Resolution(rows: rows, stop: .cycle) }
            guard let row = fetch(current) else { return Resolution(rows: rows, stop: .missing) }
            guard owner == nil || owner == row.pid else { return Resolution(rows: rows, stop: .crossProcess) }
            owner = row.pid
            rows.append(row)
            guard row.parentWid != 0 else { return Resolution(rows: rows, stop: .root) }
            current = row.parentWid
        }
        return Resolution(rows: rows, stop: .depthLimit)
    }
}

/// The screen area a ScreenCaptureKit capture of a window covers. The capture draws the window's child
/// windows too (`SCStreamConfiguration.includeChildWindows` defaults to true), so a sheet hanging past the
/// window's edge makes the area larger than the window's own frame. Measured on macOS 27: a 389x188 TextEdit
/// window with a 390x218 Save sheet captured as 390x286, the exact union of the two frames. Asked for at the
/// window's own shape, the capture comes back with the picture shrunk to fit and empty pixels beside it.
enum CaptureArea {
    static func bounds(_ windowFrame: CGRect, _ wid: CGWindowID, _ pid: pid_t, _ surfaces: [WsRawWindow]) -> CGRect {
        let byWid = Dictionary(surfaces.map { ($0.wid, $0) }, uniquingKeysWith: { first, _ in first })
        return surfaces.reduce(windowFrame) { area, surface in
            isDrawnWith(surface, wid, pid, byWid) ? area.union(surface.bounds) : area
        }
    }

    /// A visible same-process descendant of `wid`. `wid` itself is never fetched, so the chain stops as
    /// `.missing` right where it reaches it.
    private static func isDrawnWith(_ surface: WsRawWindow, _ wid: CGWindowID, _ pid: pid_t, _ byWid: [CGWindowID: WsRawWindow]) -> Bool {
        guard surface.wid != wid, surface.pid == pid, WsWindowState.isVisible(surface), !surface.bounds.isEmpty else { return false }
        let chain = WindowParentChain.resolve(surface.wid) { $0 == wid ? nil : byWid[$0] }
        return chain.stop == .missing && chain.rows.last?.parentWid == wid
    }
}

/// Main-thread inventory of every WindowServer surface from the latest all-Space snapshot. Keeping this
/// separate from `Windows.byWindowId` is essential: a physical background-tab row is not yet a tracked
/// switch destination and must not prevent inactive-tab AX adoption from looking for it.
enum WindowSurfaceInventory {
    private(set) static var byWindowId = [CGWindowID: WsRawWindow]()
    private static var mutationSequence: UInt64 = 0
    private static var lastMutation = [CGWindowID: UInt64]()
    private static var lastProcessRemoval = [pid_t: UInt64]()
    private static var latestAppliedSnapshot: UInt64 = 0

    /// Whether a whole-machine sweep has ever landed here. Until it has, this holds only the handful of rows
    /// single-window discoveries happened to upsert, so it cannot answer "what else does this app have on
    /// screen?" — a question `Applications.discoverInactiveTabs` must not get a partial answer to (an empty
    /// `others` waves every candidate through). After the first `replace` it is a SUPERSET of the on-screen
    /// list: every app-level surface on every Space, not just the current one.
    private(set) static var hasFullSnapshot = false

    final class Acquisition {
        fileprivate let describing: Bool
        fileprivate init(describing: Bool) { self.describing = describing }
    }
    private static var pendingAcquisitions = [CGWindowID: Acquisition]()

    /// A first window arriving does not mean the other windows in the same inventory are ready.
    /// Keep the launch grace until the requested descriptions land or fail, not until the list is nonempty.
    static var isDiscoveryPending: Bool { !hasFullSnapshot || !pendingAcquisitions.isEmpty }

    // Only the latest complete inventory owns the launch gate. The scheduler may replace
    // an entire queued batch, including a window no longer eligible in the next inventory.
    static func beginAcquisitions(_ wids: [CGWindowID]) -> Acquisition {
        let batch = Acquisition(describing: false)
        pendingAcquisitions.removeAll(keepingCapacity: true)
        for wid in wids { pendingAcquisitions[wid] = batch }
        return batch
    }

    static func isCurrent(_ wid: CGWindowID, _ request: Acquisition) -> Bool {
        pendingAcquisitions[wid] === request
    }

    // A slow app may always be one inventory behind. Accept a useful answer while the
    // same window is still wanted, but never let an earlier miss spend a newer attempt.
    static func acceptsLookup(_ wid: CGWindowID, pid: pid_t, batch: Acquisition, found: Bool) -> Bool {
        guard byWindowId[wid]?.pid == pid, let current = pendingAcquisitions[wid] else { return false }
        return !current.describing && (current === batch || found)
    }

    // A description can also arrive from a window event while a batch is still looking up the ID.
    static func beginDescription(_ wid: CGWindowID) -> Acquisition? {
        guard pendingAcquisitions[wid] != nil else { return nil }
        let description = Acquisition(describing: true)
        pendingAcquisitions[wid] = description
        return description
    }

    static func finishAcquisition(_ wid: CGWindowID, _ request: Acquisition) {
        if isCurrent(wid, request) { cancelAcquisition(wid) }
    }

    static func cancelAcquisition(_ wid: CGWindowID) {
        pendingAcquisitions[wid] = nil
    }

    /// Stamp a full snapshot when it is issued, before its WindowServer call leaves main. A targeted upsert
    /// or removal that happens after this token must survive even when the older full answer lands later.
    static func beginSnapshot() -> UInt64 {
        mutationSequence += 1
        return mutationSequence
    }

    /// `issuedAt` defaults to a token taken right now, which is only right when the rows were fetched
    /// synchronously. The asynchronous caller must stamp its own with `beginSnapshot()` BEFORE its query
    /// leaves main, or a targeted mutation made while that query was in flight loses to the stale answer.
    static func replace(_ rows: [WsRawWindow], issuedAt: UInt64? = nil) {
        let issuedAt = issuedAt ?? beginSnapshot()
        guard issuedAt >= latestAppliedSnapshot else { return }
        latestAppliedSnapshot = issuedAt
        let answer = Dictionary(uniqueKeysWithValues: rows.map { ($0.wid, $0) })
        for (wid, row) in answer where (lastMutation[wid] ?? 0) <= issuedAt
            && (lastProcessRemoval[row.pid] ?? 0) <= issuedAt {
            if let previous = byWindowId[wid], previous.pid != row.pid { cancelAcquisition(wid) }
            byWindowId[wid] = row
            lastMutation[wid] = issuedAt
        }
        for wid in byWindowId.keys where answer[wid] == nil && (lastMutation[wid] ?? 0) <= issuedAt {
            byWindowId.removeValue(forKey: wid)
            lastMutation[wid] = issuedAt
        }
        for wid in pendingAcquisitions.keys where byWindowId[wid] == nil { cancelAcquisition(wid) }
        hasFullSnapshot = true
    }

    /// The visible surfaces of one process, for the callers that need to reason about an app's own window
    /// layout. Returns nil before the first full sweep rather than a misleadingly short list.
    static func visibleSurfaces(pid: pid_t) -> [WsRawWindow]? {
        guard hasFullSnapshot else { return nil }
        return byWindowId.values.filter { $0.pid == pid && WsWindowState.isVisible($0) }
    }

    static func upsert(_ rows: [WsRawWindow]) {
        mutationSequence += 1
        for row in rows {
            if let previous = byWindowId[row.wid], previous.pid != row.pid { cancelAcquisition(row.wid) }
            byWindowId[row.wid] = row
            lastMutation[row.wid] = mutationSequence
        }
    }

    static func remove(pid: pid_t) {
        mutationSequence += 1
        lastProcessRemoval[pid] = mutationSequence
        for wid in byWindowId.values.filter({ $0.pid == pid }).map({ $0.wid }) {
            byWindowId.removeValue(forKey: wid)
            cancelAcquisition(wid)
            lastMutation[wid] = mutationSequence
        }
    }

    static func remove(_ wid: CGWindowID) {
        mutationSequence += 1
        byWindowId.removeValue(forKey: wid)
        cancelAcquisition(wid)
        lastMutation[wid] = mutationSequence
    }

    static func raw(_ wid: CGWindowID) -> WsRawWindow? {
        byWindowId[wid]
    }

    /// Follow WindowServer parent links while they stay inside one process. Cycles and missing/cross-process
    /// parents stop at the last trustworthy surface instead of inventing a relationship.
    static func representativeWid(_ wid: CGWindowID) -> CGWindowID {
        guard let first = byWindowId[wid] else { return wid }
        var current = first
        var visited = Set([wid])
        while current.parentWid != 0,
              !visited.contains(current.parentWid),
              let parent = byWindowId[current.parentWid], parent.pid == first.pid {
            visited.insert(parent.wid)
            current = parent
        }
        return current.wid
    }
}
