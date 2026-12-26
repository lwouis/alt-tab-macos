import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder

enum NavigationKeys: String, CaseIterable {
    case arrows = "arrowKeysEnabled"
    case vim = "vimKeysEnabled"

    private static let arrowsById = ["←", "→", "↑", "↓"].map { ($0, $0) }
    private static let vimById = [("vimCycleLeft", "h"), ("vimCycleRight", "l"), ("vimCycleUp", "k"), ("vimCycleDown", "j")]

    var keys: [(id: String, symbol: String)] {
        self == .arrows ? Self.arrowsById : Self.vimById
    }

    var bindings: [(id: String, shortcut: Shortcut)] {
        keys.compactMap { id, symbol in Shortcut(keyEquivalent: symbol).map { (id, $0) } }
    }

    static func group(for id: String) -> NavigationKeys? {
        allCases.first { $0.keys.contains { $0.id == id } }
    }
}

enum CustomRecorderControlTestable {
    static func isWellFormedCandidateId(_ id: String) -> Bool {
        if let slot = ShortcutSlot.bindings[id] { return slot.rawValue < Preferences.shortcutCount }
        return Preferences.staticShortcutKeys.contains(id) || NavigationKeys.group(for: id) != nil
    }

    static func isShortcutAcceptable(_ candidateId: String, _ candidateShortcut: Shortcut) -> ShortcutAcceptance {
        guard isWellFormedCandidateId(candidateId) else { return .invalidBinding }
        let role = ShortcutRole(candidateId)
        if case .hold = role, candidateShortcut.keyCode != .none { return .modifiersOnlyButContainsKeycode }
        if let currentShortcutWithSameId = ControlsTab.shortcuts[candidateId]?.shortcut,
           candidateShortcut.carbonKeyCode == currentShortcutWithSameId.carbonKeyCode && candidateShortcut.carbonModifierFlags == currentShortcutWithSameId.carbonModifierFlags {
            return .accepted
        }
        let newCombos = newCombinationsFromCandidate(candidateId, candidateShortcut)
        let current = combinations { _ in false }
        let oldCombos = current.filter { !$0.isReplaced(by: role) }
        var conflicts = conflictingShortcuts(newCombos, oldCombos, current)
        var blocked = Set<String>()
        if let slot = ShortcutSlot.bindings[candidateId] {
            let trigger = slot.key(.nextWindowShortcut)
            for pair in triggerPairs(oldCombos + newCombos).subtracting(triggerPairs(current)) {
                if pair.contains(trigger) {
                    conflicts.formUnion(pair.subtracting([trigger]))
                } else {
                    blocked.formUnion(pair)
                }
            }
        }
        if case .hold = role {
            let previous = ControlsTab.shortcuts[candidateId].map { newCombinationsFromCandidate(candidateId, $0.shortcut) } ?? []
            conflicts.formUnion(triggerConflicts(newCombos).subtracting(triggerConflicts(previous)))
            let added = localPairs(newCombos).subtracting(localPairs(previous))
            blocked.formUnion(added.flatMap { $0 })
        }
        let reserved = reservedActions(newCombos)
        if !blocked.isEmpty || reserved.contains(candidateId) || reserved.count > 1 || (!reserved.isEmpty && !conflicts.isEmpty) {
            return .blocked(conflicts: conflicts.union(blocked).sorted(), reserved: reserved)
        }
        if let action = reserved.first { return .reservedByMacos(shortcutUsingEscape: action) }
        if !conflicts.isEmpty { return .conflicts(conflicts.sorted()) }
        return .accepted
    }

    static func navigationConflicts(_ group: NavigationKeys) -> [String] {
        let keys = group.bindings
        let candidates = ControlsTab.shortcuts.values.filter { action in
            keys.contains { id, key in id != action.id && key.keyCode == action.shortcut.keyCode }
        }
        guard !candidates.isEmpty else { return [] }
        let ids = Set(candidates.map(\.id))
        let existing = combinations { !ids.contains($0) }
        let navigation = keys.flatMap { newCombinationsFromCandidate($0.id, $0.shortcut) }
        return conflictingShortcuts(navigation, existing, []).sorted()
    }

