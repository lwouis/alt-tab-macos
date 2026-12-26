import Cocoa

class PreferencesMigrations {
    static var defaults = UserDefaults.standard
    private(set) static var didUpdate = false

    static func removeCorruptedPreferences() {
        // Crash reports include empty modifier strings on systems upgraded from v5.1.
        for slot in ShortcutSlot.allCases {
            let key = slot.key(.holdShortcut)
            if defaults.string(forKey: key) == "" { defaults.removeObject(forKey: key) }
        }
    }

    static func migratePreferences() {
        let preferencesKey = "preferencesVersion"
        let existingVersion = Self.defaults.string(forKey: preferencesKey)
        didUpdate = isVersionUpgrade(from: existingVersion, to: App.version)
        ProTransitionState.markFreshInstallIfUnknown(existingVersion == nil)
        if let versionInPlist = existingVersion {
            if versionInPlist != "#VERSION#" && versionInPlist.compare(App.version, options: .numeric) != .orderedDescending {
                updateToNewPreferences(versionInPlist)
            }
        }
        Self.defaults.set(App.version, forKey: preferencesKey)
    }

    static func isVersionUpgrade(from previous: String?, to current: String) -> Bool {
        guard let previous, !previous.isEmpty, previous != "#VERSION#", current != "#VERSION#" else { return false }
        return previous.compare(current, options: .numeric) == .orderedAscending
    }

    static func updateToNewPreferences(_ versionInPlist: String, removeLoginItem: @escaping () -> Void = {
        (PreferencesMigrations.self as AvoidDeprecationWarnings.Type).migrateLoginItem()
    }) {
        Logger.debug { "App-version:\(App.version), Plist-version:\(versionInPlist)" }
        for (version, migration) in [
            ("10.13.0", migrateGroupingToPerShortcut),
            ("10.12.0", migrateExceptionsTitleArray),
            ("10.12.0", migrateLanguagePreferenceIndex),
            ("10.2.0", migrateBlacklistToExceptions),
            ("9.0.0", migrateShortcutIndexes),
            ("7.27.0", migrateCursorFollowFocus),
            ("7.26.0", migrateShowWindowlessApps),
            ("7.25.0", migrateHideWindowlessApps),
            ("7.13.1", migrateGestures),
            ("7.8.0", migrateMenubarIconWithNewShownToggle),
            ("7.0.0", migratePreferencesIndexes),
            ("6.43.0", migrateExceptions),
            ("6.28.1", migrateMinMaxWindowsWidthInRow),
            ("6.27.1", removeLoginItem),
            ("6.23.0", migrateShowWindowsFrom),
            ("6.18.1", migrateNextWindowShortcuts),
            ("6.18.1", migrateDropdownsFromTextToIndexes),
            ("6.18.1", migrateMenubarIconFromCheckboxToDropdown),
            ("6.18.1", migrateShowWindowsCheckboxToDropdown),
            ("6.18.1", migrateMaxSizeOnScreenToWidthAndHeight),
        ] {
            if shouldRun(versionInPlist, version) {
                migration()
            }
        }
        if shouldRun(versionInPlist, "10.4.0") { migrateShortcutsFromKeyEquivalents() }
    }

    static func shouldRun(_ versionInPlist: String, _ versionThreshold: String) -> Bool {
        versionInPlist.compare(versionThreshold, options: .numeric) != .orderedDescending
    }

    static func migrateGroupingToPerShortcut() {
        if let old = Self.defaults.string(forKey: "showAppsOrWindows") {
            for profile in SwitcherProfile.allCases {
                let key = profile.key("showAppsOrWindows")
                if Self.defaults.string(forKey: key) == nil {
                    Self.defaults.set(old, forKey: key)
                }
            }
        }
        let oldGlobal = Self.defaults.string(forKey: "showTabsAsWindows")
        let convertedGlobal = oldGlobal.map { $0 == "true" ? "1" : ($0 == "false" ? "0" : $0) }
        for profile in SwitcherProfile.allCases {
            let key = profile.key("showTabsAsWindows")
            if let existing = Self.defaults.string(forKey: key) {
                if existing == "true" || existing == "false" {
                    Self.defaults.set(existing == "true" ? "1" : "0", forKey: key)
                }
            } else if let convertedGlobal {
                Self.defaults.set(convertedGlobal, forKey: key)
            }
        }
    }

