import Foundation

struct SearchRank: Comparable {
    let relevance: Double
    let lastFocusOrder: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.relevance != rhs.relevance { return lhs.relevance > rhs.relevance }
        return lhs.lastFocusOrder < rhs.lastFocusOrder
    }
}

struct OrderWindow: Equatable {
    enum Space: Comparable {
        case all, indexed(Int), unknown

        init(onAllSpaces: Bool, first: Int?) {
            self = onAllSpaces ? .all : first.map(Self.indexed) ?? .unknown
        }
    }

    let isWindowlessApp: Bool
    let isHidden: Bool
    let isMinimized: Bool
    let space: Space
    let lastFocusOrder: Int
    let creationOrder: Int
    let appName: String
    let title: String
}

struct ApplicationRepresentativeResolver {
    private enum Priority: Comparable {
        case current, stable, attended, main, other, windowless
    }

    private struct Candidate {
        let index: Int
        let key: TrackedWindow.Key
        let priority: Priority
        let focus: Int
        let creation: Int

        func precedes(_ other: Self) -> Bool {
            if priority != other.priority { return priority < other.priority }
            if focus != other.focus { return focus < other.focus }
            if creation != other.creation { return creation > other.creation }
            return key.id < other.key.id
        }
    }

    let process: ProcessGeneration
    private let current: UInt32?
    private let stable: UInt32?
    private let attended: UInt32?
    private var winner: Candidate?
    var representative: UInt32? { winner?.key.wid }

    init(process: ProcessGeneration, current: CurrentUserContext, stable: UInt32?, attended: WindowIdentity?) {
        self.process = process
        if case .window(let active) = current, active.process == process {
            self.current = active.wid
        } else {
            self.current = nil
        }
        self.stable = stable
        self.attended = attended?.process == process ? attended?.wid : nil
    }

    private func priority(of key: TrackedWindow.Key, main: Bool) -> Priority {
        guard let wid = key.wid else { return .windowless }
        if wid == current { return .current }
        if wid == stable { return .stable }
        if wid == attended { return .attended }
        return main ? .main : .other
    }

    mutating func indexToHide(considering index: Int, key: TrackedWindow.Key, main: Bool,
                              focus: Int, creation: Int) -> Int? {
        let candidate = Candidate(index: index, key: key, priority: priority(of: key, main: main),
                                  focus: focus, creation: creation)
        if let winner, !candidate.precedes(winner) { return index }
        let previous = winner?.index
        winner = candidate
        return previous
    }
}

enum WindowOrderResolver {
    static func sorted<Element, Key>(_ elements: [Element], by key: (Element) -> Key,
                                     precedes: (Key, Key) -> Bool) -> [Element] {
        guard elements.count > 1 else { return elements }
        let keys = elements.map(key)
        guard keys.indices.dropFirst().contains(where: { precedes(keys[$0], keys[$0 - 1]) }) else { return elements }
        let order = keys.indices.sorted { precedes(keys[$0], keys[$1]) }
        return order.map { elements[$0] }
    }

    static func isOrderedBefore(_ a: OrderWindow, _ b: OrderWindow,
                                windowlessAtEnd: Bool = false,
                                hiddenAtEnd: Bool = false,
                                minimizedAtEnd: Bool = false,
                                sortType: WindowOrderPreference = .recentlyFocused) -> Bool {
        if windowlessAtEnd && a.isWindowlessApp != b.isWindowlessApp { return b.isWindowlessApp }
        if hiddenAtEnd && a.isHidden != b.isHidden { return b.isHidden }
        if minimizedAtEnd && a.isMinimized != b.isMinimized { return b.isMinimized }
        switch sortType {
        case .recentlyFocused: return a.lastFocusOrder < b.lastFocusOrder
        case .recentlyCreated: return b.creationOrder < a.creationOrder
        case .space, .alphabetical:
            if sortType == .space, a.space != b.space { return a.space < b.space }
            let app = a.appName.localizedStandardCompare(b.appName)
            if app != .orderedSame { return app == .orderedAscending }
            let title = a.title.localizedStandardCompare(b.title)
            if title != .orderedSame { return title == .orderedAscending }
            return a.lastFocusOrder < b.lastFocusOrder
        }
    }
}

enum WindowRemoval {
    static func detach<Item: AnyObject>(_ requested: [Item], from items: inout [Item],
                                         rank: (Item) -> Int, assign: (Item, Int) -> Void) -> [Item] {
        guard !requested.isEmpty else { return [] }
        let targets = Set(requested.map(ObjectIdentifier.init))
        let count = items.count
        var removed = [Item]()
        items.removeAll {
            guard targets.contains(ObjectIdentifier($0)) else { return false }
            removed.append($0)
            return true
        }
        guard !removed.isEmpty else { return [] }
        var indices = [Int?](repeating: nil, count: count)
        for i in items.indices {
            let position = rank(items[i])
            guard indices.indices.contains(position), indices[position] == nil else {
                for (rank, item) in items.sorted(by: { rank($0) < rank($1) }).enumerated() { assign(item, rank) }
                return removed
            }
            indices[position] = i
        }
        var next = 0
        for case let index? in indices {
            if rank(items[index]) != next { assign(items[index], next) }
            next += 1
        }
        return removed
    }
}
