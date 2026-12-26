import Cocoa

class PreferencesEvents {
    private static var initialized = false
    private static let preferencesRequiringUiReset = [
        "appearanceStyle",
        "appearanceSize",
        "appearanceTheme",
        "showOnScreen",
    ]

    static func initialize() {
        guard !initialized else { return }
        initialized = true
        #if DEBUG
        if !Preferences.qaPristine { UserDefaultsEvents.observe() }
        #else
        UserDefaultsEvents.observe()
        #endif
        ControlsTab.initializePreferencesDependentState()
        #if DEBUG
        if !Preferences.qaPristine && !QaLifecycle.enabled { UserDefaultsEvents.applyPreference() }
        #else
        UserDefaultsEvents.applyPreference()
        #endif
        TrackpadEvents.configure(Preferences.nextWindowGesture)
        #if DEBUG
        guard !Preferences.qaPristine && !QaLifecycle.enabled else { return }
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            LoginItem.applyCurrentPreference()
        }
    }

    static func preferenceChanged(_ key: String) {
        if !initialized {
            if key == "startAtLogin" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    LoginItem.applyCurrentPreference()
                }
            }
            return
        }
        if LicenseManager.shared.isProLocked, let preference = ProGatedPreferences.forPreferenceKey(key),
           preference.proIndex(in: Preferences.store) != nil {
            UpgradeTab.navigateToUpgradeTab(for: preference.feature)
        }
        SearchDiscoveryHint.shared.cancel()
        ControlsTab.preferenceChanged(key)
        switch key {
        case "menubarIcon", "menubarIconShown":
            applyMenubarPreferencesIfReady()
            GeneralTab.refreshControlsFromPreferences()
        case "nextWindowGesture": TrackpadEvents.configure(Preferences.nextWindowGesture)
        case "shortcutCount", "previewFocusedWindow": ScreenRecordingPermission.refreshCaptureDemand()
        case "startAtLogin": LoginItem.applyCurrentPreference()
        case "updatePolicy":
            UserDefaultsEvents.applyPreference()
            GeneralTab.refreshControlsFromPreferences()
        case "crashPolicy": GeneralTab.refreshControlsFromPreferences()
        case let k where preferencesRequiringUiReset.contains(k): App.resetPreferencesDependentComponents()
        case let k where AppearanceOverride.keys.contains(k) || ShortcutFilter.groupingKeys.contains(k): App.resetPreferencesDependentComponents()
        default: break
        }
    }

    private static func applyMenubarPreferencesIfReady() {
        guard Menubar.isInitialized else { return }
        Menubar.menubarIconCallback(nil)
    }
}
