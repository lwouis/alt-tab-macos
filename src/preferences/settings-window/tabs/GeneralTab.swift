import Cocoa
import Sparkle
import UniformTypeIdentifiers

final class GeneralTab {
    private struct Controls {
        let icon: NSPopUpButton
        let showIcon: Switch
        let updates: NSPopUpButton
        let reports: NSPopUpButton
    }

    private static var controls: Controls?

    static func initTab() -> NSView {
        let startAtLogin = TableGroupView.Row(leftTitle: NSLocalizedString("Start at login", comment: ""),
            rightViews: [LabelAndControl.makeSwitch("startAtLogin")])
        let icon = makeMenubarIconDropdown()
        let showIcon = LabelAndControl.makeSwitch("menubarIconShown")
        let menubarIcon = TableGroupView.Row(leftTitle: NSLocalizedString("Menubar icon", comment: ""),
            rightViews: [icon, showIcon])
        let language = TableGroupView.Row(leftTitle: NSLocalizedString("Language", comment: ""),
            rightViews: [LabelAndControl.makeDropdown("language", LanguagePreference.allCases, extraAction: setLanguageCallback)])
        let updates = LabelAndControl.makeDropdown("updatePolicy", UpdatePolicyPreference.allCases)
        let checkForUpdates = NSButton(title: NSLocalizedString("Check for updates now…", comment: ""), target: nil, action: nil)
        checkForUpdates.onAction = { control in checkForUpdatesNow(control) }
        let reports = LabelAndControl.makeDropdown("crashPolicy", CrashPolicyPreference.allCases)
        let crashPolicy = TableGroupView.Row(leftTitle: NSLocalizedString("Crash reports policy", comment: ""),
            rightViews: [reports])
        let captureWindowsInBackground = TableGroupView.Row(leftTitle: NSLocalizedString("Capture windows in the background", comment: ""),
            subTitle: NSLocalizedString("When disabled, avoids the macOS purple screen-recording indicator, and avoids flickers when playing DRM video. Thumbnails will be less up-to-date.", comment: ""),
            rightViews: [LabelAndControl.makeSwitch("captureWindowsInBackground")])
        let table = TableGroupView(width: SettingsWindow.contentWidth)
        table.addRow(startAtLogin)
        table.addRow(menubarIcon)
        table.addRow(captureWindowsInBackground)
        table.addNewTable()
        table.addRow(language)
        table.addNewTable()
        table.addRow(leftViews: [TableGroupView.makeText(NSLocalizedString("Updates policy", comment: ""))],
            rightViews: [updates],
            secondaryViews: [checkForUpdates],
            secondaryViewsAlignment: .right,
            secondaryViewsTopGap: 8)
        table.addRow(crashPolicy)
        let exportButton = NSButton(title: NSLocalizedString("Export settings…", comment: ""), target: nil, action: nil)
        exportButton.onAction = { _ in exportSettings() }
        let importButton = NSButton(title: NSLocalizedString("Import settings…", comment: ""), target: nil, action: nil)
        importButton.onAction = { _ in importSettings() }
        let resetButton = NSButton(title: NSLocalizedString("Reset settings and restart", comment: "") + "…", target: nil, action: nil)
        resetButton.bezelStyle = .rounded
        resetButton.hasDestructiveAction = true
        resetButton.onAction = { _ in resetPreferences() }
        let tools = StackView([exportButton, importButton, resetButton], .horizontal)
        controls = Controls(icon: icon, showIcon: showIcon, updates: updates, reports: reports)
        return TableGroupSetView(originalViews: [table, tools], padding: 0, bottomPadding: 0)
    }

    private static func makeMenubarIconDropdown() -> NSPopUpButton {
        let dropdown = PopupButtonLikeSystemSettings()
        dropdown.identifier = NSUserInterfaceItemIdentifier("menubarIcon")
        for icon in MenubarIconPreference.displayOrder {
            dropdown.addItem(withTitle: icon.localizedString)
            guard let item = dropdown.lastItem else { continue }
            item.tag = icon.rawValue
            item.image = icon.image()
        }
        if let cell = dropdown.cell as? NSPopUpButtonCell {
            cell.bezelStyle = .regularSquare
            cell.arrowPosition = .arrowAtBottom
            cell.imagePosition = .imageOnly
        }
        dropdown.selectItem(withTag: Preferences.menubarIcon.rawValue)
        dropdown.onAction = { control in
            guard let item = (control as? NSPopUpButton)?.selectedItem,
                  let icon = MenubarIconPreference(rawValue: item.tag), icon != Preferences.menubarIcon else { return }
            Preferences.set("menubarIcon", String(icon.rawValue))
        }
        SettingsSearchIndex.registerTarget(for: dropdown, SettingsWindow.highlightTarget(dropdown))
        return dropdown
    }

