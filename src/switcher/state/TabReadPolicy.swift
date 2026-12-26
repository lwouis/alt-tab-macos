import Cocoa

enum AppTabCapability: Equatable {
    case unknown, seenTabGroup, neverSeenTabGroup

    mutating func record(_ observation: TabGroupObservation) -> Bool {
        switch observation {
        case .unknown: return false
        case .standalone:
            if self == .unknown { self = .neverSeenTabGroup }
        case .group: self = .seenTabGroup
        }
        return true
    }
}

struct TabRead: Equatable {
    let generation: UInt64
    let windowSetVersion: UInt64
}

struct TabReadCandidate {
    let wid: CGWindowID
    fileprivate let priority: Priority

    fileprivate enum Priority {
        case mandatory
        case periodic(generation: UInt64, hasTabs: Bool)
    }

    init(wid: CGWindowID, capability: AppTabCapability, version: UInt64, last: TabRead?) {
        self.wid = wid
        if let last, last.windowSetVersion == version, capability != .unknown {
            priority = .periodic(generation: last.generation, hasTabs: capability == .seenTabGroup)
        } else {
            priority = .mandatory
        }
    }
}

// AX charges one round trip per inspected child, including every child of a window with no tabs.
enum TabReadPolicy {
    static let backstopReadsPerPass = 5

    private struct Periodic: Comparable {
        let wid: CGWindowID
        let generation: UInt64
        let hasTabs: Bool

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.generation != rhs.generation { return lhs.generation < rhs.generation }
            if lhs.hasTabs != rhs.hasTabs { return lhs.hasTabs }
            return lhs.wid < rhs.wid
        }
    }

    static func windowsToRead(_ candidates: some Sequence<TabReadCandidate>) -> Set<CGWindowID> {
        var read = Set<CGWindowID>()
        var oldest = [Periodic]()
        oldest.reserveCapacity(backstopReadsPerPass)
        for candidate in candidates {
            switch candidate.priority {
            case .mandatory: read.insert(candidate.wid)
            case let .periodic(generation, hasTabs):
                let entry = Periodic(wid: candidate.wid, generation: generation, hasTabs: hasTabs)
                if oldest.count == backstopReadsPerPass {
                    guard entry < oldest[backstopReadsPerPass - 1] else { continue }
                    oldest.removeLast()
                }
                let index = oldest.firstIndex { entry < $0 } ?? oldest.endIndex
                oldest.insert(entry, at: index)
            }
        }
        for entry in oldest { read.insert(entry.wid) }
        return read
    }
}

enum AxChildrenTraversal {
    enum Result: Equatable {
        case complete
        case stopped
        case unknown
    }

    static func walk<Element>(pageSize: Int, mayRead: () -> Bool, count: () -> Int?,
                              page: (Int, Int) -> [Element]?, visit: (Element) -> Bool?) -> Result {
        guard pageSize > 0, mayRead(), let total = count(), total >= 0 else { return .unknown }
        var offset = 0
        while offset < total {
            let amount = min(pageSize, total - offset)
            guard mayRead(), let elements = page(offset, amount), elements.count == amount else { return .unknown }
            for element in elements {
                guard mayRead(), let stop = visit(element) else { return .unknown }
                if stop { return .stopped }
            }
            offset += amount
        }
        // A shrinking or growing tree between page IPCs is not a complete observation.
        if total > pageSize {
            guard mayRead(), count() == total else { return .unknown }
        }
        return .complete
    }
}
