import ShortcutRecorder
import Carbon.HIToolbox.Events

class KeyboardEventsTestable {
    // macOS 27.3 can deliver a release past a press waiting at the HID tap (F-14).
    // Route the pair together, passing releases straight through even for Escape.
    static let escapeTapMask = [CGEventType.keyDown, .keyUp].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }

    static var globalShortcutsIds: [String: Int] {
        var ids = [String: Int]()
        (0..<Preferences.maxShortcutCount).forEach { ids[Preferences.indexToName("nextWindowShortcut", $0)] = $0 }
        (0..<Preferences.maxShortcutCount).forEach { ids[Preferences.indexToName("holdShortcut", $0)] = Preferences.maxShortcutCount + $0 }
        return ids
    }

    private struct Hotkey {
        let id: Int
        let state: ShortcutState
        let claimPress: () -> ModifierReleaseLog.SwitchPress?

        var precedingCommand: UInt64? {
            guard state == .down, let name = globalShortcutsIds.first(where: { $0.value == id })?.key,
                  let binding = ControlsTab.shortcuts[name]?.shortcut else { return nil }
            return ModifierReleaseLog.windowCommandAwaited(before: .init(keyCode: binding.carbonKeyCode, modifiers: binding.carbonModifierFlags))
        }

        func deliver() { handleKeyboardEvent(id, state, nil, nil, false, nil, claimPress()) }
    }

    private struct DeliveredCommand {
        weak var session: SwitcherSession?
        let event: NSEvent?
        let flags: NSEvent.ModifierFlags
        let chord: ModifierReleaseLog.Chord
        let timestamp: UInt64
    }

    private static var deliveredCommands = [DeliveredCommand]()
    private static var pending = [Hotkey]()
    private static var draining = false

    static func receiveHotkey(_ id: Int, _ state: ShortcutState, claimPress: @escaping () -> ModifierReleaseLog.SwitchPress? = { nil }) {
        if pending.isEmpty && ModifierReleaseLog.windowCommandAwaited() == nil {
            handleKeyboardEvent(id, state, nil, nil, false, nil, claimPress())
            return
        }
        let event = Hotkey(id: id, state: state, claimPress: claimPress)
        if pending.isEmpty && event.precedingCommand == nil { event.deliver(); return }
        pending.append(event)
        drainHotkeys()
    }

    static func waitForEarlierSwitch(_ event: NSEvent?, _ flags: NSEvent.ModifierFlags, _ chord: ModifierReleaseLog.Chord, _ timestamp: UInt64) {
        guard let session = SwitcherSession.current else { return }
        deliveredCommands.append(DeliveredCommand(session: session, event: event, flags: flags, chord: chord, timestamp: timestamp))
    }

    static func drainHotkeys() {
        guard !draining, !pending.isEmpty || !deliveredCommands.isEmpty else { return }
        draining = true
        defer { draining = false }
        while true {
            if let local = deliveredCommands.first {
                if local.session == nil || local.session !== SwitcherSession.current { deliveredCommands.removeFirst(); continue }
                if !ModifierReleaseLog.switchPrecedesWindowCommand(local.chord, timestamp: local.timestamp) {
                    deliveredCommands.removeFirst()
                    handleKeyboardEvent(nil, nil, local.chord.keyCode, local.flags, false, local.event, timestamp: local.timestamp)
                    continue
                }
            }
            guard let event = pending.first else { return }
            if let command = event.precedingCommand, let session = SwitcherSession.current {
                expireUndeliveredCommand(command, session)
                return
            }
            pending.removeFirst().deliver()
        }
    }

    /// Start the grace only when main has regained control and actually needs this command.
    /// A later event tap may have swallowed it, in which case waiting must never execute the action.
    static func expireUndeliveredCommand(_ sequence: UInt64, _ session: SwitcherSession) {
        guard session.expiringWindowCommand != sequence else { return }
        session.expiringWindowCommand = sequence
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak session] in
            expireWindowCommand(sequence, session)
        }
    }

    static func expireWindowCommand(_ sequence: UInt64, _ session: SwitcherSession?) {
        if let session, SwitcherSession.current === session, ModifierReleaseLog.forgetWindowCommand(sequence) {
            settleLostHoldRelease(ModifierReleaseLog.windowHoldWasReleased)
        }
        drainHotkeys()
    }
}

/// After dismissal starts, a key still addressed to AltTab belongs to neither its closed switcher nor
/// the target app. Let macOS deliver later keys to whichever window it actually focuses.
enum DismissalInput {
    private static var isDismissing = false

    static func begin() { isDismissing = true }

    static func cancel() { isDismissing = false }

    static func discard(_ event: NSEvent) -> Bool {
        guard isDismissing else { return false }
        if let window = event.window, window !== TilesPanel.shared {
            cancel()
            return false
        }
        // A nonactivating popover can be visible while AltTab is still discarding switcher input.
        if event.type == .keyDown && event.keyCode == kVK_Escape { ProPromptPopover.dismissOnEscape() }
        Logger.debug { "discarded key during switcher dismissal" }
        return true
    }
}