    private struct Combination {
        let id: String
        let chord: Shortcut
        let slot: ShortcutSlot
        let localHold: ShortcutSlot?
        let heldModifiers: NSEvent.ModifierFlags

        init(_ id: String, _ key: Shortcut, under slot: ShortcutSlot, _ hold: Shortcut, removing oldHold: NSEvent.ModifierFlags = []) {
            self.id = id
            self.slot = slot
            localHold = id == slot.key(.nextWindowShortcut) ? nil : slot
            heldModifiers = hold.modifierFlags
            chord = Shortcut(code: key.keyCode, modifierFlags: [heldModifiers, key.modifierFlags.subtracting(oldHold)], characters: nil, charactersIgnoringModifiers: nil)
        }

        func isReplaced(by role: ShortcutRole) -> Bool {
            switch role {
            case .hold(let edited): slot == edited
            case .trigger(let edited): slot == edited && localHold == nil
            case .local: false
            }
        }

        func collides(with other: Combination) -> Bool {
            if let localHold, let otherHold = other.localHold, localHold != otherHold { return false }
            guard chord.keyCode == other.chord.keyCode else { return false }
            if chord.keyCode != .none, (localHold == nil) != (other.localHold == nil) {
                let (trigger, action) = localHold == nil ? (self, other) : (other, self)
                return trigger.chord.modifierFlags.union(action.heldModifiers) == action.chord.modifierFlags
            }
            return CustomRecorderControlTestable.chordsCollide(chord, other.chord)
        }
    }

    private static func newCombinationsFromCandidate(_ candidateId: String, _ candidateShortcut: Shortcut) -> [Combination] {
        let role = ShortcutRole(candidateId)
        return ControlsTab.shortcuts.values.compactMap { existing in
            let key = existing.shortcut
            guard existing.id != candidateId, key.keyCode != .none || !key.modifierFlags.isEmpty else { return nil }
            switch (role, existing.role) {
            case (.hold(let slot), .trigger(let trigger)) where slot == trigger:
                // A saved trigger already includes its hold. Local actions are stored raw.
                let oldHold = ControlsTab.shortcuts[candidateId]?.shortcut.modifierFlags ?? []
                return Combination(existing.id, key, under: slot, candidateShortcut, removing: oldHold)
            case (.hold(let slot), .local):
                return Combination(existing.id, key, under: slot, candidateShortcut)
            case (.trigger(let slot), .hold(let hold)) where slot == hold:
                return Combination(candidateId, candidateShortcut, under: slot, key)
            case (.local, .hold(let slot)):
                return Combination(candidateId, candidateShortcut, under: slot, key)
            default: return nil
            }
        }
    }

    private static func combinations(_ excludeAction: (String) -> Bool) -> [Combination] {
        var holds = [(ShortcutSlot, Shortcut)]()
        var actions = [ATShortcut]()
        for action in ControlsTab.shortcuts.values {
            let key = action.shortcut
            guard key.keyCode != .none || !key.modifierFlags.isEmpty else { continue }
            if case .hold(let slot) = action.role {
                holds.append((slot, key))
            } else if !excludeAction(action.id) {
                actions.append(action)
            }
        }
        var result = [Combination]()
        for (slot, hold) in holds {
            for action in actions {
                if case .trigger(let bound) = action.role, bound != slot { continue }
                result.append(Combination(action.id, action.shortcut, under: slot, hold))
            }
        }
        return result
    }

    private static func reservedActions(_ combos: [Combination]) -> [String] {
        let reserved = ReservedMacosShortcut.allCases.map { $0.basicShortcut }
        return Set(combos.compactMap { combo in
            reserved.contains { chordsCollide(combo.chord, $0) } ? combo.id : nil
        }).sorted()
    }

    private static func triggerPairs(_ combos: [Combination]) -> Set<Set<String>> {
        let triggers = combos.filter { $0.localHold == nil && $0.chord.keyCode != .none }
        var pairs = Set<Set<String>>()
        for (index, first) in triggers.enumerated() {
            for second in triggers.dropFirst(index + 1) where first.chord.keyCode == second.chord.keyCode {
                let a = first.chord.modifierFlags
                let b = second.chord.modifierFlags
                if triggers.contains(where: {
                    let combined = a.union($0.heldModifiers)
                    return combined != a && combined != b && combined == b.union($0.heldModifiers)
                }) {
                    pairs.insert([first.id, second.id])
                }
            }
        }
        return pairs
    }

