import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder

extension LocalShortcut {
    var label: String {
        switch self {
        case .focusWindowShortcut: NSLocalizedString("Focus selected window", comment: "")
        case .previousWindowShortcut: NSLocalizedString("Select previous window", comment: "")
        case .cancelShortcut: NSLocalizedString("Cancel", comment: "")
        case .searchShortcut: NSLocalizedString("Search", comment: "")
        case .closeWindowShortcut: NSLocalizedString("Close window", comment: "")
        case .minDeminWindowShortcut: NSLocalizedString("Minimize/Deminimize window", comment: "")
        case .toggleFullscreenWindowShortcut: NSLocalizedString("Fullscreen/Defullscreen window", comment: "")
        case .quitAppShortcut: NSLocalizedString("Quit app", comment: "")
        case .hideShowAppShortcut: NSLocalizedString("Hide/Show app", comment: "")
        }
    }
}

class ControlsTab {

    private(set) static var shortcuts = [String: ATShortcut]()

    static var shortcutControls = [String: (CustomRecorderControl, String)]()

    private static let shortcutSidebarWidth = CGFloat(180)
    private static let sidebarRowHeight = CGFloat(52)
    private static let sidebarHorizontalPadding = TableGroupView.padding
    private static let shortcutEditorTopBottomPadding = TableGroupView.padding
    private static let shortcutEditorRightPadding = TableGroupView.padding
    private static var shortcutEditorWidth: CGFloat { SettingsWindow.contentWidth - shortcutSidebarWidth - 1 }
    static var shortcutEditorContentWidth: CGFloat { shortcutEditorWidth - shortcutEditorRightPadding }
    private static var editor: ShortcutEditor?
    private static var selected = SwitcherProfile.keyboard(.first)
    private static var shortcutRowsStackView: NSStackView?
    private static var shortcutRows = [SidebarListRow]()
    private static var gestureSidebarRow: SidebarListRow?
    private static var shortcutCountButtons: NSSegmentedControl?
    private static var shortcutRowsScrollView: NSScrollView?
    private static var shortcutRowsScrollObserver: NSObjectProtocol?
    private static var proLockObserver: NSObjectProtocol?

    static func initializePreferencesDependentState() {
        applyActiveShortcutPreferences()
        apply(ShortcutChanges(replacing: Preferences.staticShortcutKeys, in: shortcuts, with: Preferences.shortcut))
        NavigationKeys.allCases.forEach(applyNavigationPreference)
    }

    static func initTab(_ window: SettingsWindow) -> NSView {
        let editor = ShortcutEditor(width: shortcutEditorContentWidth, gestureTrigger: makeGestureTrigger())
        Self.editor = editor
        let shortcutsView = makeSidebarEditorContainer(sidebar: makeShortcutSidebar(), editor: makeEditorPane(editor))
        let tools = StackView([window.sheetButton(.additional), window.sheetButton(.shortcuts)], .horizontal)
        let view = TableGroupSetView(originalViews: [shortcutsView], toolsViews: [tools], padding: 0, bottomPadding: 0, othersAlignment: .leading, toolsAlignment: .trailing)

        refreshShortcutUi()

        if proLockObserver == nil {
            proLockObserver = NotificationCenter.default.observeOnMain(ProTransitionManager.proLockStateDidChangeNotification) {
                refreshShortcutUi()
            }
        }
        return view
    }

    static func cleanup() {
        NotificationCenter.default.removeObserver(&proLockObserver)
        NotificationCenter.default.removeObserver(&shortcutRowsScrollObserver)
        shortcutControls.removeAll()
        shortcutRows.removeAll()
        editor = nil
        shortcutRowsStackView = nil
        gestureSidebarRow = nil
        shortcutCountButtons = nil
        shortcutRowsScrollView = nil
    }

