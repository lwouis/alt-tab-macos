import Cocoa
import ShortcutRecorder

final class ATShortcut {
    static var lastEventIsARepeat = false
    let shortcut: Shortcut
    let id: String
    let role: ShortcutRole
    private let hotkeyId: Int?
    var state: ShortcutState = .up
    var scope: ShortcutScope { role == .local ? .local : .global }

    var triggerPhase: ShortcutState {
        if case .hold = role { return .up }
        return .down
    }

    init(_ shortcut: Shortcut, _ id: String) {
        self.shortcut = shortcut
        self.id = id
        hotkeyId = KeyboardEventsTestable.globalShortcutsIds[id]
        role = ShortcutRole(id)
    }

    func matches(_ id: Int?, _ shortcutState: ShortcutState?, _ keyCode: UInt32?, _ modifiers: NSEvent.ModifierFlags?) -> Bool {
        if let id, id == hotkeyId, let shortcutState {
            state = shortcutState
            if triggerPhase == state { return true }
        }
        if let modifiers {
            let modifiersMatch_ = modifiersMatch(cocoaToCarbonFlags(modifiers))
            let newState: ShortcutState = ((shortcut.keyCode == .none || keyCode == shortcut.carbonKeyCode) && modifiersMatch_) ? .down : .up
            let flipped = state != newState
            state = newState
            if (triggerPhase == .down && state == .down) || (triggerPhase == .up && state == .up && flipped) {
                return true
            }
        }
        return false
    }

    private func modifiersMatch(_ modifiers: CarbonModifierFlags) -> Bool {
        let session = SwitcherSession.current
        let holdModifiersCleaned = (session?.profile ?? .keyboard(.first)).slot.flatMap {
            ControlsTab.shortcuts[$0.key(.holdShortcut)]?.shortcut.carbonModifierFlags.cleaned()
        } ?? 0
        let shortcutModifiersCleaned = shortcut.carbonModifierFlags.cleaned()
        return ShortcutModifierResolver.matches(
            eventModifiers: modifiers.cleaned(),
            shortcutModifiers: shortcutModifiersCleaned,
            holdModifiers: holdModifiersCleaned,
            role: role,
            sessionActive: session != nil,
            isModifierOnly: shortcut.keyCode == .none,
            isSearchEditing: TilesView.isSearchEditing,
            shortcutHasCommandModifier: (shortcutModifiersCleaned & (UInt32(cmdKey) | UInt32(controlKey))) != 0)
    }

    func shouldTrigger() -> Bool {
        switch role {
        case .trigger:
            return true
        case .hold(let slot):
            guard let session = SwitcherSession.current, slot.profile == session.profile,
                  !session.forceDoNothingOnRelease, Preferences.effectiveShortcutStyle(slot.rawValue) == .focusOnRelease else { return false }
            return !deferHoldRelease(session, confirmed: true)
        case .local:
            return SwitcherSession.current != nil
        }
    }

    func executeAction(_ isARepeat: Bool, _ pressedAt: DispatchTime?) {
        Logger.debug { self.id }
        ATShortcut.lastEventIsARepeat = isARepeat
        ShortcutActions.execute(id, pressedAt: pressedAt)
    }

    private func deferHoldRelease(_ session: SwitcherSession, confirmed: Bool) -> Bool {
        if let command = ModifierReleaseLog.windowCommandAwaited() {
            KeyboardEventsTestable.expireUndeliveredCommand(command, session)
            return true
        }
        let previous = session.pendingRelease
        session.pendingRelease = ModifierReleaseLog.pressAwaitedByRelease(shortcut.carbonModifierFlags.cleaned(), confirmed: confirmed)
        guard let wait = session.pendingRelease else { return false }
        guard case .awaitingContinuation = wait, wait != previous else { return true }
        // Carbon can deliver a rapid continuation after the modifier tap. A 20 ms delay gives the physical press time to arrive.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak opening = session.opening] in
            guard let session = opening?.session, session.pendingRelease == wait else { return }
            expireSwitchPress(wait.sequence)
        }
        return true
    }

    // Carbon can deliver key-up before key-down or omit it. A release paired to this press remains valid even when the next press is already down.
    func settleLostRelease(_ recordedHoldRelease: Bool = false) {
        guard let session = SwitcherSession.current, !session.forceDoNothingOnRelease,
              Preferences.effectiveShortcutStyle(session.shortcutIndex) == .focusOnRelease,
              case .hold(let slot) = role, slot.profile == session.profile else { return }
        let currentModifiers = cocoaToCarbonFlags(ModifierFlags.current)
        let isUpNow = currentModifiers != (currentModifiers | shortcut.carbonModifierFlags)
        guard isUpNow || recordedHoldRelease, !deferHoldRelease(session, confirmed: recordedHoldRelease) else { return }
        if !isUpNow {
            Logger.debug { "settling \(self.id) on the physical release paired with this hotkey" }
        }
        state = .up
        ShortcutActions.execute(id)
    }

    func stopRepeatIfUp() {
        if state == .up {
            KeyRepeatTimer.stopTimerForRepeatingKey(id)
        }
    }
}

struct ShortcutChanges {
    let removed: [ATShortcut]
    let added: [ATShortcut]

    init(replacing ids: [String], in current: [String: ATShortcut], with lookup: (String) -> Shortcut?) {
        var removed = [ATShortcut]()
        var added = [ATShortcut]()
        for id in ids {
            let previous = current[id]
            let desired = lookup(id)
            if let previous, let desired, previous.shortcut.isEqual(desired) { continue }
            if let previous { removed.append(previous) }
            if let desired { added.append(ATShortcut(desired, id)) }
        }
        self.removed = removed
        self.added = added
    }

    static func globals(in current: [String: ATShortcut], count: Int, read: (String) -> Shortcut?) -> Self {
        Self(replacing: KeyboardEventsTestable.globalShortcutNames, in: current) { key in
            guard let slot = ShortcutSlot.bindings[key], slot.rawValue < count, let value = read(key) else { return nil }
            guard key == slot.key(.nextWindowShortcut), let hold = read(slot.key(.holdShortcut)) else { return value }
            return Shortcut(code: value.keyCode, modifierFlags: hold.modifierFlags.union(value.modifierFlags),
                            characters: value.characters, charactersIgnoringModifiers: value.charactersIgnoringModifiers)
        }
    }

    func apply(to registry: inout [String: ATShortcut]) {
        for binding in removed { registry[binding.id] = nil }
        for binding in added { registry[binding.id] = binding }
    }
}

enum WindowCommandAction: String, CaseIterable {
    case close = "closeWindowShortcut"
    case quit = "quitAppShortcut"
}

enum ShortcutState {
    case down
    case up
}

enum ShortcutScope {
    case global
    case local
}

typealias CarbonModifierFlags = UInt32

extension CarbonModifierFlags {
    // cocoaToCarbonFlags can drop the function key.
    func cleaned() -> Self {
        return self & (UInt32(cmdKey) | UInt32(shiftKey) | UInt32(optionKey) | UInt32(controlKey) | UInt32(alphaLock))
    }
}