    static func migrateShortcutsFromKeyEquivalents() {
        let perShortcutKeys = ShortcutSlot.allCases.flatMap { slot in ShortcutSlot.Binding.allCases.map(slot.key) }
        for key in Preferences.staticShortcutKeys + perShortcutKeys {
            guard let keyEquivalent = Self.defaults.object(forKey: key) as? String else { continue }
            Self.defaults.set(Preferences.shortcutStorage(Preferences.shortcutFromKeyEquivalent(keyEquivalent), keyEquivalent), forKey: key)
        }
    }

    static func migrateBlacklistToExceptions() {
        let oldKey = "blacklist"
        let newKey = "exceptions"
        guard let oldValue = Self.defaults.string(forKey: oldKey) else { return }
        if Self.defaults.string(forKey: newKey) == nil {
            Self.defaults.set(oldValue, forKey: newKey)
        }
        Self.defaults.removeObject(forKey: oldKey)
    }

    static func migrateLanguagePreferenceIndex() {
        let oldToNew: [Int: Int] = [
            0: 0, 1: 1, 5: 2, 7: 3, 8: 4, 9: 5, 13: 6, 19: 7, 23: 8, 25: 9,
            30: 10, 31: 11, 32: 12, 38: 13, 42: 14, 44: 15, 52: 16, 54: 17,
            55: 18, 56: 19, 57: 20, 58: 21,
        ]
        guard let stored = Self.defaults.string(forKey: "language"), let oldIndex = Int(stored) else { return }
        let newIndex = oldToNew[oldIndex] ?? 0
        Self.defaults.set(String(newIndex), forKey: "language")
    }

    static func migrateShortcutIndexes() {
        let gesturePrefs = [
            "nextWindowGesture", "appsToShow", "spacesToShow", "screensToShow",
            "showMinimizedWindows", "showHiddenWindows", "showFullscreenWindows",
            "showWindowlessApps", "windowOrder", "shortcutStyle",
        ]
        for baseName in gesturePrefs {
            if let old = Self.defaults.string(forKey: baseName + "4") {
                Self.defaults.set(old, forKey: baseName + "10")
                Self.defaults.removeObject(forKey: baseName + "4")
            }
        }
        let allPerShortcutPrefs = gesturePrefs + ["holdShortcut", "nextWindowShortcut"]
        let hasThirdShortcut = allPerShortcutPrefs.contains {
            Self.defaults.string(forKey: $0 + "3") != nil
        }
        if hasThirdShortcut {
            Self.defaults.set("3", forKey: "shortcutCount")
        }
    }

    static func migrateCursorFollowFocus() {
        if let old = Self.defaults.string(forKey: "cursorFollowFocusEnabled") {
            Self.defaults.set(old == "true" ? 1 : 0, forKey: "cursorFollowFocus")
        }
    }

    static func migrateShowWindowlessApps() {
        for index in ["", "2", "3", "4"] {
            if let old = Self.defaults.string(forKey: "showWindowlessApps" + index) {
                Self.defaults.set(old == "0" ? 2 : 1, forKey: "showWindowlessApps" + index)
            }
        }
    }

    static func migrateHideWindowlessApps() {
        if let old = Self.defaults.string(forKey: "hideWindowlessApps") {
            for index in ["", "2", "3", "4"] {
                Self.defaults.set(old == "true" ? 1 : 0, forKey: "showWindowlessApps" + index)
            }
        }
    }

    static func migrateGestures() {
        if let old = Self.defaults.string(forKey: "nextWindowGesture") {
            if old == "2" {
                Self.defaults.set("3", forKey: "nextWindowGesture")
            }
        }
    }