    private static func localPairs(_ combos: [Combination]) -> Set<Set<String>> {
        let locals = combos.filter { $0.localHold != nil }
        var pairs = Set<Set<String>>()
        for (index, first) in locals.enumerated() {
            for second in locals.dropFirst(index + 1) where first.collides(with: second) {
                pairs.insert([first.id, second.id])
            }
        }
        return pairs
    }

    private static func triggerConflicts(_ combos: [Combination]) -> Set<String> {
        guard let trigger = combos.first(where: { $0.localHold == nil }) else { return [] }
        return Set(combos.compactMap { combo in
            combo.id != trigger.id && combo.collides(with: trigger) ? combo.id : nil
        })
    }

    private static func conflictingShortcuts(_ newCombos: [Combination], _ oldCombos: [Combination], _ currentCombos: [Combination]) -> Set<String> {
        var conflicts = Set<String>()
        for newCombo in newCombos {
            for oldCombo in oldCombos where newCombo.id != oldCombo.id {
                guard newCombo.collides(with: oldCombo) else { continue }
                guard !currentCombos.contains(where: { $0.id == newCombo.id && $0.collides(with: oldCombo) }) else { continue }
                conflicts.insert(oldCombo.id)
            }
        }
        return conflicts
    }

    static func chordsCollide(_ a: Shortcut, _ b: Shortcut) -> Bool {
        (a.keyCode == b.keyCode && a.modifierFlags == b.modifierFlags)
            || (a.keyCode == .none && b.keyCode == .none && (a.modifierFlags.isSuperset(of: b.modifierFlags) || b.modifierFlags.isSuperset(of: a.modifierFlags)))
    }
}

enum ShortcutAcceptance: Equatable {
    case invalidBinding
    case accepted
    case modifiersOnlyButContainsKeycode
    case conflicts([String])
    case blocked(conflicts: [String], reserved: [String])
    case reservedByMacos(shortcutUsingEscape: String)
}
// macOS reserves these Force Quit chords even when other system shortcuts are disabled.
struct MacOsShortcuts {
    static let forceQuitApplicationsDialog = Shortcut(code: KeyCode.escape, modifierFlags: [.command, .option], characters: nil, charactersIgnoringModifiers: nil)
    static let forceQuitActiveApp = Shortcut(code: KeyCode.escape, modifierFlags: [.command, .option, .shift], characters: nil, charactersIgnoringModifiers: nil)
    static let reservedForUnknownReason = Shortcut(code: KeyCode.escape, modifierFlags: [.command, .option, .shift, .control], characters: nil, charactersIgnoringModifiers: nil)
}

enum ReservedMacosShortcut: CaseIterable {
    case forceQuitApplicationsDialog
    case forceQuitActiveApp
    case reservedForUnknownReason

    var basicShortcut: Shortcut {
        switch self {
        case .forceQuitApplicationsDialog: return MacOsShortcuts.forceQuitApplicationsDialog
        case .forceQuitActiveApp: return MacOsShortcuts.forceQuitActiveApp
        case .reservedForUnknownReason: return MacOsShortcuts.reservedForUnknownReason
        }
    }
}

extension Shortcut {
    var keyEquivalent: String {
        summary(using: readableStringRepresentation(isASCII: true))
    }

    func summary(using representation: String) -> String {
        let text = representation.lowercased()
        if keyCode != .none && modifierFlags.isEmpty { return text }
        let flags: [(NSEvent.ModifierFlags, String)] = [(.command, "⌘"), (.option, "⌥"), (.control, "⌃"), (.shift, "⇧")]
        let glyphs = flags.compactMap { modifierFlags.contains($0.0) ? $0.1 : nil }.joined()
        guard keyCode != .none else { return glyphs }
        let key = text.replacingOccurrences(of: "^(?:(?:command|option|shift|control)-)+", with: "", options: .regularExpression)
        return glyphs + key
    }
}
