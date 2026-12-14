import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder

class CustomRecorderControl: RecorderControl {
    static let allowedModifiers = NSEvent.ModifierFlags(arrayLiteral: [.command, .control, .option, .shift])
    var clearable: Bool!
    /// The preference key this recorder edits. Derived from `identifier` (set in `init` and re-aimed
    /// by `TriggerBinding.bind` as the recycled editor switches shortcuts) so it can never drift out
    /// of sync with the key the write path (`controlWasChanged`) and the conflict detector key off.
    var id: String { identifier!.rawValue }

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

    // macOS 26 (Tahoe) stopped swallowing exceptions thrown during AppKit's constraint-update
    // pass: it now routes them through `+[NSApplication _crashOnException:]`, turning a thrown
    // NSException into a hard SIGTRAP. `RecorderControl`'s `updateActiveConstraints` /
    // `updateLabelConstraints` can throw when the control is laid out before it's in a window
    // (e.g. the `mainRow.fittingSize` snapshot in `TableGroupView.setMainRow` while building the
    // Settings window): the alignment guide's frame isn't resolved yet, so `updateLabelConstraints`
    // can compute a non-finite label width, and `-[NSLayoutConstraint setConstant:]` rejects NaN
    // with an NSException. We catch it here, one frame below AppKit's crash-on-exception wrapper,
    // so the worst case is a momentarily mis-sized label instead of a crash. Both calls still
    // return normally, so `RecorderControl.updateConstraints` reaches its `[super updateConstraints]`
    // and the pass completes (no relayout loop). Seen via applicationShouldHandleReopen building
    // the Settings window's Controls tab (TableGroupView.setMainRow -> ShortcutEditor trigger row).
    override func updateActiveConstraints() {
        ObjCExceptionCatcher.catching { super.updateActiveConstraints() }
    }

    override func updateLabelConstraints() {
        ObjCExceptionCatcher.catching { super.updateLabelConstraints() }
    }

    func restrictModifiers(_ restrictedModifiers: NSEvent.ModifierFlags) {
        set(allowedModifierFlags: CustomRecorderControl.allowedModifiers.subtracting(restrictedModifiers), requiredModifierFlags: [], allowsEmptyModifierFlags: true)
    }

    /// How to clear the conflicting shortcut when the user picks "Unassign and continue". Resolved
    /// from the id alone — arrow/vim are toggled off via their checkboxes; everything else is cleared
    /// through `Preferences` by id (so a shortcut that isn't on screen is handled correctly). The
    /// human-readable label shown in the dialog comes separately from `ControlsTab.conflictLabel`.
    private enum ShortcutConflict {
        case arrow
        case vim
        case regular(id: String)

        static func classify(_ id: String) -> ShortcutConflict {
            if ["←", "→", "↑", "↓"].contains(id) { return .arrow }
            if id.starts(with: "vimCycle") { return .vim }
            return .regular(id: id)
        }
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

    private func resolveConflicts(_ ids: [String], for candidate: Shortcut) -> Bool {
        let labels = ids.compactMap(ControlsTab.conflictLabel)
        guard labels.count == ids.count else { return false }
        let message = conflictMessage(labels)
        guard ControlsTab.confirmUnassigningConflict(message, in: window) else { return false }
        ids.forEach { unassign(ShortcutConflict.classify($0)) }
        updateShortcut(self, candidate, self, id)
        return true
    }

    private func unassign(_ conflict: ShortcutConflict) {
        switch conflict {
        case .arrow:
            if let cb = ControlsTab.arrowKeysCheckbox {
                cb.state = .off
                ControlsTab.arrowKeysEnabledCallback(cb)
                LabelAndControl.controlWasChanged(cb, nil)
            } else {
                Preferences.set("arrowKeysEnabled", "false")
            }
        case .vim:
            if let cb = ControlsTab.vimKeysCheckbox {
                cb.state = .off
                ControlsTab.vimKeysEnabledCallback(cb)
                LabelAndControl.controlWasChanged(cb, nil)
            } else {
                Preferences.set("vimKeysEnabled", "false")
            }
        case .regular(let conflictingId):
            ControlsTab.unassignShortcut(conflictingId)
        }
    }

    func updateShortcut(_ control: CustomRecorderControl, _ objectValue: Shortcut?, _ senderControl: NSControl, _ id: String) {
        control.objectValue = objectValue
        LabelAndControl.controlWasChanged(senderControl, id)
        ControlsTab.shortcutChangedCallback(senderControl)
    }

    func alertIfShortcutReservedByMacos(_ candidateShortcut: Shortcut, _ shortcutReservedByMacos: String) -> Bool {
        let label = ControlsTab.conflictLabel(shortcutReservedByMacos) ?? "an unknown action"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Conflicting shortcut", comment: "")
        alert.informativeText = reservedMessage(label)
        alert.addButton(withTitle: NSLocalizedString("Unassign existing shortcut and continue", comment: ""))
        let cancelButton = alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.setAccessibilityFocused(true)
        let userChoice = alert.runAttached(to: window)
        guard userChoice == .alertFirstButtonReturn, id != shortcutReservedByMacos else { return false }
        ControlsTab.unassignShortcut(shortcutReservedByMacos)
        updateShortcut(self, candidateShortcut, self, id)
        return true
    }

    func save() {
        LabelAndControl.controlWasChanged(self, id)
        // shortcutChangedCallback is called automatically here
        // setting objectValue also happens automatically
    }
}

extension CustomRecorderControl: RecorderControlDelegate {
    func recorderControl(_ control: RecorderControl, canRecord shortcut: Shortcut) -> Bool {
        switch CustomRecorderControlTestable.isShortcutAcceptable(id, shortcut) {
        case .blocked(let ids, let reserved): return rejectEdit(ids, reserved)
        case .accepted: save()
        case .modifiersOnlyButContainsKeycode: return false
        case .conflicts(let ids): return resolveConflicts(ids, for: shortcut)
        case .reservedByMacos(let s): return alertIfShortcutReservedByMacos(shortcut, s)
        }
        return true
    }
}

