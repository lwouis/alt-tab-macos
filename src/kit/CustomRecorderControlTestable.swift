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

class CustomRecorderControlTestable {
    /// A `holdShortcut`/`nextWindowShortcut` candidate id must resolve to an in-range shortcut index;
    /// every other id (the static "when active" shortcuts, arrow, vim) is well-formed by definition.
    /// This is the contract the recycled `ShortcutEditor` must uphold: the id handed to the conflict
    /// check is the bound preference key, not a stale placeholder. The regression that hid the
    /// conflict dialog was exactly a malformed id — the recorder's frozen `"nextWindowShortcut0"`,
    /// whose `nameToIndex` is -1 — silently matching nothing and returning `.accepted`.
    static func isWellFormedCandidateId(_ id: String) -> Bool {
        guard id.hasPrefix("holdShortcut") || id.hasPrefix("nextWindowShortcut") else { return true }
        return (0..<Preferences.shortcutCount).contains(Preferences.nameToIndex(id))
    }

    static func isShortcutAcceptable(_ candidateId: String, _ candidateShortcut: Shortcut) -> ShortcutAcceptance {
        assert(isWellFormedCandidateId(candidateId), "malformed candidateId '\(candidateId)' reached the conflict check — recycled editor id/identifier drift?")
        if let currentShortcutWithSameId = ControlsTab.shortcuts[candidateId]?.shortcut,
           candidateShortcut.carbonKeyCode == currentShortcutWithSameId.carbonKeyCode && candidateShortcut.carbonModifierFlags == currentShortcutWithSameId.carbonModifierFlags {
            return .accepted
        }
        if candidateId.starts(with: "holdShortcut") && candidateShortcut.keyCode != .none {
            return .modifiersOnlyButContainsKeycode
        }
        let newCombos = newCombinationsFromCandidate(candidateId, candidateShortcut)
        let oldCombos = oldCombinationsExcludingTargetOfCandidate(candidateId)
        let current = currentCombinations()
        var conflicts = conflictingShortcuts(newCombos, oldCombos, current)
        var blocked = Set<String>()
        if candidateId.hasPrefix("holdShortcut") || candidateId.hasPrefix("nextWindowShortcut") {
            let trigger = Preferences.indexToName("nextWindowShortcut", Preferences.nameToIndex(candidateId))
            for pair in triggerPairs(oldCombos + newCombos).subtracting(triggerPairs(current)) {
                if pair.contains(trigger) {
                    conflicts.formUnion(pair.subtracting([trigger]))
                } else {
                    blocked.formUnion(pair)
                }
            }
        }
        if candidateId.hasPrefix("holdShortcut") {
            let previous = ControlsTab.shortcuts[candidateId].map { newCombinationsFromCandidate(candidateId, $0.shortcut) } ?? []
            conflicts.formUnion(triggerConflicts(newCombos).subtracting(triggerConflicts(previous)))
            let added = localPairs(newCombos).subtracting(localPairs(previous))
            blocked.formUnion(added.flatMap { $0 })
        }
        let reserved = reservedActions(newCombos)
        // A conflict between two untouched actions cannot be resolved by choosing one to discard.
        if !blocked.isEmpty || reserved.contains(candidateId) || reserved.count > 1 || (!reserved.isEmpty && !conflicts.isEmpty) {
            return .blocked(conflicts: conflicts.union(blocked).sorted(), reserved: reserved)
        }
        if let action = reserved.first { return .reservedByMacos(shortcutUsingEscape: action) }
        if !conflicts.isEmpty { return .conflicts(conflicts.sorted()) }
        return .accepted
    }

    /// Enabling a group and restoring it at launch both check the entire saved assignment.
    /// Unlike an edit, neither can assume an existing collision was intentional.
    static func navigationConflicts(_ group: NavigationKeys) -> [String] {
        let keys = group.bindings
        let candidates = ControlsTab.shortcuts.values.filter { action in
            keys.contains { id, key in id != action.id && key.keyCode == action.shortcut.keyCode }
        }
        guard !candidates.isEmpty else { return [] }
        let ids = Set(candidates.map(\.id))
        let existing = combinations { !$0.hasPrefix("holdShortcut") && !ids.contains($0) }
        let navigation = keys.flatMap { newCombinationsFromCandidate($0.id, $0.shortcut) }
        return conflictingShortcuts(navigation, existing, []).sorted()
    }

    /// Global triggers can fire in any session. Two local actions can only fire together
    /// under the same hold, even if different holds produce identical physical chords.
    private struct Combination {
        let id: String
        let chord: Shortcut
        let localHold: String?
        let heldModifiers: NSEvent.ModifierFlags

