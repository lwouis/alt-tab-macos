import Foundation

struct SelectionWindow: Equatable {
    let id: String
    let visible: Bool
    let lastFocusOrder: Int
    let isMinimized: Bool
    let isWindowlessApp: Bool
    var appearedAfterSummon = false
}

enum SearchSelection: Equatable { case preserve, restoreDefault, selectBestMatch }

struct SelectionAnchor: Equatable {
    let index: Int
    let id: String
}

enum SelectionRequest: Equatable {
    case automatic
    case restoreDefault
    case bestMatch
    case follow(SelectionAnchor, after: SelectionRemovalFallback?)

    init(search: SearchSelection, choice: SelectionAnchor?, after fallback: SelectionRemovalFallback? = nil) {
        switch search {
        case .restoreDefault: self = .restoreDefault
        case .selectBestMatch: self = .bestMatch
        case .preserve:
            if let choice { self = .follow(choice, after: fallback?.target == choice.id ? fallback : nil) }
            else { self = .automatic }
        }
    }
}

enum SelectionReturnTarget: Equatable {
    case rapid(String)
    case awaitingConfirmation(String)
}

struct SelectionRemovalFallback: Equatable {
    fileprivate let target: String
    fileprivate let priority: [String: Int]
}

struct FrontmostAppWindow: Equatable {
    let visible: Bool
    let isWindowlessApp: Bool
    let isPhantom: Bool
    let isMinimized: Bool
}

enum SelectionDecision: Equatable {
    case clearTargetAndHover

    case resetThenSelect(Int)

    case resetWithoutSelection

    case selectAt(Int)
}

enum SelectionResolver {
    // An action can arrive between a catalogue change and its repaint. Only the displayed identity may receive it.
    static func selectedWindow<Element>(in windows: [Element], at index: Int, target: String?,
                                        id: (Element) -> String) -> Element? {
        if windows.indices.contains(index), target == nil || id(windows[index]) == target {
            return windows[index]
        }
        guard let target else { return nil }
        return windows.first { id($0) == target }
    }

    static func decide<Element>(_ request: SelectionRequest, in windows: [Element],
                                id: (Element) -> String, visible: (Element) -> Bool,
                                initial: () -> Int?) -> SelectionDecision {
        switch request {
        case .restoreDefault, .automatic:
            if let index = initial() { return .resetThenSelect(index) }
            if request == .restoreDefault || windows.contains(where: visible) { return .resetWithoutSelection }
            return .clearTargetAndHover
        case .bestMatch:
            guard let first = windows.firstIndex(where: visible) else { return .clearTargetAndHover }
            return .selectAt(first)
        case .follow(let target, let fallback):
            if windows.indices.contains(target.index), id(windows[target.index]) == target.id,
               visible(windows[target.index]) { return .selectAt(target.index) }
            var last: Int?
            var preceding: Int?
            var heir: (index: Int, priority: Int)?
            for index in windows.indices where visible(windows[index]) {
                let name = id(windows[index])
                if name == target.id { return .selectAt(index) }
                if let priority = fallback?.priority[name], priority < (heir?.priority ?? .max) {
                    heir = (index, priority)
                }
                if index <= target.index { preceding = index }
                last = index
            }
            guard let index = heir?.index ?? preceding ?? last else { return .clearTargetAndHover }
            return .selectAt(index)
        }
    }

