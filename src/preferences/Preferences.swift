import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder

class Preferences {
    static let store = PreferenceStore(.standard, domain: App.bundleIdentifier, registered: defaultValues)
    static var all: [String: Any] { store.stored }

    static let defaultValues: [String: Any] = {
        var values: [String: Any] = [
            "shortcutCount": "2",
            "nextWindowGesture": GesturePreference.disabled.indexAsString,
            "focusWindowShortcut": defaultShortcut(returnKeyEquivalent()),
            "previousWindowShortcut": defaultShortcut("⇧"),
            "cancelShortcut": defaultShortcut("⎋"),
            "closeWindowShortcut": defaultShortcut("W"),
            "minDeminWindowShortcut": defaultShortcut("M"),
            "toggleFullscreenWindowShortcut": defaultShortcut("F"),
            "quitAppShortcut": defaultShortcut("Q"),
            "hideShowAppShortcut": defaultShortcut("H"),
            "searchShortcut": defaultShortcut("S"),
            "showSearchHint": "true",
            "arrowKeysEnabled": "true",
            "vimKeysEnabled": "false",
            "mouseHoverEnabled": "false",
            "cursorFollowFocus": CursorFollowFocus.never.indexAsString,
            "hideColoredCircles": "false",
            "windowDisplayDelay": "100",
            "appearanceStyle": AppearanceStylePreference.thumbnails.indexAsString,
            "appearanceSize": AppearanceSizePreference.auto.indexAsString,
            "appearanceTheme": AppearanceThemePreference.system.indexAsString,
            "showOnScreen": ShowOnScreenPreference.active.indexAsString,
            "titleTruncation": TitleTruncationPreference.end.indexAsString,
            "showTitles": ShowTitlesPreference.windowTitle.indexAsString,
            "fadeOutAnimation": "false",
            "previewFadeInAnimation": "true",
            "startAtLogin": "true",
            "menubarIcon": String(MenubarIconPreference.defaultIcon.rawValue),
            "menubarIconShown": "true",
            "language": LanguagePreference.systemDefault.indexAsString,
            "exceptions": defaultExceptions(),
            "updatePolicy": UpdatePolicyPreference.autoCheck.indexAsString,
            "crashPolicy": CrashPolicyPreference.ask.indexAsString,
            "hideThumbnails": "false",
            "hideSpaceNumberLabels": "true",
            "hideStatusIcons": "false",
            "previewFocusedWindow": "false",
            "captureWindowsInBackground": "true",
            "screenRecordingPermissionSkipped": "false",
            "trackpadHapticFeedbackEnabled": "true",
            "settingsWindowShownOnFirstLaunch": "false",
        ]
        for slot in ShortcutSlot.allCases {
            values[slot.key(.holdShortcut)] = defaultShortcut("⌥")
            values[slot.key(.nextWindowShortcut)] = defaultShortcut(slot == .first ? "⇥" : (slot == .second ? keyAboveTabDependingOnInputSource() : ""))
        }
        for profile in SwitcherProfile.allCases {
            let index = profile.index
            values[ShortcutFilter.appsToShow.key(index)] = index == 1 ? AppsToShowPreference.active.indexAsString : (index == 2 ? AppsToShowPreference.nonActive.indexAsString : AppsToShowPreference.all.indexAsString)
            values[ShortcutFilter.spacesToShow.key(index)] = SpacesToShowPreference.all.indexAsString
            values[ShortcutFilter.screensToShow.key(index)] = ScreensToShowPreference.all.indexAsString
            values[ShortcutFilter.showMinimizedWindows.key(index)] = ShowHowPreference.show.indexAsString
            values[ShortcutFilter.showHiddenWindows.key(index)] = ShowHowPreference.show.indexAsString
            values[ShortcutFilter.showFullscreenWindows.key(index)] = ShowHowPreference.show.indexAsString
            values[ShortcutFilter.showWindowlessApps.key(index)] = ShowHowPreference.showAtTheEnd.indexAsString
            values[ShortcutFilter.windowOrder.key(index)] = WindowOrderPreference.recentlyFocused.indexAsString
            values[profile.key("shortcutStyle")] = ShortcutStylePreference.focusOnRelease.indexAsString
            values[ShortcutFilter.showAppsOrWindows.key(index)] = GroupAppsPreference.allWindows.indexAsString
            values[ShortcutFilter.showTabsAsWindows.key(index)] = GroupTabsPreference.singleWindow.indexAsString
            // Override defaults are the FREE-tier value for Pro-gated prefs (so `snapshotAndDowngrade`
            // is a no-op for unset overrides), and the global default for non-gated prefs.
            // `hasOverride(_:_:)` consults `persistentDomain` so registered defaults don't make
            // an unset override look set.
            values[AppearanceOverride.appearanceStyle.key(index)] = AppearanceStylePreference.thumbnails.indexAsString
            values[AppearanceOverride.appearanceSize.key(index)] = AppearanceSizePreference.medium.indexAsString
            values[AppearanceOverride.appearanceTheme.key(index)] = AppearanceThemePreference.system.indexAsString
            values[AppearanceOverride.shortcutStyle.key(index)] = ShortcutStylePreference.doNothingOnRelease.indexAsString
            values[AppearanceOverride.previewFocusedWindow.key(index)] = "false"
        }
        return values
    }()

