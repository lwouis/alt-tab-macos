import Cocoa

enum LoginItem {
    private static let launchAgentPlist: NSDictionary = [
        "Label": App.bundleIdentifier,
        "Program": Bundle.main.executablePath ?? "/Applications/\(App.name).app/Contents/MacOS/\(App.name)",
        "RunAtLoad": true,
        "LimitLoadToSessionType": "Aqua",
        // Since macOS 13, this association makes Login Items display the app name instead of the developer’s.
        "AssociatedBundleIdentifiers": App.bundleIdentifier,
        // launchd otherwise throttles CPU and I/O.
        "ProcessType": "Interactive",
        // Coalescing timers can delay key repeats.
        "LegacyTimers": true,
    ]

    static func applyCurrentPreference() {
        var preferenceEnabled = Preferences.startAtLogin
        if (LoginItem.self as AvoidDeprecationWarnings.Type).removeLoginItemIfPresent() && !preferenceEnabled {
            preferenceEnabled = true
            Preferences.set("startAtLogin", "true", false)
        }
        do {
            try writePlistToDisk(preferenceEnabled)
        } catch let error {
            Logger.error { "Failed to write plist file to disk. error:\(error)" }
        }
    }

    private static func writePlistToDisk(_ enabled: Bool) throws {
        var launchAgentsPath = (try? FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: false)) ?? URL(fileURLWithPath: "~/Library", isDirectory: true)
        launchAgentsPath.appendPathComponent("LaunchAgents", isDirectory: true)
        if !FileManager.default.fileExists(atPath: launchAgentsPath.path) {
            try FileManager.default.createDirectory(at: launchAgentsPath, withIntermediateDirectories: false)
            Logger.debug { launchAgentsPath.absoluteString + " created" }
        }
        launchAgentsPath.appendPathComponent("\(App.bundleIdentifier).plist", isDirectory: false)
        if enabled {
            let data = try PropertyListSerialization.data(fromPropertyList: launchAgentPlist, format: .xml, options: 0)
            try data.write(to: launchAgentsPath, options: [.atomic])
            Logger.debug { launchAgentsPath.absoluteString + " written" }
        } else if FileManager.default.fileExists(atPath: launchAgentsPath.path) {
            try FileManager.default.removeItem(at: launchAgentsPath)
            Logger.debug { launchAgentsPath.absoluteString + " removed" }
        }
    }

    @available(OSX, deprecated: 10.11)
    fileprivate static func removeLoginItemIfPresent() -> Bool {
        var removed = false
        if let key = SystemString.loginItems.value, let loginItems = LSSharedFileListCreate(nil, key, nil)?.takeRetainedValue(),
           let loginItemsSnapshot = LSSharedFileListCopySnapshot(loginItems, nil)?.takeRetainedValue() as? [LSSharedFileListItem] {
            let appUrl = URL(fileURLWithPath: Bundle.main.bundlePath)
            // resolve without mounting: a login item's bookmark can point to an SMB share, and the
            // default flags (0) mount it synchronously, freezing the main thread on a dead/stale
            // server (#5773). We only read lastPathComponent below, which needs no mount.
            let flags = LSSharedFileListResolutionFlags(kLSSharedFileListNoUserInteraction | kLSSharedFileListDoNotMountVolumes)
            for item in loginItemsSnapshot {
                let itemUrl = LSSharedFileListItemCopyResolvedURL(item, flags, nil)?.takeRetainedValue() as? URL
                if itemUrl?.lastPathComponent == appUrl.lastPathComponent {
                    LSSharedFileListItemRemove(loginItems, item)
                    removed = true
                }
            }
        }
        return removed
    }
}

fileprivate protocol AvoidDeprecationWarnings {
    static func removeLoginItemIfPresent() -> Bool
}

extension LoginItem: AvoidDeprecationWarnings {}
