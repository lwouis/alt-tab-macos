import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder

class CustomRecorderControl: RecorderControl {
    static let allowedModifiers = NSEvent.ModifierFlags(arrayLiteral: [.command, .control, .option, .shift])
    private var clearable = false

    convenience init(_ shortcut: Shortcut?, _ clearable: Bool, _ id: String) {
        self.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        self.clearable = clearable
        identifier = NSUserInterfaceItemIdentifier(id)
        delegate = self
        allowsEscapeToCancelRecording = false
        allowsDeleteToClearShortcutAndEndRecording = false
        allowsModifierFlagsOnlyShortcut = true
        restrictModifiers([])
        objectValue = shortcut
        addOrUpdateConstraint(widthAnchor, 100)
    }

    override func drawClearButton(_ aDirtyRect: NSRect) {
        if clearable {
            super.drawClearButton(aDirtyRect)
        }
    }

    override func clearAndEndRecording() {
        if clearable {
            super.clearAndEndRecording()
        }
    }

    // Before a window is attached, ShortcutRecorder can set a NaN label width. Catch inside both hooks so macOS 26 completes the constraint pass instead of terminating.
    override func updateActiveConstraints() {
        ObjCExceptionCatcher.catching { super.updateActiveConstraints() }
    }

    override func updateLabelConstraints() {
        ObjCExceptionCatcher.catching { super.updateLabelConstraints() }
    }

    func restrictModifiers(_ restrictedModifiers: NSEvent.ModifierFlags) {
        set(allowedModifierFlags: CustomRecorderControl.allowedModifiers.subtracting(restrictedModifiers), requiredModifierFlags: [], allowsEmptyModifierFlags: true)
    }

    private func reservedMessage(_ labels: String) -> String {
        return String(format: NSLocalizedString("macOS reserves ⌘⌥⎋, ⌘⌥⇧⎋, and ⌘⌥⇧⌃⎋ for Force Quit and they cannot be unbound. AltTab cannot use them.\n\nYour change would assign one of these to: %@.", comment: ""), labels)
    }

    private func conflictMessage(_ labels: [String]) -> String {
        let list = labels.count == 1 ? labels[0] : "\n" + labels.map { "• " + $0 }.joined(separator: "\n")
        return String(format: NSLocalizedString("Shortcut already assigned to: %@", comment: ""), ControlsTab.nonBreaking(list))
    }

    private func rejectEdit(_ ids: [String], _ reserved: [String]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Conflicting shortcut", comment: "")
        var messages = [String]()
        let actions = reserved.compactMap(ControlsTab.conflictLabel)
        if !actions.isEmpty { messages.append(reservedMessage(actions.joined(separator: ", "))) }
        let conflicts = ids.compactMap(ControlsTab.conflictLabel)
        if !conflicts.isEmpty { messages.append(conflictMessage(conflicts)) }
        alert.informativeText = messages.joined(separator: "\n\n")
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "")).keyEquivalent = "\u{1b}"
        _ = alert.runAttached(to: window)
        return false
    }

    private func resolveConflicts(_ ids: [String], for candidate: Shortcut, id: String) -> Bool {
        let labels = ids.compactMap(ControlsTab.conflictLabel)
        guard labels.count == ids.count else { return false }
        let message = conflictMessage(labels)
        guard ControlsTab.confirmUnassigningConflict(message, in: window) else { return false }
        return apply(candidate, to: id, clearing: ids, confirmed: .conflicts(ids))
    }

    private func apply(_ candidate: Shortcut, to id: String, clearing conflicts: [String], confirmed: ShortcutAcceptance) -> Bool {
        guard identifier?.rawValue == id, CustomRecorderControlTestable.isShortcutAcceptable(id, candidate) == confirmed else { return false }
        conflicts.forEach(ControlsTab.unassignShortcut)
        objectValue = candidate
        LabelAndControl.controlWasChanged(self, id)
        return true
    }

    private func alertIfShortcutReservedByMacos(_ candidateShortcut: Shortcut, _ shortcutReservedByMacos: String, id: String) -> Bool {
        guard let label = ControlsTab.conflictLabel(shortcutReservedByMacos) else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Conflicting shortcut", comment: "")
        alert.informativeText = reservedMessage(label)
        alert.addButton(withTitle: NSLocalizedString("Unassign existing shortcut and continue", comment: ""))
        let cancelButton = alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.setAccessibilityFocused(true)
        let userChoice = alert.runAttached(to: window)
        guard userChoice == .alertFirstButtonReturn else { return false }
        return apply(candidateShortcut, to: id, clearing: [shortcutReservedByMacos], confirmed: .reservedByMacos(shortcutUsingEscape: shortcutReservedByMacos))
    }
}

extension CustomRecorderControl: RecorderControlDelegate {
    func recorderControl(_ control: RecorderControl, canRecord shortcut: Shortcut) -> Bool {
        guard let id = control.identifier?.rawValue else { return false }
        switch CustomRecorderControlTestable.isShortcutAcceptable(id, shortcut) {
        case .blocked(let ids, let reserved): return rejectEdit(ids, reserved)
        case .accepted: return true
        case .invalidBinding, .modifiersOnlyButContainsKeycode: return false
        case .conflicts(let ids): return resolveConflicts(ids, for: shortcut, id: id)
        case .reservedByMacos(let s): return alertIfShortcutReservedByMacos(shortcut, s, id: id)
        }
    }
}