    // system preferences
    static var finderShowsQuitMenuItem: Bool {
        UserDefaults(suiteName: "com.apple.Finder")?.bool(forKey: "QuitMenuItem") ?? false
    }
    static let emptyShortcut = Shortcut(code: .none, modifierFlags: [], characters: nil, charactersIgnoringModifiers: nil)
    private static let shortcutStorageStringField = "string"
    private static let shortcutStorageDataField = "secureData"

    // persisted values
    static var nextWindowGesture: GesturePreference { store.choice("nextWindowGesture", GesturePreference.allCases) }
    static var arrowKeysEnabled: Bool { store.bool("arrowKeysEnabled") }
    static var vimKeysEnabled: Bool { store.bool("vimKeysEnabled") }
    static var mouseHoverEnabled: Bool { store.bool("mouseHoverEnabled") }
    static var cursorFollowFocus: CursorFollowFocus { store.choice("cursorFollowFocus", CursorFollowFocus.allCases) }
    static var trackpadHapticFeedbackEnabled: Bool { store.bool("trackpadHapticFeedbackEnabled") }
    static var hideColoredCircles: Bool { store.bool("hideColoredCircles") }
    static var windowDisplayDelayInMs: Int { store.displayDelayInMilliseconds }
    static var windowDisplayDelay: DispatchTimeInterval { DispatchTimeInterval.milliseconds(windowDisplayDelayInMs) }
    static var fadeOutAnimation: Bool { store.bool("fadeOutAnimation") }
    static var previewFadeInAnimation: Bool { store.bool("previewFadeInAnimation") }
    static var hideSpaceNumberLabels: Bool { store.bool("hideSpaceNumberLabels") }
    static var hideStatusIcons: Bool { store.bool("hideStatusIcons") }
    static var startAtLogin: Bool { store.bool("startAtLogin") }
    static var exceptions: [ExceptionEntry] { store.exceptions }
    static var previewSelectedWindow: Bool { store.bool("previewFocusedWindow") }
    static var captureWindowsInBackground: Bool { store.bool("captureWindowsInBackground") }
    static var screenRecordingPermissionSkipped: Bool { store.bool("screenRecordingPermissionSkipped") }
    static var settingsWindowShownOnFirstLaunch: Bool { store.bool("settingsWindowShownOnFirstLaunch") }

    // macro values
    static var appearanceStyle: AppearanceStylePreference { ProGatedPreferences.appearanceStyle.read() }
    static var appearanceSize: AppearanceSizePreference { ProGatedPreferences.appearanceSize.read() }
    static var appearanceTheme: AppearanceThemePreference { store.choice("appearanceTheme", AppearanceThemePreference.allCases) }
    static var showOnScreen: ShowOnScreenPreference { store.choice("showOnScreen", ShowOnScreenPreference.allCases) }
    static var titleTruncation: TitleTruncationPreference { store.choice("titleTruncation", TitleTruncationPreference.allCases) }
    static var showTitles: ShowTitlesPreference { store.choice("showTitles", ShowTitlesPreference.allCases) }
    static var updatePolicy: UpdatePolicyPreference { store.choice("updatePolicy", UpdatePolicyPreference.allCases) }
    static var crashPolicy: CrashPolicyPreference { store.choice("crashPolicy", CrashPolicyPreference.allCases) }