    static func cleanup() { controls = nil }

    static func refreshControlsFromPreferences() {
        guard let controls else { return }
        let visible = Preferences.menubarIconShown
        controls.icon.selectItem(withTag: Preferences.menubarIcon.rawValue)
        controls.icon.isEnabled = visible
        controls.showIcon.setSilently(visible ? .on : .off)
        controls.updates.selectItem(at: Preferences.updatePolicy.index)
        controls.reports.selectItem(at: Preferences.crashPolicy.index)
    }

    @objc static func resetPreferences() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = ""
        alert.informativeText = NSLocalizedString("You can’t undo this action.", comment: "")
        let cancelButton = alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        cancelButton.keyEquivalent = "\u{1b}" // Escape
        let resetButton = alert.addButton(withTitle: NSLocalizedString("Reset settings and restart", comment: ""))
        resetButton.hasDestructiveAction = true
        alert.present(attachedTo: SettingsWindow.shared) {
            guard $0 == .alertSecondButtonReturn else { return }
            Preferences.resetAll()
            App.restart()
        }
    }

    @objc static func checkForUpdatesNow(_ sender: Any?) {
        // The updater is lazy-started 30s after launch; if the user presses this button before
        // then, defensively start it first (idempotent — second call is a no-op).
        App.updaterController?.startUpdater()
        App.updaterController?.checkForUpdates(sender)
    }

    private static func exportSettings() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(App.bundleIdentifier).plist"
        panel.allowedContentTypes = [.propertyList]
        presentPanel(panel) { NSDictionary(dictionary: Preferences.store.exportSettings).write(to: $0, atomically: true) }
    }

    private static func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.propertyList]
        panel.allowsMultipleSelection = false
        presentPanel(panel) { importSettings(from: $0) }
    }

    private static func importSettings(from url: URL) {
        guard let dict = NSDictionary(contentsOf: url) as? [String: Any], Preferences.importSettings(dict) else {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = NSLocalizedString("Failed to import settings", comment: "")
            alert.present(attachedTo: SettingsWindow.shared) { _ in }
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("Settings imported", comment: "")
        alert.informativeText = NSLocalizedString("The application needs to restart to apply the imported settings.", comment: "")
        alert.addButton(withTitle: NSLocalizedString("Restart Now", comment: ""))
        let laterButton = alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
        laterButton.keyEquivalent = "\u{1b}" // Escape
        alert.present(attachedTo: SettingsWindow.shared) {
            if $0 == .alertFirstButtonReturn { App.restart() }
        }
    }

    // AppKit needs a run-loop turn to detach the panel before another sheet can attach.
    private static func presentPanel(_ panel: NSSavePanel, _ onChoice: @escaping (URL) -> Void) {
        let handle = { (response: NSApplication.ModalResponse) in
            guard response == .OK, let url = panel.url else { return }
            DispatchQueue.main.async { onChoice(url) }
        }
        guard let settings = SettingsWindow.shared, settings.isVisible else { return handle(panel.runModal()) }
        panel.beginSheetModal(for: settings, completionHandler: handle)
    }

    // periphery:ignore:parameters sender - LabelAndControl callback signature
    static func setLanguageCallback(_ sender: NSControl) {
        Preferences.language.applyToAppleLanguages()
        // Inform the user that the app needs to restart to apply the language change
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("Language Change", comment: "")
        alert.informativeText = NSLocalizedString("The application needs to restart to apply the language change.", comment: "")
        alert.addButton(withTitle: NSLocalizedString("Restart Now", comment: ""))
        let laterButton = alert.addButton(withTitle: NSLocalizedString("Later", comment: ""))
        laterButton.keyEquivalent = "\u{1b}" // Escape
        alert.present(attachedTo: SettingsWindow.shared) {
            if $0 == .alertFirstButtonReturn { App.restart() }
        }
    }
}