func handleModifierChange(_ modifiers: NSEvent.ModifierFlags, _ change: ModifierReleaseLog.ModifierChange) {
    handleKeyboardEvent(nil, nil, nil, modifiers, false, modifier: change)
    ModifierReleaseLog.handled(change)
    KeyboardEventsTestable.drainHotkeys()
}

@discardableResult
func handleKeyboardEvent(_ globalId: Int?, _ shortcutState: ShortcutState?, _ keyCode: UInt32?,
                         _ modifiers: NSEvent.ModifierFlags?, _ isARepeat: Bool, _ event: NSEvent? = nil,
                         _ recordedPress: @autoclosure () -> ModifierReleaseLog.SwitchPress? = nil, timestamp physicalTimestamp: UInt64? = nil,
                         modifier: ModifierReleaseLog.ModifierChange? = nil) -> Bool {
    // The Escape absorption tap can consume the key before NSEvent dismissal monitors see it.
    if keyCode == UInt32(kVK_Escape) { ProPromptPopover.dismissOnEscape() }
    let timestamp = keyCode != nil && SwitcherSession.isActive ? (physicalTimestamp ?? event?.cgEvent?.timestamp) : nil
    var delivery = ModifierReleaseLog.LocalDelivery.ordinary
    if let keyCode, let modifiers, let timestamp {
        let chord = ModifierReleaseLog.Chord(keyCode: keyCode, modifiers: cocoaToCarbonFlags(modifiers))
        delivery = ModifierReleaseLog.takeWindowCommand(chord, timestamp: timestamp, isARepeat: isARepeat)
        if case .awaitingSwitch = delivery {
            KeyboardEventsTestable.waitForEarlierSwitch(event, modifiers, chord, timestamp)
            return true
        }
    }
    if case .stale = delivery { return true }
    defer { KeyboardEventsTestable.drainHotkeys() }
    if let event, shouldAbsorbSearchEditingKeyDown(event) {
        switch TilesView.handleSearchEditingKeyDown(event) {
        case .passToShortcuts: break
        case let result:
            if case let .command(_, released) = delivery { settleLostHoldRelease(released) }
            if case .passToField = result {
                TilesView.giveTheFieldTheCaretNow()
                return false
            }
            return true
        }
    }
    logKeyboardEvent(globalId, shortcutState, keyCode, modifiers, isARepeat)
    let released: Bool
    var pressedAt: DispatchTime?
    if case let .command(_, observedRelease) = delivery {
        released = observedRelease
    } else {
        settleLostHoldRelease()
        let press = recordedPress()
        pressedAt = press?.pressedAt
        released = press?.holdReleased ?? false
    }
    return triggerMatchingShortcuts(globalId, shortcutState, keyCode, modifiers, isARepeat, released, delivery, timestamp, modifier, pressedAt)
}

private func logKeyboardEvent(_ globalId: Int?, _ shortcutState: ShortcutState?, _ keyCode: UInt32?, _ modifiers: NSEvent.ModifierFlags?, _ isARepeat: Bool) {
    if let globalId, let shortcutState {
        Logger.debug {
            let shortcut = KeyboardEventsTestable.globalShortcutsIds.first { $0.value == globalId }
            return "globalShortcut:\(shortcut?.key ?? "") state:\(shortcutState)"
        }
        return
    }
    // TODO: use proper pattern from SwiftBeaver to not compute SymbolicModifierFlagsTransformer when logs are off
    Logger.debug {
        let modifiersAsString = modifiers.flatMap { SymbolicModifierFlagsTransformer.shared.transformedValue(NSNumber(value: $0.rawValue)) }
        let keyCodeAsString = keyCode.flatMap { SymbolicKeyCodeTransformer.shared.transformedValue(NSNumber(value: $0)) }
        return "keys:\(modifiersAsString ?? "")\(keyCodeAsString ?? "") isARepeat:\(isARepeat)"
    }
}

/// A hold modifier released late, or never delivered at all, leaves the previous session open, and the next
/// event to arrive is usually the next summon's key-down. Settle that stale session against the tile the
/// user was looking at BEFORE this event's action can move it: settled after, `nextWindowShortcut` has
/// already cycled, so the release commits one tile past what was asked and every alt-tab from then on
/// ping-pongs against a window the user never picked, seen live. Run again after the loop, for a session this
/// very event opened with the modifier already back up.
func settleLostHoldRelease(_ recordedHoldRelease: Bool = false) {
    guard let session = SwitcherSession.current else { return }
    ControlsTab.shortcuts[Preferences.indexToName("holdShortcut", session.shortcutIndex)]?
        .settleLostRelease(recordedHoldRelease)
}

func expireSwitchPress(_ sequence: UInt64) {
    defer { KeyboardEventsTestable.drainHotkeys() }
    let unreported = ModifierReleaseLog.forgetUnreported(sequence)
    guard let session = SwitcherSession.current, session.pendingRelease?.sequence == sequence else { return }
    settleLostHoldRelease(unreported)
}

private func shouldAbsorbSearchEditingKeyDown(_ event: NSEvent?) -> Bool {
    guard let event, event.type == .keyDown, SwitcherSession.isActive, TilesPanel.shared.isKeyWindow, TilesView.isSearchEditing else {
        return false
    }
    return true
}