    static func appsToShow(_ i: Int) -> AppsToShowPreference { store.choice(ShortcutFilter.appsToShow.key(i), AppsToShowPreference.allCases) }
    static func spacesToShow(_ i: Int) -> SpacesToShowPreference { store.choice(ShortcutFilter.spacesToShow.key(i), SpacesToShowPreference.allCases) }
    static func screensToShow(_ i: Int) -> ScreensToShowPreference { store.choice(ShortcutFilter.screensToShow.key(i), ScreensToShowPreference.allCases) }
    static func showMinimizedWindows(_ i: Int) -> ShowHowPreference { store.choice(ShortcutFilter.showMinimizedWindows.key(i), ShowHowPreference.allCases) }
    static func showHiddenWindows(_ i: Int) -> ShowHowPreference { store.choice(ShortcutFilter.showHiddenWindows.key(i), ShowHowPreference.allCases) }
    static func showFullscreenWindows(_ i: Int) -> ShowHowPreference { store.choice(ShortcutFilter.showFullscreenWindows.key(i), ShowHowPreference.allCases) }
    static func showWindowlessApps(_ i: Int) -> ShowHowPreference { store.choice(ShortcutFilter.showWindowlessApps.key(i), ShowHowPreference.allCases) }
    static func windowOrder(_ i: Int) -> WindowOrderPreference { store.choice(ShortcutFilter.windowOrder.key(i), WindowOrderPreference.allCases) }
    static func groupApps(_ i: Int) -> GroupAppsPreference { store.choice(ShortcutFilter.showAppsOrWindows.key(i), GroupAppsPreference.allCases) }
    static func groupTabs(_ i: Int) -> GroupTabsPreference { store.choice(ShortcutFilter.showTabsAsWindows.key(i), GroupTabsPreference.allCases) }
    static var shortcutStyle: ShortcutStylePreference { ProGatedPreferences.shortcutStyle.read() }
    static var menubarIcon: MenubarIconPreference { MenubarIconPreference(rawValue: store.int("menubarIcon")) ?? .defaultIcon }
    static var menubarIconShown: Bool { store.bool("menubarIconShown") }
    static var language: LanguagePreference { store.choice("language", LanguagePreference.allCases) }

    static var shortcutCount: Int {
        max(minShortcutCount, min(maxShortcutCount, store.int("shortcutCount")))
    }

    static func initialize() {
        PreferencesMigrations.removeCorruptedPreferences()
        PreferencesMigrations.migratePreferences()
        registerDefaults()
        store.invalidate()
    }

