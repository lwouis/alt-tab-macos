import Cocoa
import Sparkle
import UniformTypeIdentifiers

class GeneralTab {
    static var menubarIconDropdown: NSPopUpButton?
    static var menuIconShownToggle: Switch?
    static var updatesPolicyDropdown: NSPopUpButton?
    static var crashPolicyDropdown: NSPopUpButton?
    static var policyLock = false

    static func initTab() -> NSView {
        let startAtLogin = TableGroupView.Row(leftTitle: NSLocalizedString("Start at login", comment: ""),
            rightViews: [LabelAndControl.makeSwitch("startAtLogin")])
        menubarIconDropdown = makeMenubarIconDropdown()
        menuIconShownToggle = LabelAndControl.makeSwitch("menubarIconShown")
        let menubarIcon = TableGroupView.Row(leftTitle: NSLocalizedString("Menubar icon", comment: ""),
            rightViews: [
                menubarIconDropdown!,
                menuIconShownToggle!,
            ])
        let language = TableGroupView.Row(leftTitle: NSLocalizedString("Language", comment: ""),
            rightViews: [LabelAndControl.makeDropdown("language", LanguagePreference.allCases, extraAction: setLanguageCallback)])
        updatesPolicyDropdown = LabelAndControl.makeDropdown("updatePolicy", UpdatePolicyPreference.allCases)
        let checkForUpdates = NSButton(title: NSLocalizedString("Check for updates now…", comment: ""), target: nil, action: nil)
        checkForUpdates.onAction = { control in checkForUpdatesNow(control) }
        crashPolicyDropdown = LabelAndControl.makeDropdown("crashPolicy", CrashPolicyPreference.allCases)
        let crashPolicy = TableGroupView.Row(leftTitle: NSLocalizedString("Crash reports policy", comment: ""),
            rightViews: [crashPolicyDropdown!])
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
            rightViews: [updatesPolicyDropdown!],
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
        let view = TableGroupSetView(originalViews: [table, tools], padding: 0, bottomPadding: 0)
        return view
    }

    private static func makeMenubarIconDropdown() -> NSPopUpButton {
        let dropdown = PopupButtonLikeSystemSettings()
        dropdown.identifier = NSUserInterfaceItemIdentifier("menubarIcon")
        for icon in MenubarIconPreference.displayOrder {
            dropdown.addItem(withTitle: icon.localizedString)
            let item = dropdown.lastItem!
            item.tag = icon.index
            let image = NSImage.initCopy("menubar-\(item.tag)")
            image.isTemplate = icon.isTemplate
            image.size = NSSize(width: 22, height: 22)
            item.image = image
        }
        let cell = dropdown.cell! as! NSPopUpButtonCell
        cell.bezelStyle = .regularSquare
        cell.arrowPosition = .arrowAtBottom
        cell.imagePosition = .imageOnly
        dropdown.selectItem(withTag: Preferences.menubarIcon.index)
        dropdown.onAction = { control in
            guard let item = (control as? NSPopUpButton)?.selectedItem, item.tag != Preferences.menubarIcon.index else { return }
            Preferences.set("menubarIcon", String(item.tag))
        }
        SettingsSearchIndex.registerTarget(SettingsWindow.highlightTarget(dropdown))
        return dropdown
    }

    static func cleanup() {
        menubarIconDropdown = nil
        menuIconShownToggle = nil
        updatesPolicyDropdown = nil
        crashPolicyDropdown = nil
    }

    static func refreshControlsFromPreferences() {
        menubarIconDropdown?.selectItem(withTag: Preferences.menubarIcon.index)
        menubarIconDropdown?.isEnabled = Preferences.menubarIconShown
        updatesPolicyDropdown?.selectItem(at: CachedUserDefaults.intFromMacroPref("updatePolicy", UpdatePolicyPreference.allCases))
        crashPolicyDropdown?.selectItem(at: CachedUserDefaults.intFromMacroPref("crashPolicy", CrashPolicyPreference.allCases))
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
        presentPanel(panel) { NSDictionary(dictionary: Preferences.all).write(to: $0, atomically: true) }
    }

    private static func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.propertyList]
        panel.allowsMultipleSelection = false
        presentPanel(panel) { importSettings(from: $0) }
    }

    private static func importSettings(from url: URL) {
        guard let dict = NSDictionary(contentsOf: url) as? [String: Any] else {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = NSLocalizedString("Failed to import settings", comment: "")
            alert.present(attachedTo: SettingsWindow.shared) { _ in }
            return
        }
        let filtered = dict.filter { Preferences.ownedKeys.contains($0.key) }
        UserDefaults.standard.setPersistentDomain(filtered, forName: App.bundleIdentifier)
        CachedUserDefaults.cache.withLock { $0.removeAll() }
        Preferences.invalidateAllCache()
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

    /// Attached to Settings when it is on screen, like this tab's alerts. The choice is handled on the next turn,
    /// once the panel has left, so an alert that follows can take its place as the sheet.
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