        init(_ id: String, _ key: Shortcut, under holdId: String, _ hold: Shortcut, removing oldHold: NSEvent.ModifierFlags = []) {
            self.id = id
            localHold = id.hasPrefix("nextWindowShortcut") ? nil : holdId
            heldModifiers = hold.modifierFlags
            chord = Shortcut(code: key.keyCode, modifierFlags: [heldModifiers, key.modifierFlags.subtracting(oldHold)], characters: nil, charactersIgnoringModifiers: nil)
        }

        func collides(with other: Combination) -> Bool {
            if let localHold, let otherHold = other.localHold, localHold != otherHold { return false }
            guard chord.keyCode == other.chord.keyCode else { return false }
            // In an open switcher a global trigger also matches with the current session's
            // hold added, even if another shortcut opened it (ShortcutModifierResolver).
            if chord.keyCode != .none, (localHold == nil) != (other.localHold == nil) {
                let (trigger, action) = localHold == nil ? (self, other) : (other, self)
                return trigger.chord.modifierFlags.union(action.heldModifiers) == action.chord.modifierFlags
            }
            return CustomRecorderControlTestable.chordsCollide(chord, other.chord)
        }
    }

    private static func newCombinationsFromCandidate(_ candidateId: String, _ candidateShortcut: Shortcut) -> [Combination] {
        let editingHold = candidateId.hasPrefix("holdShortcut")
        let editingTrigger = candidateId.hasPrefix("nextWindowShortcut")
        return ControlsTab.shortcuts.values.compactMap { existing in
            let key = existing.shortcut
            guard existing.id != candidateId, key.keyCode != .none || !key.modifierFlags.isEmpty else { return nil }
            if editingHold {
                guard !existing.id.hasPrefix("holdShortcut") else { return nil }
                // A saved trigger already includes its hold. Local actions are stored raw.
                if existing.id.hasPrefix("nextWindowShortcut") {
                    guard Preferences.nameToIndex(candidateId) == Preferences.nameToIndex(existing.id) else { return nil }
                    let oldHold = ControlsTab.shortcuts[candidateId]?.shortcut.modifierFlags ?? []
                    return Combination(existing.id, key, under: candidateId, candidateShortcut, removing: oldHold)
                }
                return Combination(existing.id, key, under: candidateId, candidateShortcut)
            }
            guard existing.id.hasPrefix("holdShortcut"),
                  !editingTrigger || Preferences.nameToIndex(candidateId) == Preferences.nameToIndex(existing.id) else { return nil }
            return Combination(candidateId, candidateShortcut, under: existing.id, key)
        }
    }

    /// Whether `existingId`'s chords are already represented in `newCombinationsFromCandidate`,
    /// so it must be left out of the "old" combos. For the candidate's same-index trigger pair:
    /// the `nextWindowShortcut` always (its chord is what's being recomputed, whether the candidate
    /// is the hold or the press), but the `holdShortcut` only when the candidate replaces it. A
    /// press edit keeps its hold, and that hold still combines with the local shortcuts (arrows /
    /// vim / statics) — excluding it meant e.g. press=→ with arrow-keys selection enabled was only
    /// flagged when ANOTHER shortcut shared the same hold modifiers (the default double-⌥ holds
    /// caught ⌥+→ by luck while ⌃+→ recorded with no conflict dialog).
    static func isRecomputedInNewCombinations(_ candidateId: String, _ existingId: String) -> Bool {
        guard (candidateId.starts(with: "holdShortcut") || candidateId.starts(with: "nextWindowShortcut"))
                  && (existingId.starts(with: "holdShortcut") || existingId.starts(with: "nextWindowShortcut"))
                  && Preferences.nameToIndex(candidateId) == Preferences.nameToIndex(existingId) else { return false }
        return existingId.starts(with: "nextWindowShortcut") || candidateId.starts(with: "holdShortcut")
    }

    private static func oldCombinationsExcludingTargetOfCandidate(_ candidateId: String) -> [Combination] {
        combinations { isRecomputedInNewCombinations(candidateId, $0) }
    }

    /// Every chord the saved configuration produces today, with no candidate edit applied. Used to
    /// tell a collision the edit introduces from one that was already there.
    private static func currentCombinations() -> [Combination] {
        combinations { _ in false }
    }

