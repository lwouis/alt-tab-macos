import Foundation

struct ProcessGeneration: Hashable, Comparable {
    let pid: Int32
    let generation: UInt64

    private static var serial: UInt64 = 0

    static func issue(for pid: pid_t) -> Self {
        precondition(pid > 0)
        serial += 1
        return Self(pid: pid, generation: serial)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid ? lhs.generation < rhs.generation : lhs.pid < rhs.pid
    }
}

protocol IdentifiedProcess {
    var process: ProcessGeneration { get }
}

struct ProcessDirectory<App: IdentifiedProcess> {
    private(set) var ordered = [App]()
    private var byPid = [pid_t: App]()

    subscript(pid: pid_t) -> App? { byPid[pid] }

    func contains(_ process: ProcessGeneration) -> Bool { byPid[process.pid]?.process == process }

    @discardableResult
    mutating func insert(_ app: App) -> Bool {
        guard byPid[app.process.pid] == nil else { return false }
        byPid[app.process.pid] = app
        ordered.append(app)
        return true
    }

    @discardableResult
    mutating func remove(_ process: ProcessGeneration) -> Bool {
        guard contains(process) else { return false }
        byPid[process.pid] = nil
        ordered.removeAll { $0.process == process }
        return true
    }
}

enum WindowNumber {
    static func isValid(_ id: UInt32) -> Bool { id != 0 && id != .max }
}

struct SessionTapTarget {
    let pid: pid_t
    let wid: UInt32

    init?(pid: Int64, wid: Int64) {
        guard let pid = pid_t(exactly: pid), pid > 0,
              let wid = UInt32(exactly: wid), WindowNumber.isValid(wid) else { return nil }
        self.pid = pid
        self.wid = wid
    }
}

struct WindowIdentity: Hashable, Comparable {
    let process: ProcessGeneration
    let wid: UInt32

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.process == rhs.process ? lhs.wid < rhs.wid : lhs.process < rhs.process
    }
}

struct IngressSequence: RawRepresentable, Hashable, Comparable {
    let rawValue: UInt64
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct MonotonicTimestamp: RawRepresentable, Hashable, Comparable {
    let rawValue: UInt64
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct SpaceQueryOrder {
    final class Request {}
    private var pending: Request?
    private var changed = Set<UInt32>()

    mutating func begin() -> Request {
        let request = Request()
        pending = request
        changed.removeAll(keepingCapacity: true)
        return request
    }

    mutating func invalidate(_ wid: UInt32) {
        if pending != nil { changed.insert(wid) }
    }

    mutating func finish(_ request: Request) -> Set<UInt32>? {
        guard pending === request else { return nil }
        pending = nil
        return changed
    }
}

enum TrackingProvider: Hashable {
    case windowServer
    case workspace
    case accessibility
    case annotatedSession
}

enum AttentionWriteSource: Equatable {
    case attentionReducer
    case structuralRepair
}

struct SpaceTopology: Equatable {
    struct Display: Equatable {
        let identifier: String
        let spaces: [UInt64]
        let current: UInt64
    }

    let displays: [Display]
    let all: [UInt64]
    let index: [UInt64: Int]

    init?(displays raw: [[String: Any]], main: String?) {
        guard !raw.isEmpty else { return nil }
        var displays = [Display]()
        var all = [UInt64]()
        var index = [UInt64: Int]()
        for row in raw {
            guard let identifier = row["Display Identifier"] as? String, !identifier.isEmpty,
                  let items = row["Spaces"] as? [[String: Any]], !items.isEmpty,
                  let current = (row["Current Space"] as? [String: Any])?["id64"] as? UInt64,
                  current != 0, current != .max else { return nil }
            let display = identifier == "Main" ? (main ?? identifier) : identifier
            var spaces = [UInt64]()
            for item in items {
                guard let id = item["id64"] as? UInt64, id != 0, id != .max else { return nil }
                if !spaces.contains(id) { spaces.append(id) }
                if index[id] == nil {
                    all.append(id)
                    index[id] = all.count
                }
            }
            displays.append(Display(identifier: display, spaces: spaces, current: current))
        }
        self.displays = displays
        self.all = all
        self.index = index
    }
}