    static func preferenceChanged(_ key: String) {
        switch key {
        case "shortcutCount":
            applyActiveShortcutPreferences()
            refreshShortcutUi()
        case "nextWindowGesture":
            refreshGestureRow()
            SettingsWindow.shared?.refreshSectionSearchContent(.controls)
        case let k where ShortcutSlot.bindings[k] != nil:
            applyActiveShortcutPreferences()
            if let slot = ShortcutSlot.bindings[k] {
                if slot.profile == selected { editor?.bind(to: selected) }
                refreshShortcutRowContent(forIndex: slot.rawValue)
                SettingsWindow.shared?.refreshSectionSearchContent(.controls)
            }
        case let k where Preferences.staticShortcutKeys.contains(k):
            apply(ShortcutChanges(replacing: [k], in: shortcuts, with: Preferences.shortcut))
        case let k where AppearanceOverride(rawValue: k) != nil || AppearanceOverride.keys.contains(k):
            editor?.refreshAppearance()
            AppearanceTab.refreshAllOverrideInfoLabels()
        default:
            if let group = NavigationKeys(rawValue: key) { applyNavigationPreference(group) }
        }
    }

    static func inputSourceChanged() {
        refreshShortcutRows()
        refreshShortcutControlsDisplay()
    }

    static func selectShortcutAndShowAppearance(_ index: Int) {
        selectShortcut(index)
        editor?.showAppearanceSegment()
    }