    static func resetAll() {
        store.reset()
    }

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: defaultValues)
        #if DEBUG
        pinToDefaultsForQa()
        #endif
    }

    #if DEBUG
    static var qaPristine: Bool { CommandLine.arguments.contains("--qa-pristine-prefs") }

    private static func pinToDefaultsForQa() {
        guard qaPristine else { return }
        let domain = UserDefaults.argumentDomain
        let args = UserDefaults.standard.volatileDomain(forName: domain)
        UserDefaults.standard.removeVolatileDomain(forName: domain)
        UserDefaults.standard.setVolatileDomain(defaultValues.merging(args) { _, arg in arg }, forName: domain)
    }
    #endif

    static func markSettingsWindowShownOnFirstLaunch() {
        set("settingsWindowShownOnFirstLaunch", "true", false)
    }

    static func defaultShortcut(_ keyEquivalent: String) -> [String: Any] {
        shortcutStorage(shortcutFromKeyEquivalent(keyEquivalent), keyEquivalent)
    }

    static func setShortcut(_ key: String, _ shortcut: Shortcut?, _ notify: Bool = true) {
        setShortcut(key, shortcut, stringRepresentation: nil, notify)
    }

    static func setShortcut(_ key: String, _ shortcut: Shortcut?, stringRepresentation: String?, _ notify: Bool = true) {
        write(key, shortcutStorage(shortcut, stringRepresentation), notify)
    }

    static func setShortcut(_ key: String, keyEquivalent: String, _ notify: Bool = true) {
        setShortcut(key, shortcutFromKeyEquivalent(keyEquivalent), stringRepresentation: keyEquivalent, notify)
    }

    static func shortcut(_ key: String) -> Shortcut? {
        store.shortcut(key)
    }

    static func set(_ key: String, _ value: String, _ notify: Bool = true) {
        write(key, value, notify)
    }

    static func setExceptions(_ entries: [ExceptionEntry]) {
        write("exceptions", jsonEncode(entries), true)
    }

    static func remove(_ key: String, _ notify: Bool = true) {
        write(key, nil, notify)
    }

    private static func write(_ key: String, _ value: Any?, _ notify: Bool) {
        store.write(value, for: key)
        if notify { PreferencesEvents.preferenceChanged(key) }
        if !notify && (key == "appearanceStyle" || key == "previewFocusedWindow" || AppearanceOverride.keys.contains(key)) {
            ScreenRecordingPermission.refreshCaptureDemand()
        }
    }

    static func importSettings(_ settings: [String: Any]) -> Bool {
        guard store.replaceSettings(with: settings, applyUpdatePolicy: UserDefaultsEvents.applyPreference) else { return false }
        ScreenRecordingPermission.refreshCaptureDemand()
        language.applyToAppleLanguages()
        return true
    }

    static func showsOneWindowPerApp(_ index: Int = SwitcherSession.activeShortcutIndex) -> Bool {
        return groupApps(index) == .mainWindow
    }

    static func hasOverride(_ field: AppearanceOverride, _ index: Int) -> Bool {
        store.overrideIndex(field, index).value != nil
    }

    static func removeOverride(_ field: AppearanceOverride, _ index: Int) {
        if index == 0 { forgetOverride(field) }
        remove(field.key(index))
    }

    private static func forgetOverride(_ field: AppearanceOverride) {
        if let remembered = ProGatedPreferences.forPreferenceKey(field.key(0))?.rememberedKey {
            ProTransitionState.setInt(remembered, nil)
        }
    }

    static func forgetFirstShortcutOverrides() {
        AppearanceOverride.allCases.forEach(forgetOverride)
    }

    static func shortcutIndicesWithDifferentValue(_ field: AppearanceOverride) -> [Int] {
        let global = field.decode(UserDefaults.standard.string(forKey: field.rawValue)).value
        return (0..<shortcutCount).filter { index in
            guard case .present(let value) = store.overrideIndex(field, index) else { return false }
            return value != global
        }
    }

    static func effectiveAppearanceStyle(_ index: Int) -> AppearanceStylePreference {
        store.style(index, global: appearanceStyle, first: ProGatedPreferences.appearanceStyleOverride0.read())
    }

    static func effectiveAppearanceSize(_ index: Int) -> AppearanceSizePreference {
        guard hasOverride(.appearanceSize, index) else { return appearanceSize }
        if index == 0 { return ProGatedPreferences.appearanceSizeOverride0.read() }
        return store.choice(AppearanceOverride.appearanceSize.key(index), AppearanceSizePreference.allCases)
    }

    static func effectiveAppearanceTheme(_ index: Int) -> AppearanceThemePreference {
        guard hasOverride(.appearanceTheme, index) else { return appearanceTheme }
        return store.choice(AppearanceOverride.appearanceTheme.key(index), AppearanceThemePreference.allCases)
    }

    static func effectiveShortcutStyle(_ index: Int) -> ShortcutStylePreference {
        guard hasOverride(.shortcutStyle, index) else { return shortcutStyle }
        if index == 0 { return ProGatedPreferences.shortcutStyleOverride0.read() }
        return store.choice(AppearanceOverride.shortcutStyle.key(index), ShortcutStylePreference.allCases)
    }

    static func effectivePreviewSelectedWindow(_ index: Int) -> Bool {
        store.showsPreview(index)
    }

    static var recordingFeatures: PermissionCalloutResolver.Features? {
        let global = appearanceStyle
        let first = store.style(0, global: global, first: ProGatedPreferences.appearanceStyleOverride0.read())
        return store.recordingFeatures(global: global, first: first)
    }

    // The physical key above Tab has different labels across layouts.
    static func keyAboveTabDependingOnInputSource() -> String {
        return LiteralKeyCodeTransformer.shared.transformedValue(NSNumber(value: kVK_ANSI_Grave)) ?? "`"
    }

    static func returnKeyEquivalent() -> String {
        return LiteralKeyCodeTransformer.shared.transformedValue(NSNumber(value: kVK_Return)) ?? "↩"
    }

    static func defaultExceptions() -> String {
        return jsonEncode([
            ExceptionEntry(bundleIdentifier: "com.apple.finder", hide: .whenNoOpenWindow, ignore: .none),
            ExceptionEntry(bundleIdentifier: "com.apple.ScreenSharing", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.microsoft.rdc.macos", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.teamviewer.TeamViewer", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "org.virtualbox.app.VirtualBoxVM", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.parallels.", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.citrix.XenAppViewer", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.citrix.receiver.icaviewer.mac", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.nicesoftware.dcvviewer", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.vmware.fusion", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.utmapp.UTM", hide: .none, ignore: .whenFullscreen),
            ExceptionEntry(bundleIdentifier: "com.McAfee.McAfeeSafariHost", hide: .always, ignore: .none),
        ])
    }

    static func archiveShortcut(_ shortcut: Shortcut?) -> Data {
        try! NSKeyedArchiver.archivedData(withRootObject: shortcut ?? emptyShortcut, requiringSecureCoding: true)
    }

    static func shortcutStorage(_ shortcut: Shortcut?, _ stringRepresentation: String?) -> [String: Any] {
        [
            shortcutStorageStringField: stringRepresentation ?? shortcut?.readableStringRepresentation(isASCII: true) ?? "",
            shortcutStorageDataField: archiveShortcut(shortcut),
        ]
    }
}

private extension PreferenceDefinition {
    func read() -> Value {
        read(from: Preferences.store, locked: LicenseManager.shared.isProLocked,
             preview: ProTransitionManager.shared.isFreePassSessionActive ? ProTransitionState.int(rememberedKey) : nil)
    }
}
