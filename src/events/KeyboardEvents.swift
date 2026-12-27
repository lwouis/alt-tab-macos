import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder

class KeyboardEvents {
    static func stopForRecovery() {
        if let eventTap { CFMachPortInvalidate(eventTap) }
        if let escapeEventTap { CFMachPortInvalidate(escapeEventTap) }
        eventTap = nil
        escapeEventTap = nil
        if let localEventMonitor { NSEvent.removeMonitor(localEventMonitor) }
        localEventMonitor = nil
        if let handler = hotKeyHandler {
            RemoveEventHandler(handler)
            hotKeyHandler = nil
        }
        eventHotKeyRefs.values.forEach { UnregisterEventHotKey($0) }
        eventHotKeyRefs.removeAll()
    }

    // GetEventMonitorTarget and GetApplicationEventTarget require Accessibility permission.
    private static let shortcutEventTarget = GetEventDispatcherTarget()
    private static var eventHotKeyRefs = [String: EventHotKeyRef]()
    private static var hotKeyHandler: EventHandlerRef?
    private static var globalShortcutsAreDisabled = false
    private static var eventTap: CFMachPort?
    // Only an active HID tap precedes the macOS 26 Game Overlay’s ⌘⎋ hook (#5585). Leaving it enabled while typing breaks IMEs like EVKey (#5766).
    private static var escapeEventTap: CFMachPort?
    // periphery:ignore - holds the monitor token so the handler stays installed
    private static var localEventMonitor: Any?

    private static let escape = Locked(false)
    static var anyShortcutUsesEscape: Bool { escape.snapshot }

    static func updateEscapeBinding(_ enabled: Bool) { escape.snapshot = enabled }
    #if DEBUG
    // Carbon can overtake modifier changes queued during Escape dismissal (F-15).
    static var deferredModifiersForQA: [(NSEvent.ModifierFlags, ModifierReleaseLog.ModifierChange)]?

    static func deliverDeferredModifiersForQA() -> Int {
        let changes = deferredModifiersForQA ?? []
        deferredModifiersForQA = nil
        for (flags, change) in changes { handleModifierChange(flags, change) }
        return changes.count
    }

    private static let traceTab = CommandLine.arguments.contains("--qa-trace-tab")

    private static func traceTabDelivery(_ globalId: Int, down: Bool) {
        guard traceTab, KeyboardEventsTestable.globalShortcutsIds["nextWindowShortcut"] == globalId else { return }
        let at = DispatchTime.now().uptimeNanoseconds
        Logger.debug { "QA-TAB main \(down ? "down" : "up") at=\(at)" }
    }
    #endif

    private static let inputEventHandler: CGEventTapCallBack = { _, type, cgEvent, _ in
        #if DEBUG
        if traceTab, type == .keyDown || type == .keyUp, cgEvent.getIntegerValueField(.keyboardEventKeycode) == kVK_Tab {
            let at = DispatchTime.now().uptimeNanoseconds
            Logger.debug { "QA-TAB tap \(type == .keyDown ? "down" : "up") sent=\(cgEvent.timestamp) at=\(at)" }
        }
        #endif
        switch type {
        case .flagsChanged:
            let modifiers = NSEvent.ModifierFlags(rawValue: UInt(cgEvent.flags.rawValue))
            let change = ModifierReleaseLog.record(modifiers, timestamp: cgEvent.timestamp,
                systemOption: cgEvent.getIntegerValueField(.eventSourceUnixProcessID) == 0
                    ? cgEvent.getIntegerValueField(.keyboardEventKeycode) : nil)
            if change.pressed != 0 {
                let pid = pid_t(truncatingIfNeeded: cgEvent.getIntegerValueField(.eventTargetUnixProcessID))
                FocusIntents.shared.modifierPressed(pid: pid, timestamp: change.timestamp)
            }
            DispatchQueue.main.async {
                #if DEBUG
                if deferredModifiersForQA != nil {
                    deferredModifiersForQA?.append((modifiers, change))
                    return
                }
                #endif
                handleModifierChange(modifiers, change)
            }
            return Unmanaged.passUnretained(cgEvent)
        case .keyDown:
            let modifiers = NSEvent.ModifierFlags(rawValue: UInt(cgEvent.flags.rawValue))
            let keyCode = UInt32(cgEvent.getIntegerValueField(.keyboardEventKeycode))
            let isARepeat = cgEvent.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if let keySequence = ModifierReleaseLog.recordKeyDown(keyCode, modifiers, isARepeat: isARepeat,
                timestamp: cgEvent.timestamp, systemSource: keyCode == kVK_Tab && cgEvent.getIntegerValueField(.eventSourceUnixProcessID) == 0) {
                forgetIfNeverReported(keySequence)
            }
            return Unmanaged.passUnretained(cgEvent)
        case .tapDisabledByUserInput, .tapDisabledByTimeout:
            Logger.info { "input tap \(type == .tapDisabledByTimeout ? "timed out" : "was disabled by user input")" }
            DispatchQueue.main.async { reEnableTapIfNeeded() }
            return Unmanaged.passUnretained(cgEvent)
        default:
            return Unmanaged.passUnretained(cgEvent)
        }
    }

