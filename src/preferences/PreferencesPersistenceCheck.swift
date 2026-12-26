import AppKit

enum PreferencesPersistenceCheck {
    static func suiteNames() -> [String] {
        [App.bundleIdentifier, LicenseManager.defaultsSuiteName, "\(App.bundleIdentifier).usage"]
    }

    static func runInBackground() {
        DispatchQueue.global(qos: .utility).async {
            let paths = suiteNames().map { "\(preferencesDirectory())/\($0).plist" }
            guard let report = PreferencesPersistenceProbe(paths) else { return }
            Logger.warning { "preferences not persisting — symlinked:\(report.symlinkedPaths) unwritable:\(report.unwritablePaths)" }
            DispatchQueue.main.async { showDialog(report) }
        }
    }

    private static func preferencesDirectory() -> String {
        NSHomeDirectory() + "/Library/Preferences"
    }

    private static func showDialog(_ report: PreferencesPersistenceProbe) {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        let (message, paths) = dialogContent(report)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = NSLocalizedString("Your settings reset every time AltTab restarts.", comment: "")
        alert.informativeText = message
        alert.accessoryView = pathLabel(paths)
        alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
        let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.charactersIgnoringModifiers == "\u{1b}" {
                NSApp.stopModal()
                return nil
            }
            return event
        }
        alert.runModal()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }

    private static func dialogContent(_ report: PreferencesPersistenceProbe) -> (message: String, paths: [String]) {
        if !report.symlinkedPaths.isEmpty {
            return (NSLocalizedString("AltTab preferences file is a symlink. macOS doesn’t support symlink for preferences. Please use a valid file instead of a symlink here:", comment: ""), report.symlinkedPaths)
        }
        return (NSLocalizedString("AltTab preferences file isn’t writable by your account. Please fix ownership and permissions of the file here:", comment: ""), report.unwritablePaths)
    }

    private static func pathLabel(_ paths: [String]) -> NSTextField {
        let label = NSTextField(labelWithString: paths.map(abbreviateHome).joined(separator: "\n"))
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 0
        label.isSelectable = true
        label.sizeToFit()
        return label
    }

    private static func abbreviateHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + String(path.dropFirst(home.count)) : path
    }

    #if DEBUG
    static func debugShowDialog(symlinked: Bool) {
        let path = "\(preferencesDirectory())/\(App.bundleIdentifier).plist"
        if let report = PreferencesPersistenceProbe([path], inspect: { _ in .present(symlinked ? .symbolicLink : .unwritable) }) {
            showDialog(report)
        }
    }
    #endif
}
