import ShortcutRecorder
import Carbon.HIToolbox.Events

class KeyboardEventsTestable {
    static var globalShortcutsIds: [String: Int] {
        var ids = [String: Int]()
        (0..<Preferences.maxShortcutCount).forEach { ids[Preferences.indexToName("nextWindowShortcut", $0)] = $0 }
        (0..<Preferences.maxShortcutCount).forEach { ids[Preferences.indexToName("holdShortcut", $0)] = Preferences.maxShortcutCount + $0 }
        return ids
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
        // The gate takes no focus, so AltTab can be the app receiving the Escape meant to close it.
        if event.type == .keyDown && event.keyCode == kVK_Escape { Day15HardGatePopover.dismissOnEscape() }
        Logger.debug { "discarded key during switcher dismissal" }
        return true
    }
}

@discardableResult
func handleKeyboardEvent(_ globalId: Int?, _ shortcutState: ShortcutState?, _ keyCode: UInt32?,
                         _ modifiers: NSEvent.ModifierFlags?, _ isARepeat: Bool, _ event: NSEvent? = nil,
                         _ recordedHoldRelease: @autoclosure () -> Bool = false) -> Bool {
    // The Escape absorption tap can consume the key before NSEvent dismissal monitors see it.
    if keyCode == UInt32(kVK_Escape) { Day15HardGatePopover.dismissOnEscape() }
    if let event, shouldAbsorbSearchEditingKeyDown(event) {
        switch TilesView.handleSearchEditingKeyDown(event) {
        case .handled: return true
        case .passToField:
            TilesView.giveTheFieldTheCaretNow()
            return false
        case .passToShortcuts: break
        }
    }
    logKeyboardEvent(globalId, shortcutState, keyCode, modifiers, isARepeat)
    // A queued press still belongs to the previous selection until the release check has seen it.
    settleLostHoldRelease()
    let someShortcutTriggered = triggerMatchingShortcuts(globalId, shortcutState, keyCode, modifiers,
                                                          isARepeat, recordedHoldRelease())
    return someShortcutTriggered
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
private func settleLostHoldRelease(_ recordedHoldRelease: Bool = false) {
    guard let session = SwitcherSession.current else { return }
    ControlsTab.shortcuts[Preferences.indexToName("holdShortcut", session.shortcutIndex)]?
        .settleLostRelease(recordedHoldRelease)
}

func expireSwitchPress(_ sequence: UInt64) {
    let unreported = ModifierReleaseLog.forgetUnreported(sequence)
    guard let session = SwitcherSession.current, session.pendingReleaseKeyDown == sequence else { return }
    settleLostHoldRelease(unreported)
}

private func shouldAbsorbSearchEditingKeyDown(_ event: NSEvent?) -> Bool {
    guard let event, event.type == .keyDown, SwitcherSession.isActive, TilesPanel.shared.isKeyWindow, TilesView.isSearchEditing else {
        return false
    }
    return true
}

private func triggerMatchingShortcuts(_ globalId: Int?, _ shortcutState: ShortcutState?, _ keyCode: UInt32?,
                                      _ modifiers: NSEvent.ModifierFlags?, _ isARepeat: Bool,
                                      _ recordedHoldRelease: Bool) -> Bool {
    var someShortcutTriggered = false
    for shortcut in ControlsTab.shortcuts.values {
        if shortcut.matches(globalId, shortcutState, keyCode, modifiers) && shortcut.shouldTrigger() {
            shortcut.executeAction(isARepeat)
            // we want to pass-through alt-up to the active app, since it saw alt-down previously
            if !shortcut.id.starts(with: "holdShortcut") {
                someShortcutTriggered = true
            }
        }
        shortcut.stopRepeatIfUp()
    }
    settleLostHoldRelease(recordedHoldRelease)
    // TODO if we manage to move all keyboard listening to the background thread, we'll have issues returning this boolean
    // this function uses many objects that are also used on the main-thread. It also executes the actions
    // we'll have to rework this whole approach. Today we rely on somewhat in-order events/actions
    // special attention should be given to SwitcherSession.current which is being set when executing the nextWindowShortcut action
    return someShortcutTriggered
}