    static func initialPickIndex<Rows: RandomAccessCollection<SelectionWindow>>(
        _ list: Rows, useLastFocusedRule: Bool, visibleCountAtSummon: Int,
        currentWindowIsDrawn: @autoclosure () -> Bool, returnTarget: @autoclosure () -> SelectionReturnTarget?,
        targetDuringTabSwitch: (_ front: Int, _ outgoing: Int) -> String? = { _, _ in nil }
    ) -> Int? where Rows.Index == Int {
        guard let first = list.first else { return nil }
        if useLastFocusedRule, let index = getLastFocusedOrderWindowIndex(list) { return index }
        if first.isMinimized, list.count >= 2, list[list.startIndex + 1].isMinimized {
            return first.visible ? list.startIndex : nil
        }
        switch returnTarget() {
        case .rapid(let id):
            if let index = findTarget(list, id) { return index }
        case .awaitingConfirmation(let id):
            if let index = list.firstIndex(where: { $0.visible }), list[index].id == id { return index }
        case nil: break
        }
        let skipCurrent = currentWindowIsDrawn()
        var arrivals: Int? = visibleCountAtSummon < list.count ? nil : 0
        var front: Int?
        for index in list.indices {
            let item = list[index]
            guard item.visible else { continue }
            if item.appearedAfterSummon {
                // A new Finder tab can replace the selected tab without adding a tile.
                let extra = arrivals ?? max(0, list.count(where: { $0.visible }) - max(visibleCountAtSummon, 0))
                arrivals = max(0, extra - 1)
                if extra > 0 { continue }
            }
            if !skipCurrent { return index }
            if let front {
                // Both tabs can briefly occupy the first two places. Keep the displayed
                // choice only while the extra tile is present, without committing it.
                if visibleCountAtSummon < list.count, let id = targetDuringTabSwitch(front, index),
                   let prior = findTarget(list, id), prior > index, !list[prior].appearedAfterSummon,
                   list.count(where: { $0.visible }) > visibleCountAtSummon {
                    return prior
                }
                return index
            }
            front = index
        }
        if let front { return front }
        return skipCurrent ? secondVisibleIndex(list) : list.firstIndex(where: { $0.visible })
    }

    static func secondVisibleIndex<Rows: RandomAccessCollection<SelectionWindow>>(_ list: Rows) -> Int? where Rows.Index == Int {
        var first: Int?
        for index in list.indices where list[index].visible {
            if first != nil { return index }
            first = index
        }
        return first
    }

    static func getLastFocusedOrderWindowIndex<Rows: RandomAccessCollection<SelectionWindow>>(_ list: Rows) -> Int? where Rows.Index == Int {
        var bestIndex: Int?
        var bestOrder = Int.max
        for index in list.indices {
            let window = list[index]
            if !window.isWindowlessApp && window.visible && window.lastFocusOrder < bestOrder {
                bestOrder = window.lastFocusOrder
                bestIndex = index
            }
        }
        return bestIndex
    }

    static func currentWindowIsDrawn(_ frontmostAppWindows: some Sequence<FrontmostAppWindow>) -> Bool {
        var found = false
        for window in frontmostAppWindows where !window.isWindowlessApp && !window.isPhantom && !window.isMinimized {
            if window.visible { return true }
            found = true
        }
        return !found
    }

    static func currentWindowIsDrawn(_ context: CurrentUserContext,
                                     exact: (WindowIdentity) -> Bool?, application: (ProcessGeneration) -> Bool) -> Bool {
        switch context {
        case .window(let window): return exact(window) ?? application(window.process)
        case .application(let process): return application(process)
        case .unknown: return true
        }
    }

    static func removalFallback(_ list: [SelectionWindow], target: String, tabSiblings: [String]) -> SelectionRemovalFallback? {
        guard let index = list.firstIndex(where: { $0.id == target }) else { return nil }
        var priority = [String: Int](minimumCapacity: list.count)
        if !tabSiblings.isEmpty {
            let hidden = Set(list.lazy.filter { !$0.visible }.map(\.id))
            for id in tabSiblings where hidden.contains(id) && id != target {
                priority[id] = priority.count
            }
        }
        for item in list[(index + 1)...] where item.visible { priority[item.id] = priority.count }
        for item in list[..<index].reversed() where item.visible { priority[item.id] = priority.count }
        return SelectionRemovalFallback(target: target, priority: priority)
    }

    static func findTarget<Rows: RandomAccessCollection<SelectionWindow>>(_ list: Rows, _ targetId: String?) -> Int? where Rows.Index == Int {
        guard let targetId else { return nil }
        return list.firstIndex { $0.id == targetId && $0.visible }
    }

    static func reanchorHover<Rows: RandomAccessCollection<String>>(target: String?, hint: Int? = nil, in ids: Rows) -> Int? where Rows.Index == Int {
        guard let target else { return nil }
        if let hint, ids.indices.contains(hint), ids[hint] == target { return hint }
        return ids.firstIndex(of: target)
    }

}