    // Index 3 meant hidden through 7.8.0. It now selects an icon.
    static func migrateMenubarIconWithNewShownToggle() {
        if let old = Self.defaults.string(forKey: "menubarIcon") {
            if old == "3" {
                Self.defaults.set("0", forKey: "menubarIcon")
                Self.defaults.set("false", forKey: "menubarIconShown")
            }
        }
    }

    static func migratePreferencesIndexes() {
        ["", "2", "3", "4", "5"].forEach { suffix in
            if let spacesToShow = Self.defaults.string(forKey: "spacesToShow" + suffix) {
                if spacesToShow == "1" {
                    Self.defaults.set("2", forKey: "spacesToShow" + suffix)
                }
            }
        }
        ["", "2", "3", "4", "5"].forEach { suffix in
            if let spacesToShow = Self.defaults.string(forKey: "titleTruncation" + suffix) {
                if spacesToShow == "0" {
                    Self.defaults.set("2", forKey: "titleTruncation" + suffix)
                }
                if spacesToShow == "2" {
                    Self.defaults.set("0", forKey: "titleTruncation" + suffix)
                }
            }
        }
    }

    static func migrateExceptions() {
        var entries = [ExceptionEntry]()
        if let old = Self.defaults.string(forKey: "dontShowBlacklist") {
            entries.append(contentsOf: oldExceptionEntriesToNewOnes(old, .always, .none))
        }
        if let old = Self.defaults.string(forKey: "disableShortcutsBlacklist") {
            let onlyFullscreen = Self.defaults.bool(forKey: "disableShortcutsBlacklistOnlyFullscreen")
            entries.append(contentsOf: oldExceptionEntriesToNewOnes(old, .none, onlyFullscreen ? .whenFullscreen : .always))
        }
        if entries.count > 0 {
            Self.defaults.set(Preferences.jsonEncode(entries), forKey: "exceptions")
            ["dontShowBlacklist", "disableShortcutsBlacklist", "disableShortcutsBlacklistOnlyFullscreen"].forEach {
                Self.defaults.removeObject(forKey: $0)
            }
        }
    }

