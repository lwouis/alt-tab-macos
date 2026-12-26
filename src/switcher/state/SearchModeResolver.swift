import Foundation

enum SearchMode {
    case off
    case editing
}

enum MenuShortcutScope: Equatable {
    case application
    case switcher(SearchMode)

    var allowsCommands: Bool { self == .application }
    var allowsEditing: Bool { self != .switcher(.off) }

    func changingSearch(to mode: SearchMode) -> Self {
        self == .application ? .application : .switcher(mode)
    }
}

enum Direction: Equatable {
    case left, right, up, down, leading, trailing
}

enum SearchToggleRoute: Equatable { case enterEditing, disable }
enum SearchModeDecision: Equatable { case enterEditing, placeCaretOnly, proGateBlocked }
enum SearchKeyResult { case handled, passToField, passToShortcuts }

enum SearchEscapeDecision: Equatable { case exitSearch, closeSwitcher }

enum SearchKeyDecision: Equatable {
    case cycleSelection(Direction)
    case handled
    case passToShortcuts
    case passToField
}

struct SearchModeResolver {
    private let startedInSearch: Bool
    private var editor: SearchQuery?
    private(set) var selection = SearchSelection.preserve

    init(startInSearch: Bool = false) {
        startedInSearch = startInSearch
        editor = startInSearch ? .empty : nil
    }

    var query: SearchQuery { editor ?? .empty }
    var mode: SearchMode { editor == nil ? .off : .editing }
    var toggle: SearchToggleRoute { editor == nil ? .enterEditing : .disable }
    var escape: SearchEscapeDecision {
        editor != nil && !startedInSearch ? .exitSearch : .closeSwitcher
    }

    mutating func enableEditing(canSearch: Bool) -> SearchModeDecision {
        guard canSearch else { return .proGateBlocked }
        guard editor == nil else { return .placeCaretOnly }
        editor = .empty
        return .enterEditing
    }

    mutating func disable() -> Bool {
        guard let editor else { return false }
        if !editor.isEmpty { selection = .restoreDefault }
        self.editor = nil
        return true
    }

    mutating func update(_ raw: String) -> Bool {
        guard let current = editor, current.raw != raw else { return false }
        let next = raw.isEmpty ? SearchQuery.empty : SearchQuery(raw)
        editor = next
        if !current.equivalent(to: next) {
            selection = next.isEmpty ? .restoreDefault : .selectBestMatch
        }
        return true
    }

    mutating func selectionReconciled() { selection = .preserve }

    static func routeKey(hasMarkedText: Bool = false,
                         isMenuOpen: Bool = false,
                         arrow: Direction? = nil,
                         isTab: Bool = false,
                         matchesShortcut: @autoclosure () -> Bool = false) -> SearchKeyDecision {
        if hasMarkedText || isMenuOpen { return .passToField }
        if let arrow { return .cycleSelection(arrow) }
        if isTab { return .handled }
        if matchesShortcut() { return .passToShortcuts }
        return .passToField
    }

    static func isFieldEditable(_ mode: SearchMode) -> Bool {
        mode == .editing
    }

    static func editingShortcutMatch(eventModifiers: UInt32,
                                     shortcutModifiers: UInt32,
                                     holdModifiers: UInt32,
                                     isPrintable: Bool,
                                     shortcutHasCommandModifier: Bool) -> Bool {
        let matchesBare = eventModifiers == shortcutModifiers
        let matchesWithHold = eventModifiers == (shortcutModifiers | holdModifiers)
        let bareWouldStealTypedText = isPrintable && !shortcutHasCommandModifier && holdModifiers != 0
        return (bareWouldStealTypedText ? false : matchesBare) || matchesWithHold
    }
}