    /// hold × non-hold chords over the shortcut registry, skipping the ids `isExcluded` rejects.
    private static func combinations(_ isExcluded: (String) -> Bool) -> [Combination] {
        var holds = [ATShortcut]()
        var nonHolds = [ATShortcut]()
        for atShortcut in ControlsTab.shortcuts.values {
            guard !isExcluded(atShortcut.id)
                      && !(atShortcut.shortcut.keyCode == .none && atShortcut.shortcut.modifierFlags == []) else { continue }
            if atShortcut.id.starts(with: "holdShortcut") {
                holds.append(atShortcut)
            } else {
                nonHolds.append(atShortcut)
            }
        }
        var combos = [Combination]()
        for hold in holds {
            for nonHold in nonHolds {
                guard !nonHold.id.starts(with: "nextWindowShortcut") || Preferences.nameToIndex(nonHold.id) == Preferences.nameToIndex(hold.id) else { continue }
                combos.append(Combination(nonHold.id, nonHold.shortcut, under: hold.id, hold.shortcut))
            }
        }
        return combos
    }

    private static func reservedActions(_ combos: [Combination]) -> [String] {
        let reserved = ReservedMacosShortcut.allCases.map { $0.basicShortcut }
        return Set(combos.compactMap { combo in
            reserved.contains { chordsCollide(combo.chord, $0) } ? combo.id : nil
        }).sorted()
    }

    /// Two triggers can need the same extra hold. An exact binding still wins over an
    /// expanded one, so Option-Tab and Control-Option-Tab remain independently usable.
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

    /// Editing a hold recomputes both its trigger and its local actions, leaving neither in
    /// the unchanged set. Keep the trigger being edited and offer to clear the local actions.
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
                // The 2 already collided before the edit, so the edit doesn't introduce that collision.
                // Reporting it blocks an unrelated change, naming a shortcut the user isn't editing and
                // can only "fix" by sacrificing it (#5455). A saved configuration is never re-validated,
                // so one written before a validation hole was plugged still carries such a pair.
                guard !currentCombos.contains(where: { $0.id == newCombo.id && $0.collides(with: oldCombo) }) else { continue }
                conflicts.insert(oldCombo.id)
            }
        }
        return conflicts
    }

    /// 2 chords can't coexist when they are the same key+modifiers, or when both are modifiers-only
    /// and one's modifiers contain the other's (e.g. S1: ⌥+⇧, S2: ⌘⌥+⇧, where pressing ⇧ while
    /// holding ⌘⌥ satisfies both).
    static func chordsCollide(_ a: Shortcut, _ b: Shortcut) -> Bool {
        (a.keyCode == b.keyCode && a.modifierFlags == b.modifierFlags)
            || (a.keyCode == .none && b.keyCode == .none && (a.modifierFlags.isSuperset(of: b.modifierFlags) || b.modifierFlags.isSuperset(of: a.modifierFlags)))
    }
}

enum ShortcutAcceptance: Equatable {
    case accepted
    case modifiersOnlyButContainsKeycode
    case conflicts([String])
    case blocked(conflicts: [String], reserved: [String])
    case reservedByMacos(shortcutUsingEscape: String)
}
/// Hard-set Force-Quit chords. macOS reserves these and they cannot be unbound, so AltTab refuses
/// to assign them. (`⌘⎋` was previously listed here for Game Overlay; it's been removed because
/// the cghid event tap in `KeyboardEvents` intercepts at HID level, before Game Overlay's hook —
/// see #5585.)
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
    /// Inverse of `Shortcut.init(keyEquivalent:)`: turns a `Shortcut` back into the same compact
    /// glyph form (e.g. `⌘⌥⇥`). ShortcutRecorder's built-in `readableStringRepresentation`
    /// returns the long form ("Command-Option-Tab"); this property rewrites that into the
    /// keyEquivalent glyphs.
    ///
    /// Used in production by `ControlsTab.shortcutSummary(_:)` to render the sidebar row's
    /// "summary" string ("⌘⌥ + ⇥"); also handy in tests for asserting against a recorded
    /// shortcut's glyph form.
    var keyEquivalent: String {
        get {
            let readableStringRepresentation = self.readableStringRepresentation(isASCII: true).lowercased()
            // for keycode-only shortcuts, readableStringRepresentation works
            if keyCode != .none && modifierFlags == [] && !readableStringRepresentation.isEmpty {
                return readableStringRepresentation
            }
            // for other shortcuts, we need to replace modifiers with unicode symbols (e.g. "Option-" -> "⌥")
            let flags: [(NSEvent.ModifierFlags, String)] = [
                (.command, "⌘"),
                (.option, "⌥"),
                (.control, "⌃"),
                (.shift, "⇧")
            ]
            let mods = flags.reduce("") {
                $0 + (self.modifierFlags.contains($1.0) ? $1.1 : "")
            }
            let chars = readableStringRepresentation.replacingOccurrences(of: "\\b(command|option|shift|control)-", with: "", options: .regularExpression)
            return mods + chars
        }
    }
}
