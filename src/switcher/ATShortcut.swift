import Cocoa
import ShortcutRecorder

class ATShortcut {
    static var lastEventIsARepeat = false
    var shortcut: Shortcut
    var id: String
    var scope: ShortcutScope
    var triggerPhase: ShortcutTriggerPhase
    var state: ShortcutState = .up
    var index: Int?

    init(_ shortcut: Shortcut, _ id: String, _ scope: ShortcutScope, _ triggerPhase: ShortcutTriggerPhase, _ index: Int? = nil) {
        self.shortcut = shortcut
        self.id = id
        self.scope = scope
        self.triggerPhase = triggerPhase
        self.index = index
    }

    func matches(_ id: Int?, _ shortcutState: ShortcutState?, _ keyCode: UInt32?, _ modifiers: NSEvent.ModifierFlags?) -> Bool {
        if let id, let shortcutState, let shortcutId = KeyboardEventsTestable.globalShortcutsIds.first(where: { $0.value == id })?.key {
            if shortcutId == self.id {
                state = shortcutState
                if (triggerPhase == .down && state == .down) || (triggerPhase == .up && state == .up) {
                    return true
                }
            }
        }
        if let modifiers {
            let modifiersMatch_ = modifiersMatch(cocoaToCarbonFlags(modifiers))
            let newState: ShortcutState = ((shortcut.keyCode == .none || keyCode == shortcut.carbonKeyCode) && modifiersMatch_) ? .down : .up
            let flipped = state != newState
            state = newState
            // state == down is unambiguous; state == up is hard to match with a particular shortcut, unless it's been flipped
            if (triggerPhase == .down && state == .down) || (triggerPhase == .up && state == .up && flipped) {
                return true
            }
        }
        return false
    }

    private func modifiersMatch(_ modifiers: CarbonModifierFlags) -> Bool {
        let session = SwitcherSession.current
        let holdModifiersCleaned = ControlsTab.shortcuts[Preferences.indexToName("holdShortcut", session?.shortcutIndex ?? 0)]?.shortcut.carbonModifierFlags.cleaned() ?? 0
        let shortcutModifiersCleaned = shortcut.carbonModifierFlags.cleaned()
        // The match decision (incl. the search-editing gate for modifier-only shortcuts like
        // previousWindow = ⇧) is a pure kernel so its branch order is unit-tested; see
        // `ShortcutModifierResolverTests`. This stays a thin adapter that gathers the inputs.
        return ShortcutModifierResolver.matches(
            eventModifiers: modifiers.cleaned(),
            shortcutModifiers: shortcutModifiersCleaned,
            holdModifiers: holdModifiersCleaned,
            isHoldShortcut: id.hasPrefix("holdShortcut"),
            isNextWindowShortcut: id.hasPrefix("nextWindowShortcut"),
            sessionActive: session != nil,
            isModifierOnly: shortcut.keyCode == .none,
            isSearchEditing: TilesView.isSearchEditing,
            shortcutHasCommandModifier: (shortcutModifiersCleaned & (UInt32(cmdKey) | UInt32(controlKey))) != 0)
    }

    func shouldTrigger() -> Bool {
        let session = SwitcherSession.current
        if scope == .global {
            if triggerPhase == .down, session == nil || index == nil || index == session?.shortcutIndex || id.hasPrefix("nextWindowShortcut") {
                return true
            }
            if triggerPhase == .up, let session, index == nil || index == session.shortcutIndex,
               !session.forceDoNothingOnRelease, Preferences.effectiveShortcutStyle(session.shortcutIndex) == .focusOnRelease {
                return !deferHoldRelease(session, confirmed: true)
            }
        }
        if scope == .local {
            if let session, index == nil || index == session.shortcutIndex {
                return true
            }
        }
        return false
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
        guard !wait.awaitingHotkey, wait != previous else { return true }
        // Give the tap one short turn to report a rapid continuation. Only a press Carbon
        // already delivered can take this path. Expiry rechecks both live flags and later presses.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak session, index = session.shortcutIndex] in
            guard let session, session === SwitcherSession.current, session.shortcutIndex == index, session.pendingRelease == wait else { return }
            expireSwitchPress(wait.sequence)
        }
        return true
    }

    /// keyboard events can be unreliable. They can arrive in the wrong order, or may never arrive
    /// this function acts as a safety net to improve the chances that some keyUp behaviors are enforced
    ///
    /// Keyboard shortcuts come from different sources. As a result, they can arrive in the wrong order (e.g. alt DOWN > alt UP > alt+tab DOWN > alt+tab UP)
    /// The events can be disordered between sources, but not within each source
    /// Another issue is events being dropped by macOS, which we never receive
    /// Knowing this, we handle these edge-cases by double checking if holdShortcut is UP, when any shortcut state is UP
    /// If it is, then we trigger the holdShortcut action
    ///
    /// Call it ONCE, on the session's own holdShortcut, from `settleLostHoldRelease()` — never per shortcut
    /// inside the matching loop, where the dictionary's iteration order decides the outcome: fired after
    /// `nextWindowShortcut` has cycled, the release commits one tile PAST what the user asked for.
    func settleLostRelease(_ recordedHoldRelease: Bool = false) {
        guard let session = SwitcherSession.current, !session.forceDoNothingOnRelease,
              Preferences.effectiveShortcutStyle(session.shortcutIndex) == .focusOnRelease,
              id == Preferences.indexToName("holdShortcut", session.shortcutIndex) else { return }
        let currentModifiers = cocoaToCarbonFlags(ModifierFlags.current)
        let isUpNow = currentModifiers != (currentModifiers | shortcut.carbonModifierFlags)
        // Up now, OR the passive input log paired this Carbon hotkey with a physical release. The second
        // reading survives either main-runloop drain order and cannot mistake a later held modifier for this
        // gesture's state.
        guard isUpNow || recordedHoldRelease, !deferHoldRelease(session, confirmed: recordedHoldRelease) else { return }
        if !isUpNow {
            Logger.debug { "settling \(self.id) on the physical release paired with this hotkey" }
        }
        state = .up
        ShortcutActions.execute(id)
    }

    /// ensure timers don't keep running if their shortcut is UP
    func stopRepeatIfUp() {
        if state == .up {
            KeyRepeatTimer.stopTimerForRepeatingKey(id)
        }
    }
}

enum WindowCommandAction: String, CaseIterable {
    case close = "closeWindowShortcut"
    case quit = "quitAppShortcut"
}

enum ShortcutTriggerPhase {
    case down
    case up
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
    // cocoaToCarbonFlags may remove NSEventModifierFlagFunction
    // we filter modifiers to only include valid modifiers; which doesn't include fn as we don't support it as a modifier
    func cleaned() -> Self {
        return self & (UInt32(cmdKey) | UInt32(shiftKey) | UInt32(optionKey) | UInt32(controlKey) | UInt32(alphaLock))
    }
}
