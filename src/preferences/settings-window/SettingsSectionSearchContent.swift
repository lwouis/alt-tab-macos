import Cocoa

enum SettingsPane: String, CaseIterable {
    case appearance, controls, general, exceptions
}

enum SettingsPage: Equatable {
    case section(SettingsPane)
    case upgrade
    case noResults

    func selectedRow(in panes: [SettingsPane]) -> Int? {
        guard !panes.isEmpty else { return nil }
        if case .section(let pane) = self, let index = panes.firstIndex(of: pane) { return index }
        return 0
    }
}

final class SettingsSectionSearchContent {
    private let baseStringCount: Int
    private let baseTargetCount: Int
    private(set) var searchableStrings: [String]
    private(set) var highlightTargets: [SettingsSearchHighlightTarget]

    init(strings: [String] = [], targets: [SettingsSearchHighlightTarget] = []) {
        baseStringCount = strings.count
        baseTargetCount = targets.count
        searchableStrings = strings
        highlightTargets = targets
    }

    func setDynamic(strings: [String], targets: [SettingsSearchHighlightTarget]) {
        for target in highlightTargets.dropFirst(baseTargetCount) { target.clear() }
        searchableStrings.replaceSubrange(baseStringCount..., with: strings)
        highlightTargets.replaceSubrange(baseTargetCount..., with: targets)
    }

    func matches(_ query: SettingsSearch.Query) -> Bool {
        query.isEmpty || searchableStrings.contains { !query.ranges(in: $0).isEmpty } || highlightTargets.contains { $0.hasMatch(query) }
    }

    @discardableResult
    func highlightMatches(_ query: SettingsSearch.Query) -> Bool {
        guard !query.isEmpty else { clearHighlights(); return true }
        var matched = false
        for target in highlightTargets {
            if target.updateHighlight(query) { matched = true }
        }
        return matched || searchableStrings.contains { !query.ranges(in: $0).isEmpty }
    }

    func clearHighlights() {
        highlightTargets.forEach { $0.clear() }
    }
}