    static func oldExceptionEntriesToNewOnes(_ old: String, _ hide: ExceptionHidePreference, _ ignore: ExceptionIgnorePreference) -> [ExceptionEntry] {
        old.split(separator: "\n").compactMap { (e) -> ExceptionEntry? in
            let line = e.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                return nil
            }
            return ExceptionEntry(bundleIdentifier: line, hide: hide, ignore: ignore)
        }
    }

    static func migrateExceptionsTitleArray() {
        guard let raw = defaults.string(forKey: "exceptions") else { return }
        let data = Data(raw.utf8)
        guard (try? JSONDecoder().decode([ExceptionEntry].self, from: data)) != nil,
              var rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        var modified = false
        for i in rows.indices {
            if let value = rows[i]["windowTitleContains"], !(value is NSNull) {
                guard let legacy = value as? String else { return }
                rows[i]["windowTitleContains"] = legacy.isEmpty ? nil : [legacy]
                modified = true
            }
            if rows[i]["hide"] as? String == ExceptionHidePreference.windowTitleDoesNotContain.rawValue {
                rows[i]["hide"] = ExceptionHidePreference.none.rawValue
                rows[i]["windowTitleDoesNotContain"] = true
                modified = true
            }
        }
        guard modified, let updated = try? JSONSerialization.data(withJSONObject: rows) else { return }
        defaults.set(String(decoding: updated, as: UTF8.self), forKey: "exceptions")
    }

    static func migrateMinMaxWindowsWidthInRow() {
        ["windowMinWidthInRow", "windowMaxWidthInRow"].forEach {
            if let old = Self.defaults.string(forKey: $0) {
                if old == "0" {
                    Self.defaults.set("1", forKey: $0)
                }
            }
        }
    }

    @available(OSX, deprecated: 10.11)
    static func migrateLoginItem() {
        guard let key = SystemString.loginItems.value,
              let list = LSSharedFileListCreate(nil, key, nil)?.takeRetainedValue(),
              let items = LSSharedFileListCopySnapshot(list, nil)?.takeRetainedValue() as? [LSSharedFileListItem] else { return }
        let name = Bundle.main.bundleURL.lastPathComponent as CFString
        let url = Bundle.main.bundleURL as CFURL
        // Resolving a bookmark on an unreachable SMB share can hang startup while mounting the volume (#5773).
        let flags = LSSharedFileListResolutionFlags(kLSSharedFileListNoUserInteraction | kLSSharedFileListDoNotMountVolumes)
        for item in items {
            if LSSharedFileListItemCopyDisplayName(item).takeRetainedValue() == name ||
                      LSSharedFileListItemCopyResolvedURL(item, flags, nil)?.takeRetainedValue() == url {
                LSSharedFileListItemRemove(list, item)
            }
        }
    }

    static func migrateShowWindowsFrom() {
        ["", "2"].forEach { suffix in
            if let spacesToShow = Self.defaults.string(forKey: "spacesToShow" + suffix) {
                if spacesToShow == "2" {
                    Self.defaults.set("1", forKey: "screensToShow" + suffix)
                    Self.defaults.set("1", forKey: "spacesToShow" + suffix)
                } else if spacesToShow == "1" {
                    Self.defaults.set("1", forKey: "screensToShow" + suffix)
                }
            }
        }
    }

    static func migrateNextWindowShortcuts() {
        ["", "2"].forEach { suffix in
            if let oldHoldShortcut = Self.defaults.string(forKey: "holdShortcut" + suffix),
               let oldNextWindowShortcut = Self.defaults.string(forKey: "nextWindowShortcut" + suffix) {
                let nextWindowShortcutCleanedUp = oldHoldShortcut.reduce(oldNextWindowShortcut, { $0.replacingOccurrences(of: String($1), with: "") })
                if oldNextWindowShortcut != nextWindowShortcutCleanedUp {
                    Self.defaults.set(nextWindowShortcutCleanedUp, forKey: "nextWindowShortcut" + suffix)
                }
            }
        }
    }

    static func migrateMaxSizeOnScreenToWidthAndHeight() {
        if let old = Self.defaults.string(forKey: "maxScreenUsage") {
            Self.defaults.set(old, forKey: "maxWidthOnScreen")
            Self.defaults.set(old, forKey: "maxHeightOnScreen")
        }
    }

    static func migrateShowWindowsCheckboxToDropdown() {
        ["showMinimizedWindows", "showHiddenWindows", "showFullscreenWindows"]
            .flatMap { [$0, $0 + "2"] }
            .forEach {
                if let old = Self.defaults.string(forKey: $0) {
                    if old == "true" {
                        Self.defaults.set(ShowHowPreference.show.indexAsString, forKey: $0)
                    } else if old == "false" {
                        Self.defaults.set(ShowHowPreference.hide.indexAsString, forKey: $0)
                    }
                }
            }
    }

    static func migrateDropdownsFromTextToIndexes() {
        migratePreferenceValue("showOnScreen", ["Main screen": "0", "Active screen": "0", "Screen including mouse": "1"])
        migratePreferenceValue("appsToShow", ["All apps": "0", "Active app": "1"])
        migratePreferenceValue("spacesToShow", ["All spaces": "0", "Active space": "1"])
        migratePreferenceValue("screensToShow", ["All screens": "0", "Screen showing AltTab": "1"])
    }

    static func migrateMenubarIconFromCheckboxToDropdown() {
        if let old = Self.defaults.string(forKey: "hideMenubarIcon") {
            if old == "true" {
                Self.defaults.set("3", forKey: "menubarIcon")
            }
        }
    }

    static func migratePreferenceValue(_ preference: String, _ oldAndNew: [String: String]) {
        if let old = Self.defaults.string(forKey: preference),
           let new = oldAndNew[old] {
            Self.defaults.set(new, forKey: preference)
        }
    }
}

private protocol AvoidDeprecationWarnings {
    static func migrateLoginItem()
}

extension PreferencesMigrations: AvoidDeprecationWarnings {}
