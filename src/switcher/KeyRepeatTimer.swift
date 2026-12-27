import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder

final class KeyRepeatTimer {
    static let timer = DispatchSource.makeTimerSource(queue: BackgroundWork.repeatingKeyQueue)
    private static var active: Hold?
    static var timerIsSuspended: Bool { active == nil }

    private final class Hold {
        let shortcut: String
        let armedAt: TimeInterval
        let timing: KeyRepeatTiming

        init(_ shortcut: String) {
            self.shortcut = shortcut
            timing = KeyRepeatTiming(initial: Preferences.store.globalString("InitialKeyRepeat"),
                                     repeatRate: Preferences.store.globalString("KeyRepeat"))
            armedAt = ProcessInfo.processInfo.systemUptime
        }
    }

    static func startRepeatingKeyPreviousWindow() {
        if let shortcut = ControlsTab.shortcuts["previousWindowShortcut"],
           // events already repeat when using a shortcut with a keycode; no need for artificial repeat
           shortcut.shortcut.keyCode == .none {
            startTimerForRepeatingKey(shortcut) {
                App.previousWindowShortcutWithRepeatingKey()
            }
        }
    }

    static func startRepeatingKeyNextWindow() {
        guard case .keyboard(let slot) = SwitcherSession.current?.profile else { return }
        let nextWindowShortcutName = slot.key(.nextWindowShortcut)
        if let shortcut = ControlsTab.shortcuts[nextWindowShortcutName],
           // The event tap repeats Esc itself. Carbon gets no release for the absorbed key-down (#5742).
           shortcut.shortcut.carbonKeyCode != kVK_Escape {
            startTimerForRepeatingKey(shortcut) {
                ShortcutActions.execute(nextWindowShortcutName)
            }
        }
    }

    static func stopTimerForRepeatingKey(_ shortcutName: String) {
        if active?.shortcut == shortcutName { stopRepeating() }
    }

    static func stopRepeating() {
        guard let hold = active else { return }
        active = nil
        timer.suspend()
        Logger.debug { hold.shortcut }
    }

    private static func startTimerForRepeatingKey(_ atShortcut: ATShortcut, _ block: @escaping () -> Void) {
        guard timerIsSuspended && atShortcut.state != .up && (atShortcut.scope == .local || !holdModifierIsReleased()) else { return }
        let hold = Hold(atShortcut.id)
        active = hold
        let keyCode = atShortcut.shortcut.keyCode == .none ? nil : CGKeyCode(atShortcut.shortcut.carbonKeyCode)
        Logger.debug { "\(atShortcut.id) repeatRate:\(hold.timing.interval)s initialDelay:\(hold.timing.delay)s" }
        schedule(hold, after: hold.timing.delay)
        timer.setEventHandler {
            // This WindowServer read blocked main for 159ms in F-06.
            let keyIsDown = keyCode.map { CGEventSource.keyState(.hidSystemState, key: $0) }
            handleEvent(atShortcut, hold, keyIsDown, block)
        }
        timer.resume()
    }

    private static func schedule(_ hold: Hold, after delay: TimeInterval) {
        guard active === hold else { return }
        // A repeating source can queue an entire backlog on main ahead of key-up (#5977).
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(Int(hold.timing.interval * 100)))
    }

    private static func handleEvent(_ atShortcut: ATShortcut, _ hold: Hold, _ keyIsDown: Bool?, _ block: @escaping () -> Void) {
        let sampledAt = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async {
            guard active === hold else { return }
            let holdReleased = atShortcut.scope == .global && holdModifierIsReleased()
            // A physical down can belong to the next press while Carbon is still delivering the first release.
            let samePress = keyIsDown.map { down in
                down && (atShortcut.scope == .local || !ModifierReleaseLog.hasLaterPress(of: atShortcut.shortcut.carbonKeyCode))
            }
            if KeyRepeatPolicy.shouldStop(shortcutIsUp: atShortcut.state == .up,
                keyIsPhysicallyDown: samePress,
                holdModifierIsReleased: holdReleased) {
                stopTimerForRepeatingKey(atShortcut.id)
                if holdReleased {
                    settleLostHoldRelease()
                } else if atShortcut.scope == .global, let session = SwitcherSession.current,
                          case .trigger(let slot) = atShortcut.role, session.profile == slot.profile {
                    recheckHoldAfterKeyUp(session, missingKeyUp: keyIsDown == false && atShortcut.state == .down)
                }
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            if KeyRepeatPolicy.shouldApplyArtificialRepeat(now: now, sampledAt: sampledAt,
                armedAt: hold.armedAt, panelBecameVisibleAt: SwitcherSession.current?.panelBecameVisibleAt,
                panelShownAt: SwitcherSession.current?.panelShownAt, initialDelay: hold.timing.delay,
                repeatRate: hold.timing.interval) {
                block()
            } else {
                Logger.debug { "skipped repeat late:\(String(format: "%.3f", now - sampledAt))s" }
            }
            schedule(hold, after: hold.timing.interval)
        }
    }

    private static func holdModifierIsReleased() -> Bool {
        guard case .keyboard(let slot) = SwitcherSession.current?.profile,
              let holdShortcut = ControlsTab.shortcuts[slot.key(.holdShortcut)] else {
            return true
        }
        let currentModifiers = cocoaToCarbonFlags(ModifierFlags.current).cleaned()
        let holdModifiers = holdShortcut.shortcut.carbonModifierFlags.cleaned()
        return currentModifiers & holdModifiers != holdModifiers
    }
}