    private static func makeEditorPane(_ editor: ShortcutEditor) -> NSView {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pane.widthAnchor.constraint(equalToConstant: shortcutEditorWidth).isActive = true
        let editorsStack = editor.view
        editorsStack.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(editorsStack)
        NSLayoutConstraint.activate([
            editorsStack.topAnchor.constraint(equalTo: pane.topAnchor, constant: shortcutEditorTopBottomPadding),
            editorsStack.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            editorsStack.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -shortcutEditorRightPadding),
            editorsStack.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -shortcutEditorTopBottomPadding),
        ])
        return pane
    }

    private static func makeShortcutSidebar() -> NSView {
        let sidebar = NSView()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.widthAnchor.constraint(equalToConstant: shortcutSidebarWidth).isActive = true
        let listContainer = NSView()
        listContainer.translatesAutoresizingMaskIntoConstraints = false
        let shortcutsSection = SidebarListContainer()
        let list = makeSidebarRowsList()
        let rows = list.rows
        let rowsScrollView = list.scrollView
        shortcutRowsStackView = rows
        shortcutRows.removeAll()
        shortcutRowsScrollView = rowsScrollView
        shortcutRowsScrollObserver = observeSidebarListScroll(rowsScrollView, replacing: shortcutRowsScrollObserver) {
            syncShortcutSidebarHoverState()
        }
        let gestureSeparator = sidebarSeparatorView()
        let gestureRow = SidebarListRow()
        gestureRow.onClick = { _, _ in selectGesture() }
        gestureRow.onMouseEntered = { _, view in setHoveredShortcutRow(view as? SidebarListRow) }
        gestureRow.onMouseExited = { _, _ in setHoveredShortcutRow(nil) }
        gestureSidebarRow = gestureRow
        listContainer.addSubview(shortcutsSection)
        shortcutsSection.addSubview(rowsScrollView)
        shortcutsSection.addSubview(gestureSeparator)
        shortcutsSection.addSubview(gestureRow)
        let plus = NSImage.fromSymbol(.plus, pointSize: 11)
        let minus = NSImage.fromSymbol(.minus, pointSize: 11)
        let countButtons = NSSegmentedControl(images: [plus, minus], trackingMode: .momentary, target: self, action: #selector(updateShortcutCount(_:)))
        countButtons.translatesAutoresizingMaskIntoConstraints = false
        countButtons.segmentStyle = .rounded
        countButtons.setWidth(28, forSegment: 0)
        countButtons.setWidth(28, forSegment: 1)
        shortcutCountButtons = countButtons
        let buttonsRow = NSStackView(views: [countButtons])
        buttonsRow.orientation = .horizontal
        buttonsRow.alignment = .leading
        buttonsRow.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(listContainer)
        listContainer.addSubview(buttonsRow)
        NSLayoutConstraint.activate([
            listContainer.topAnchor.constraint(equalTo: sidebar.topAnchor),
            listContainer.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            listContainer.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            listContainer.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            shortcutsSection.topAnchor.constraint(equalTo: listContainer.topAnchor, constant: TableGroupView.padding),
            shortcutsSection.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: sidebarHorizontalPadding),
            shortcutsSection.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -sidebarHorizontalPadding),
            shortcutsSection.bottomAnchor.constraint(equalTo: buttonsRow.topAnchor, constant: -TableGroupView.padding),
            rowsScrollView.topAnchor.constraint(equalTo: shortcutsSection.topAnchor),
            rowsScrollView.leadingAnchor.constraint(equalTo: shortcutsSection.leadingAnchor),
            rowsScrollView.trailingAnchor.constraint(equalTo: shortcutsSection.trailingAnchor),
            rowsScrollView.bottomAnchor.constraint(equalTo: gestureSeparator.topAnchor),
            gestureSeparator.leadingAnchor.constraint(equalTo: shortcutsSection.leadingAnchor),
            gestureSeparator.trailingAnchor.constraint(equalTo: shortcutsSection.trailingAnchor),
            gestureSeparator.heightAnchor.constraint(equalToConstant: TableGroupView.borderWidth),
            gestureSeparator.bottomAnchor.constraint(equalTo: gestureRow.topAnchor),
            gestureRow.leadingAnchor.constraint(equalTo: shortcutsSection.leadingAnchor),
            gestureRow.trailingAnchor.constraint(equalTo: shortcutsSection.trailingAnchor),
            gestureRow.heightAnchor.constraint(equalToConstant: sidebarRowHeight),
            gestureRow.bottomAnchor.constraint(equalTo: shortcutsSection.bottomAnchor),
            buttonsRow.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: sidebarHorizontalPadding),
            buttonsRow.trailingAnchor.constraint(lessThanOrEqualTo: listContainer.trailingAnchor, constant: -sidebarHorizontalPadding),
            buttonsRow.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor, constant: -TableGroupView.padding),
        ])
        refreshGestureRow()
        return sidebar
    }

    private static func makeGestureTrigger() -> NSView {
        let message = NSLocalizedString("You may need to disable some conflicting system gestures", comment: "")
        let openTrackpad = NSButton(title: NSLocalizedString("Open Trackpad Settings…", comment: ""), target: self, action: #selector(openSystemGestures(_:)))
        let infoBtn = LabelAndControl.makeInfoButton(searchableTooltipTexts: [message], onMouseEntered: { event, view in
            Popover.shared.show(event: event, positioningView: view, message: message, extraView: openTrackpad)
        })
        let gestureDropdown = LabelAndControl.makeDropdown("nextWindowGesture", GesturePreference.allCases)
        let triggerContent = NSStackView()
        triggerContent.orientation = .horizontal
        triggerContent.alignment = .centerY
        triggerContent.setViews([gestureDropdown], in: .trailing)
        triggerContent.setViews([infoBtn], in: .leading)
        triggerContent.heightAnchor.constraint(equalToConstant: ShortcutEditor.triggerRowContentHeight).isActive = true

        let width = shortcutEditorContentWidth
        let triggerTable = TableGroupView(width: width)
        triggerTable.addRow(TableGroupView.Row(leftTitle: ShortcutEditor.triggerLabel, rightViews: [triggerContent]))

        return triggerTable
    }

    private static func refreshShortcutUi() {
        if case .keyboard(let slot) = selected, slot.rawValue >= Preferences.shortcutCount,
           let last = ShortcutSlot(rawValue: Preferences.shortcutCount - 1) {
            selected = last.profile
        }
        refreshShortcutRows()
        refreshGestureRow()
        refreshShortcutSelection()
        refreshShortcutCountButtons()
    }

    private static func refreshShortcutRows() {
        guard let rows = shortcutRowsStackView else { return }
        setHoveredShortcutRow(nil)
        let count = Preferences.shortcutCount
        if shortcutRows.count == count {
            for index in shortcutRows.indices { refreshShortcutRowContent(forIndex: index) }
            syncShortcutSidebarHoverState()
            SettingsWindow.shared?.refreshSectionSearchContent(.controls)
            return
        }
        clearArrangedSubviews(rows)
        while shortcutRows.count < count {
            shortcutRows.append(makeShortcutRow(index: shortcutRows.count))
        }
        if shortcutRows.count > count {
            shortcutRows.removeLast(shortcutRows.count - count)
        }
        for index in 0..<count {
            let row = shortcutRows[index]
            row.setContent(shortcutTitle(index), shortcutSummary(index))
            row.setSelected(index == selected.index && selected != .gesture)
            row.setProBadge(index >= 1)
            rows.addArrangedSubview(row)
            // AppKit removes constraints to the stack when a row is detached, including the width constraint.
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            if index < count - 1 {
                let separator = sidebarSeparatorView()
                rows.addArrangedSubview(separator)
                separator.leadingAnchor.constraint(equalTo: rows.leadingAnchor, constant: TableGroupView.padding).isActive = true
                separator.trailingAnchor.constraint(equalTo: rows.trailingAnchor, constant: -TableGroupView.padding).isActive = true
                separator.heightAnchor.constraint(equalToConstant: TableGroupView.borderWidth).isActive = true
            }
        }
        syncShortcutSidebarHoverState()
        SettingsWindow.shared?.refreshSectionSearchContent(.controls)
    }

    private static func makeShortcutRow(index: Int) -> SidebarListRow {
        let row = SidebarListRow()
        row.onClick = { _, _ in selectShortcut(index) }
        row.onMouseEntered = { _, view in setHoveredShortcutRow(view as? SidebarListRow) }
        row.onMouseExited = { _, _ in setHoveredShortcutRow(nil) }
        row.heightAnchor.constraint(equalToConstant: sidebarRowHeight).isActive = true
        return row
    }

    private static func refreshShortcutSelection() {
        shortcutRows.enumerated().forEach { $1.setSelected($0 == selected.index) }
        gestureSidebarRow?.setSelected(selected == .gesture)
        editor?.bind(to: selected)
    }

    private static func refreshShortcutCountButtons() {
        shortcutCountButtons?.setEnabled(Preferences.shortcutCount < Preferences.maxShortcutCount, forSegment: 0)
        shortcutCountButtons?.setEnabled(Preferences.shortcutCount > Preferences.minShortcutCount && selected != .gesture, forSegment: 1)
    }

    private static func selectShortcut(_ index: Int) {
        guard let slot = ShortcutSlot(rawValue: index), index < Preferences.shortcutCount else { return }
        selected = slot.profile
        refreshShortcutSelection()
        refreshShortcutCountButtons()
    }

    private static func selectGesture() {
        selected = .gesture
        refreshShortcutSelection()
        refreshShortcutCountButtons()
    }

    @objc private static func updateShortcutCount(_ sender: NSSegmentedControl) {
        let segment = sender.selectedSegment
        sender.selectedSegment = -1
        if segment == 0 {
            addShortcutSlot()
        } else if segment == 1 && selected != .gesture {
            removeShortcutSlot()
        }
    }

    private static func addShortcutSlot() {
        guard let slot = ShortcutSlot(rawValue: Preferences.shortcutCount) else { return }
        guard !LicenseManager.shared.isProLocked else {
            UpgradeTab.navigateToUpgradeTab(for: .shortcuts)
            return
        }
        Preferences.store.resetShortcut(slot)
        Preferences.setShortcut(slot.key(.holdShortcut), keyEquivalent: "⌥", false)
        Preferences.setShortcut(slot.key(.nextWindowShortcut), keyEquivalent: "", false)
        Preferences.set(ShortcutFilter.appsToShow.key(slot.rawValue), AppsToShowPreference.all.indexAsString, false)
        selected = slot.profile
        Preferences.set("shortcutCount", String(slot.rawValue + 1))
    }

    private static func removeShortcutSlot() {
        let count = Preferences.shortcutCount
        guard case .keyboard(let slot) = selected,
              let next = Preferences.store.removeShortcut(slot, count: count) else { return }
        if slot == .first { Preferences.forgetFirstShortcutOverrides() }
        selected = next.profile
        Preferences.set("shortcutCount", String(count - 1))
    }

    private static func shortcutTitle(_ index: Int) -> String {
        return NSLocalizedString("Shortcut", comment: "") + " " + String(index + 1)
    }

    private static func shortcutSummary(_ index: Int) -> String {
        guard let slot = ShortcutSlot(rawValue: index) else { return "" }
        let holdShortcut = Preferences.shortcut(slot.key(.holdShortcut))?.keyEquivalent ?? ""
        let nextWindowShortcut = Preferences.shortcut(slot.key(.nextWindowShortcut))?.keyEquivalent ?? ""
        if nextWindowShortcut.isEmpty { return holdShortcut }
        return holdShortcut + " + " + nextWindowShortcut
    }

    static func refreshShortcutRowContent(forIndex index: Int) {
        guard index >= 0, index < shortcutRows.count else { return }
        shortcutRows[index].setContent(shortcutTitle(index), shortcutSummary(index))
    }

    private static func gestureTitle() -> String { NSLocalizedString("Gesture", comment: "") }
    private static func gestureSummary() -> String { Preferences.nextWindowGesture.localizedString }

    private static func refreshGestureRow() {
        guard let gestureSidebarRow else { return }
        gestureSidebarRow.setContent(gestureTitle(), gestureSummary())
        gestureSidebarRow.setSelected(selected == .gesture)
    }

    static func registerSidebarRowsSearchContent() {
        shortcutRows.forEach { $0.registerSearchContent() }
        gestureSidebarRow?.registerSearchContent()
    }

    private static func setHoveredShortcutRow(_ row: SidebarListRow?) {
        shortcutRows.forEach { $0.setHovered($0 === row) }
        if let gestureSidebarRow {
            gestureSidebarRow.setHovered(gestureSidebarRow === row)
        }
    }

    private static func syncShortcutSidebarHoverState() {
        guard let shortcutRowsScrollView else { return }
        setHoveredShortcutRow(sidebarListRowAtCursor(shortcutRowsScrollView))
    }

    private static func clearArrangedSubviews(_ stackView: NSStackView) {
        stackView.arrangedSubviews.forEach {
            stackView.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
    }

    private static func applyActiveShortcutPreferences() {
        apply(.globals(in: shortcuts, count: Preferences.shortcutCount, read: Preferences.shortcut))
    }

    private static func apply(_ changes: ShortcutChanges) {
        guard !changes.removed.isEmpty || !changes.added.isEmpty else { return }
        for previous in changes.removed { KeyRepeatTimer.stopTimerForRepeatingKey(previous.id) }
        changes.apply(to: &shortcuts)
        if let session = SwitcherSession.current {
            let holdKey = session.profile.slot?.key(.holdShortcut)
            if (changes.removed + changes.added).contains(where: { $0.id == holdKey || ModifierReleaseLog.commandsBeforeRelease.contains($0.id) }) {
                ModifierReleaseLog.trackHoldCommands(in: session)
            }
        }
        KeyboardEvents.applyHotkeys(changes)
        KeyboardEvents.updateEscapeBinding(shortcuts.values.contains { $0.shortcut.carbonKeyCode == kVK_Escape })
        KeyboardEvents.updateEscapeAbsorptionTap()
        toggleNativeCommandTabIfNeeded()
    }

    private static func toggleNativeCommandTabIfNeeded() {
        let snapshots = shortcuts.values.map { ShortcutSnapshot(modifiers: $0.shortcut.carbonModifierFlags, keyCode: $0.shortcut.carbonKeyCode) }
        let holdShortcutModifiers: [UInt32] = ShortcutSlot.allCases.prefix(Preferences.shortcutCount).compactMap { slot in
            shortcuts[slot.key(.holdShortcut)]?.shortcut.carbonModifierFlags
        }
        let result = NativeHotkeyResolver.resolve(shortcuts: snapshots, holdShortcutModifiers: holdShortcutModifiers)
        setNativeCommandTabEnabled(false, Array(result.disable))
        setNativeCommandTabEnabled(true, Array(result.enable))
    }

    static func confirmNavigation(_ group: NavigationKeys) -> Bool {
        let conflicts = CustomRecorderControlTestable.navigationConflicts(group)
        guard !conflicts.isEmpty else { return true }
        let labels = conflicts.compactMap(conflictLabel)
        guard labels.count == conflicts.count, SettingsWindow.shared != nil else { return false }
        let message = group == .arrows
            ? NSLocalizedString("Arrow keys already assigned to other actions:\n%@", comment: "")
            : NSLocalizedString("Vim keys already assigned to other actions:\n%@", comment: "")
        guard shouldClearConflictingShortcuts(labels, message) else { return false }
        conflicts.forEach(unassignShortcut)
        return true
    }

    private static func applyNavigationPreference(_ group: NavigationKeys) {
        let requested = group == .arrows ? Preferences.arrowKeysEnabled : Preferences.vimKeysEnabled
        let enabled = requested && CustomRecorderControlTestable.navigationConflicts(group).isEmpty
        if requested && !enabled { Preferences.set(group.rawValue, "false", false) }
        (SettingsWindow.shared?.link(.additional).loaded as? AdditionalControlsSheet)?.syncNavigation(group, enabled)
        let bindings = enabled ? Dictionary(uniqueKeysWithValues: group.bindings.map { ($0.id, $0.shortcut) }) : [:]
        apply(ShortcutChanges(replacing: group.keys.map(\.id), in: shortcuts) { bindings[$0] })
    }

    static func conflictLabel(_ id: String) -> String? {
        if let group = NavigationKeys.group(for: id) {
            return group == .arrows ? NSLocalizedString("Arrow keys", comment: "") : NSLocalizedString("Vim keys", comment: "")
        }
        if let slot = ShortcutSlot.bindings[id] {
            return shortcutTitle(slot.rawValue) + " - " + ShortcutEditor.triggerLabel
        }
        return LocalShortcut(rawValue: id)?.label
    }

    static func unassignShortcut(_ id: String) {
        if let group = NavigationKeys.group(for: id) {
            Preferences.set(group.rawValue, "false")
            return
        }
        guard let keyToClear = ShortcutSlot.bindings[id]?.key(.nextWindowShortcut) ?? LocalShortcut(rawValue: id)?.rawValue else { return }
        Preferences.setShortcut(keyToClear, nil)
        shortcutControls[keyToClear]?.0.objectValue = nil
    }

    private static func shouldClearConflictingShortcuts(_ conflicts: [String], _ messageFormat: String) -> Bool {
        let list = conflicts.map { "• " + $0 }.joined(separator: "\n")
        return confirmUnassigningConflict(String(format: messageFormat, nonBreaking(list)))
    }

    static func confirmUnassigningConflict(_ informativeText: String, in window: NSWindow? = SettingsWindow.shared) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("Conflicting shortcut", comment: "")
        alert.informativeText = informativeText
        alert.addButton(withTitle: NSLocalizedString("Unassign existing shortcut and continue", comment: "")).setAccessibilityFocused(true)
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "")).keyEquivalent = "\u{1b}"
        return alert.runAttached(to: window) == .alertFirstButtonReturn
    }

    static func nonBreaking(_ text: String) -> String {
        text.replacingOccurrences(of: " ", with: "\u{00A0}")
    }

    @objc private static func openSystemGestures(_ sender: NSButton) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension")!)
    }

    private static func refreshShortcutControlsDisplay() {
        shortcutControls.values.forEach {
            $0.0.needsDisplay = true
            $0.0.invalidateIntrinsicContentSize()
        }
    }
}

#if DEBUG
extension ControlsTab {
    static func qaSelect(gesture: Bool, segment: Int) {
        editor?.applySelectedSegment(segment)
        gesture ? selectGesture() : selectShortcut(0)
    }

    static func qaClearHover() {
        setHoveredShortcutRow(nil)
    }
}
#endif
