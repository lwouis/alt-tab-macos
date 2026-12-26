import Foundation

enum SearchCaretIntent: Equatable {
    case leaveSelectionAlone
    case takeCaretAndCollapseToEnd
}

enum SearchFieldEditing {
    static func caretIntent(mode: SearchMode, fieldOwnsCaret: Bool) -> SearchCaretIntent {
        guard mode == .editing, !fieldOwnsCaret else { return .leaveSelectionAlone }
        return .takeCaretAndCollapseToEnd
    }

    static func endOfText(length: Int) -> NSRange {
        NSRange(location: length, length: 0)
    }
}