    private static let escapeEventHandler: CGEventTapCallBack = { _, type, cgEvent, _ in
        switch type {
        case .keyDown:
            if cgEvent.getIntegerValueField(.keyboardEventKeycode) != Int64(kVK_Escape) ||
                !anyShortcutUsesEscape || !SwitcherSession.isActive {
                return Unmanaged.passUnretained(cgEvent)
            }
            let modifiers = NSEvent.ModifierFlags(rawValue: UInt(cgEvent.flags.rawValue))
            let isARepeat = cgEvent.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let timestamp = ModifierReleaseLog.recordEscape(modifiers, hidTimestamp: cgEvent.timestamp,
                sourcePID: cgEvent.getIntegerValueField(.eventSourceUnixProcessID), isARepeat: isARepeat)
            DispatchQueue.main.async {
                handleKeyboardEvent(nil, nil, UInt32(kVK_Escape), modifiers, isARepeat, nil, timestamp: timestamp)
            }
            return nil
        case .tapDisabledByUserInput, .tapDisabledByTimeout:
            Logger.info { "\(type == .tapDisabledByTimeout ? "byTimeout" : "byUserInput") wantEscapeTap:\(anyShortcutUsesEscape && SwitcherSession.isActive)" }
            DispatchQueue.main.async { reEnableTapIfNeeded() }
            return Unmanaged.passUnretained(cgEvent)
        default:
            return Unmanaged.passUnretained(cgEvent)
        }
    }