private func preferredTrigger(_ candidate: ATShortcut, over other: ATShortcut?, modifiers: NSEvent.ModifierFlags) -> ATShortcut {
    guard let other else { return candidate }
    let flags = cocoaToCarbonFlags(modifiers).cleaned()
    let exact = candidate.shortcut.carbonModifierFlags.cleaned() == flags
    let otherExact = other.shortcut.carbonModifierFlags.cleaned() == flags
    if exact != otherExact { return exact ? candidate : other }
    return Preferences.nameToIndex(candidate.id) < Preferences.nameToIndex(other.id) ? candidate : other
}

private func triggerMatchingShortcuts(_ globalId: Int?, _ shortcutState: ShortcutState?, _ keyCode: UInt32?,
                                      _ modifiers: NSEvent.ModifierFlags?, _ isARepeat: Bool,
                                      _ recordedHoldRelease: Bool, _ delivery: ModifierReleaseLog.LocalDelivery, _ timestamp: UInt64?,
                                      _ modifier: ModifierReleaseLog.ModifierChange?, _ pressedAt: DispatchTime?) -> Bool {
    let owner: SwitcherSession?
    if case .command = delivery { owner = SwitcherSession.current } else { owner = nil }
    let beforeOpening = (modifier?.timestamp ?? .max) < (SwitcherSession.current?.openingPress?.uptimeNanoseconds ?? 0)
    var someShortcutTriggered = false
    var trigger: ATShortcut?
    func execute(_ shortcut: ATShortcut) {
        let previous = SwitcherSession.current?.selectedTarget
        if case let .command(target, _) = delivery, let action = WindowCommandAction(rawValue: shortcut.id) {
            if let target { ShortcutActions.executeWindowCommand(action, target: target, isARepeat: isARepeat) }
        } else {
            let opening = !SwitcherSession.isActive
            shortcut.executeAction(isARepeat, pressedAt)
            if opening { SwitcherSession.current?.openingPress = pressedAt }
        }
        if case .ordinary = delivery, let session = SwitcherSession.current, session.selectedTarget != previous {
            ModifierReleaseLog.didNavigate(to: session.selectedTarget, at: timestamp, modifier: modifier)
        }
        // we want to pass-through alt-up to the active app, since it saw alt-down previously
        if !shortcut.id.starts(with: "holdShortcut") {
            someShortcutTriggered = true
        }
    }
    for shortcut in ControlsTab.shortcuts.values {
        if let owner, SwitcherSession.current !== owner { return someShortcutTriggered }
        // Only the hold needs earlier transitions to recognize its next release. Matching a
        // modifier event against Tab would mark it up and stop the new session's repeat.
        if beforeOpening && !shortcut.id.hasPrefix("holdShortcut") { continue }
        // Releasing Command after ⌘M can restore the exact Shift chord. Update repeat
        // state on release, but navigate only when a bound modifier was pressed.
        var canTrigger = !beforeOpening
        if shortcut.scope == .local && shortcut.shortcut.keyCode == .none {
            guard let modifier else { continue }
            canTrigger = modifier.pressed & shortcut.shortcut.carbonModifierFlags != 0
        }
        if shortcut.matches(globalId, shortcutState, keyCode, modifiers) && canTrigger && shortcut.shouldTrigger() {
            // A trigger changes the session's hold. Match the entire key press against the original
            // hold before running one winner, even for conflicting settings saved by older versions.
            if keyCode != nil, shortcut.id.hasPrefix("nextWindowShortcut"), let modifiers {
                trigger = preferredTrigger(shortcut, over: trigger, modifiers: modifiers)
            } else {
                execute(shortcut)
            }
        }
        shortcut.stopRepeatIfUp()
    }
    if let trigger, !someShortcutTriggered { execute(trigger) }
    if owner == nil || SwitcherSession.current === owner { settleLostHoldRelease(recordedHoldRelease) }
    if shortcutState == .up, let session = SwitcherSession.current, globalId == session.shortcutIndex {
        recheckHoldAfterKeyUp(session)
    }
    // TODO if we manage to move all keyboard listening to the background thread, we'll have issues returning this boolean
    // this function uses many objects that are also used on the main-thread. It also executes the actions
    // we'll have to rework this whole approach. Today we rely on somewhat in-order events/actions
    // special attention should be given to SwitcherSession.current which is being set when executing the nextWindowShortcut action
    return someShortcutTriggered
}

/// Once Tab is up the repeat timer stops. In V-01 the modifier flags lagged by 1.4s.
/// The physical sample and a late key-up may describe the same release.
func recheckHoldAfterKeyUp(_ session: SwitcherSession) {
    session.holdReleaseRecheck?.cancel()
    let recheck = DispatchWorkItem { [weak session, index = session.shortcutIndex] in
        guard let session, session === SwitcherSession.current, session.shortcutIndex == index else { return }
        session.holdReleaseRecheck = nil
        settleLostHoldRelease()
    }
    session.holdReleaseRecheck = recheck
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(2), execute: recheck)
}
