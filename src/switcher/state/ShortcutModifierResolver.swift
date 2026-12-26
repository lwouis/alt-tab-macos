import Foundation

enum ShortcutRole: Equatable {
    case hold(ShortcutSlot)
    case trigger(ShortcutSlot)
    case local

    init(_ id: String) {
        guard let slot = ShortcutSlot.bindings[id] else { self = .local; return }
        self = id == slot.key(.holdShortcut) ? .hold(slot) : .trigger(slot)
    }
}

enum ShortcutModifierResolver {
    static func matches(eventModifiers: UInt32,
                        shortcutModifiers: UInt32,
                        holdModifiers: UInt32,
                        role: ShortcutRole,
                        sessionActive: Bool,
                        isModifierOnly: Bool,
                        isSearchEditing: Bool,
                        shortcutHasCommandModifier: Bool) -> Bool {
        if case .hold = role {
            return eventModifiers == (eventModifiers | shortcutModifiers)
        }
        if sessionActive, case .trigger = role {
            let baseModifiers = shortcutModifiers & ~holdModifiers
            if eventModifiers == baseModifiers { return true }
        }
        // A bare modifier arrives as flagsChanged and bypasses keyDown. Shift alone must still capitalize typed text.
        if isModifierOnly && isSearchEditing {
            return SearchModeResolver.editingShortcutMatch(
                eventModifiers: eventModifiers,
                shortcutModifiers: shortcutModifiers,
                holdModifiers: holdModifiers,
                isPrintable: true,
                shortcutHasCommandModifier: shortcutHasCommandModifier)
        }
        return eventModifiers == shortcutModifiers || eventModifiers == (shortcutModifiers | holdModifiers)
    }
}