    // Carbon delivers hotkeys on main. Expiring before it gets a turn can lose a press during a stall.
    private static func forgetIfNeverReported(_ keySequence: UInt64) {
        DispatchQueue.main.async {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                expireSwitchPress(keySequence)
            }
        }
    }

    static func applyHotkeys(_ changes: ShortcutChanges) {
        guard changes.removed.contains(where: { $0.scope == .global }) ||
              changes.added.contains(where: { $0.scope == .global }) else { return }
        for old in changes.removed where old.scope == .global {
            unregisterHotKeyIfNeeded(old.id, old.shortcut)
        }
        for binding in changes.added where binding.scope == .global {
            addGlobalHandlerIfNeeded(binding.shortcut)
            if !globalShortcutsAreDisabled { registerHotKeyIfNeeded(binding.id, binding.shortcut) }
        }
        removeHandlerIfNeeded()
        let triggers = ControlsTab.shortcuts.values.compactMap { binding -> ModifierReleaseLog.Chord? in
            guard case .trigger = binding.role else { return nil }
            return chord(binding)
        }
        ModifierReleaseLog.setSwitchingChords(Set(triggers))
    }

    private static func claimSwitchPress(_ globalId: Int) -> ModifierReleaseLog.SwitchPress? {
        guard let controlId = KeyboardEventsTestable.globalShortcutNames[safe: globalId],
              let control = ControlsTab.shortcuts[controlId], case .trigger(let slot) = control.role,
              let hold = ControlsTab.shortcuts[slot.key(.holdShortcut)]
        else { return nil }
        return ModifierReleaseLog.claimPress(chord(control), holdModifiers: hold.shortcut.carbonModifierFlags)
    }

    private static func chord(_ shortcut: ATShortcut) -> ModifierReleaseLog.Chord {
        ModifierReleaseLog.Chord(keyCode: shortcut.shortcut.carbonKeyCode,
                                 modifiers: shortcut.shortcut.carbonModifierFlags)
    }

    static func toggleGlobalShortcuts(_ shouldDisable: Bool) {
        if shouldDisable != globalShortcutsAreDisabled {
            let fn = shouldDisable ? unregisterHotKeyIfNeeded : registerHotKeyIfNeeded
            for shortcutId in KeyboardEventsTestable.globalShortcutsIds.keys {
                if let shortcut = ControlsTab.shortcuts[shortcutId]?.shortcut {
                    fn(shortcutId, shortcut)
                }
            }
            Logger.info { "disabled:\(shouldDisable)" }
            globalShortcutsAreDisabled = shouldDisable
            ModifierReleaseLog.reset()
        }
    }

    static func reEnableTapIfNeeded() {
        if let eventTap, !CGEvent.tapIsEnabled(tap: eventTap) {
            CGEvent.tapEnable(tap: eventTap, enable: true)
            ModifierReleaseLog.reset()
            Logger.warning { "input tap was disabled; re-enabled" }
        }
        updateEscapeAbsorptionTap()
    }

    // Querying the tap first costs an extra synchronous event-server round trip.
    static func enableEscapeAbsorptionForSession() {
        guard anyShortcutUsesEscape, let escapeEventTap else { return }
        CGEvent.tapEnable(tap: escapeEventTap, enable: true)
    }

    static func updateEscapeAbsorptionTap() {
        guard let escapeEventTap else { return }
        let shouldEnable = anyShortcutUsesEscape && SwitcherSession.isActive
        if CGEvent.tapIsEnabled(tap: escapeEventTap) != shouldEnable {
            CGEvent.tapEnable(tap: escapeEventTap, enable: shouldEnable)
            Logger.debug { "escape tap enabled:\(shouldEnable) usesEscape:\(anyShortcutUsesEscape) sessionActive:\(SwitcherSession.isActive)" }
        }
    }

    static func addEventHandlers() {
        addLocalMonitorForKeyDownAndKeyUp()
        addCgEventTap()
    }

    private static func unregisterHotKeyIfNeeded(_ controlId: String, _ shortcut: Shortcut) {
        if shortcut.keyCode != .none {
            let key = shortcut.carbonKeyCode
            let mods = shortcut.carbonModifierFlags
            if let ref = eventHotKeyRefs[controlId] {
                let status = UnregisterEventHotKey(ref)
                if status == noErr {
                    Logger.debug { "unregistered \(controlId) keyCode:\(key) modifiers:\(mods)" }
                } else {
                    Logger.error { "UnregisterEventHotKey failed for \(controlId) keyCode:\(key) modifiers:\(mods) status:\(status)" }
                }
                eventHotKeyRefs[controlId] = nil
            }
        }
    }

    private static func registerHotKeyIfNeeded(_ controlId: String, _ shortcut: Shortcut) {
        guard !StartupRecovery.isRecovering else { return }
        if shortcut.keyCode != .none {
            guard let id = KeyboardEventsTestable.globalShortcutsIds[controlId] else { return }
            let hotkeyId = EventHotKeyID(signature: KeyboardEventsTestable.signature, id: UInt32(id))
            let key = shortcut.carbonKeyCode
            let mods = shortcut.carbonModifierFlags
            let options = UInt32(kEventHotKeyNoOptions)
            var shortcutsReference: EventHotKeyRef?
            let status = RegisterEventHotKey(key, mods, hotkeyId, shortcutEventTarget, options, &shortcutsReference)
            if status == noErr {
                Logger.debug { "registered \(controlId) keyCode:\(key) modifiers:\(mods)" }
            } else {
                Logger.error { "RegisterEventHotKey failed for \(controlId) keyCode:\(key) modifiers:\(mods) status:\(status)" }
            }
            if status == noErr, let reference = shortcutsReference {
                eventHotKeyRefs[controlId] = reference
            }
        }
    }

    private static func addLocalMonitorForKeyDownAndKeyUp() {
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { (event: NSEvent) in
            if DismissalInput.discard(event) { return nil }
            let keyCode = event.type == .keyDown ? UInt32(event.keyCode) : nil
            let isARepeat = event.type == .keyDown ? event.isARepeat : false
            let shouldAbsorbEvent = handleKeyboardEvent(nil, nil, keyCode, event.modifierFlags, isARepeat, event)
            // A key can settle a delayed hold release and close the switcher before this monitor returns it.
            if DismissalInput.discard(event) { return nil }
            return shouldAbsorbEvent ? nil : event
        }
    }

    private static func addCgEventTap() {
        // Secure Input filters keyDown on both tap locations while flagsChanged still arrives.
        var observed: [CGEventType] = [.flagsChanged, .keyDown]
        #if DEBUG
        if traceTab { observed.append(.keyUp) }
        #endif
        eventTap = CGEvent.createRequiredTap(.keyboard,
            eventsOfInterest: observed.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) },
            callback: inputEventHandler)
        guard eventTap != nil else { return }
        #if DEBUG
        if traceTab { Logger.debug { "QA-TAB ready" } }
        #endif
        escapeEventTap = CGEvent.createRequiredTap(.escape,
            eventsOfInterest: KeyboardEventsTestable.escapeTapMask, callback: escapeEventHandler)
        updateEscapeAbsorptionTap()
    }

    private static func addGlobalHandlerIfNeeded(_ shortcut: Shortcut) {
        guard shortcut.keyCode != .none, hotKeyHandler == nil else { return }
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType($0))
        }
        let status = InstallEventHandler(shortcutEventTarget, { _, event, _ in
            guard let event = event else { return OSStatus(eventNotHandledErr) }
            var hotkey = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &hotkey)
            guard status == noErr, let id = KeyboardEventsTestable.hotkeyID(hotkey) else { return OSStatus(eventNotHandledErr) }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            #if DEBUG
            KeyboardEvents.traceTabDelivery(id, down: pressed)
            #endif
            if pressed {
                KeyboardEventsTestable.receiveHotkey(id, .down) { KeyboardEvents.claimSwitchPress(id) }
            } else {
                KeyboardEventsTestable.receiveHotkey(id, .up)
            }
            return noErr
        }, events.count, &events, nil, &hotKeyHandler)
        if status != noErr { Logger.error { "Hotkey handler registration failed \(status)" } }
    }

    private static func removeHandlerIfNeeded() {
        guard let handler = hotKeyHandler,
              !ControlsTab.shortcuts.values.contains(where: { $0.scope == .global && $0.shortcut.keyCode != .none }) else { return }
        if RemoveEventHandler(handler) == noErr { hotKeyHandler = nil }
    }
}
