import ShortcutRecorder
import Carbon.HIToolbox.Events

class KeyboardEventsTestable {
    // macOS 27.3 can deliver a release ahead of a press waiting at the HID tap (F-14).
    static let escapeTapMask = [CGEventType.keyDown, .keyUp].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }

    static let signature = "altt".utf16.reduce(0) { ($0 << 8) + OSType($1) }

    static func hotkeyID(_ hotkey: EventHotKeyID) -> Int? {
        let id = Int(hotkey.id)
        return hotkey.signature == signature && globalShortcutNames.indices.contains(id) ? id : nil
    }

    static let globalShortcutNames = ShortcutSlot.allCases.map { $0.key(.nextWindowShortcut) }
        + ShortcutSlot.allCases.map { $0.key(.holdShortcut) }
    static let globalShortcutsIds = Dictionary(uniqueKeysWithValues: globalShortcutNames.enumerated().map { ($1, $0) })

    private struct Hotkey {
        let id: Int
        let state: ShortcutState
        let claimPress: () -> ModifierReleaseLog.SwitchPress?

        var precedingCommand: UInt64? {
            guard state == .down, let name = globalShortcutNames[safe: id],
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

    // Another event tap can consume a command. Its timeout starts only after main catches up.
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

// After dismissal the old panel can still receive keystrokes while the chosen window waits for focus.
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
            let shortcut = KeyboardEventsTestable.globalShortcutNames[safe: globalId]
            return "globalShortcut:\(shortcut ?? "") state:\(shortcutState)"
        }
        return
    }
    Logger.debug {
        let modifiersAsString = modifiers.flatMap { SymbolicModifierFlagsTransformer.shared.transformedValue(NSNumber(value: $0.rawValue)) }
        let keyCodeAsString = keyCode.flatMap { SymbolicKeyCodeTransformer.shared.transformedValue(NSNumber(value: $0)) }
        return "keys:\(modifiersAsString ?? "")\(keyCodeAsString ?? "") isARepeat:\(isARepeat)"
    }
}

func settleLostHoldRelease(_ recordedHoldRelease: Bool = false) {
    guard case .keyboard(let slot) = SwitcherSession.current?.profile else { return }
    ControlsTab.shortcuts[slot.key(.holdShortcut)]?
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
    guard case .trigger(let a) = candidate.role, case .trigger(let b) = other.role else { return candidate }
    return a.rawValue < b.rawValue ? candidate : other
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
            shortcut.executeAction(isARepeat, pressedAt)
        }
        if case .ordinary = delivery, let session = SwitcherSession.current, session.selectedTarget != previous {
            ModifierReleaseLog.didNavigate(to: session.selectedTarget, at: timestamp, modifier: modifier)
        }
        // The active app received the modifier press and needs the matching release.
        if case .hold = shortcut.role { return }
        someShortcutTriggered = true
    }
    for shortcut in ControlsTab.shortcuts.values {
        if let owner, SwitcherSession.current !== owner { return someShortcutTriggered }
        if beforeOpening {
            guard case .hold = shortcut.role else { continue }
        }
        // Releasing Command after ⌘M can restore the exact Shift chord.
        var canTrigger = !beforeOpening
        if shortcut.scope == .local && shortcut.shortcut.keyCode == .none {
            guard let modifier else { continue }
            canTrigger = modifier.pressed & shortcut.shortcut.carbonModifierFlags != 0
        }
        if shortcut.matches(globalId, shortcutState, keyCode, modifiers) && canTrigger && shortcut.shouldTrigger() {
            if keyCode != nil, case .trigger = shortcut.role, let modifiers {
                trigger = preferredTrigger(shortcut, over: trigger, modifiers: modifiers)
            } else {
                execute(shortcut)
            }
        }
        shortcut.stopRepeatIfUp()
    }
    if let trigger, !someShortcutTriggered { execute(trigger) }
    if owner == nil || SwitcherSession.current === owner { settleLostHoldRelease(recordedHoldRelease) }
    if let shortcutState, let session = SwitcherSession.current, globalId == session.shortcutIndex {
        if shortcutState == .up {
            recheckHoldAfterKeyUp(session)
        } else {
            session.holdReleaseRecheck?.cancel()
            session.holdReleaseRecheck = nil
        }
    }
    return someShortcutTriggered
}

struct HoldModifierSample {
    let session: NSEvent.ModifierFlags
    let hardware: NSEvent.ModifierFlags
    let optionAndTabUp: Bool

    func released(_ required: CarbonModifierFlags, systemOptionTab: Bool) -> Bool {
        let held = cocoaToCarbonFlags(session.union(hardware)).cleaned()
        if held & required != required { return true }
        return systemOptionTab && optionAndTabUp && required == optionKey && held == required &&
            hardware.intersection(.deviceIndependentFlagsMask).isEmpty &&
            session.intersection(.deviceIndependentFlagsMask) == .option
    }
}

// Modifier flags have lagged the physical release by 1.4 s after Tab was released.
func recheckHoldAfterKeyUp(_ session: SwitcherSession, missingKeyUp: Bool = false) {
    session.holdReleaseRecheck?.cancel()
    let recheck = MainQueueAction { [weak opening = session.opening] in
        guard let session = opening?.session else { return }
        settleLostHoldRelease()
        guard opening?.session === session, let check = session.holdReleaseRecheck,
              case .keyboard(let slot) = session.profile,
              let hold = ControlsTab.shortcuts[slot.key(.holdShortcut)] else { return }
        // A dropped flagsChanged can leave AppKit reporting Option down across two switches.
        // Confirm the release independently without turning a real long hold into a timeout.
        let sequence = ModifierReleaseLog.inputSequence
        let verifyKeys = missingKeyUp && ModifierReleaseLog.isLatestSystemOptionTab(session.openingPress)
        ModifierFlags.sampleCombined(verifyKeys: verifyKeys) { [weak opening] sample in
            guard let session = opening?.session, session.holdReleaseRecheck === check else { return }
            session.holdReleaseRecheck = nil
            let required = hold.shortcut.carbonModifierFlags.cleaned()
            guard ModifierReleaseLog.inputSequence == sequence,
                  ControlsTab.shortcuts[slot.key(.holdShortcut)] === hold,
                  sample.released(required, systemOptionTab: verifyKeys && ModifierReleaseLog.isLatestSystemOptionTab(session.openingPress))
            else { return }
            settleLostHoldRelease(true)
        }
    }
    session.holdReleaseRecheck = recheck
    recheck.schedule(at: .now() + .seconds(2))
}
