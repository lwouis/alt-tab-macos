import Foundation

class ProTransitionState {
    var onboardingInProgress = false
    static let defaults = UserDefaults(suiteName: LicenseManager.defaultsSuiteName)!

    private static let messages = ProMessages(defaults: defaults)

    var styleTour: StyleTourStatus {
        get { Self.messages.styleTour }
        set { Self.messages.styleTour = newValue }
    }

    var announcedExpiry: Bool {
        get { Self.messages.announcedExpiry }
        set { Self.messages.announcedExpiry = newValue }
    }

    var hasSeenWelcome: Bool {
        get { Self.messages[.hasSeenWelcome] }
        set { Self.messages[.hasSeenWelcome] = newValue }
    }

    var freePassUsed: Bool {
        get { Self.messages[.freePassUsed] }
        set { Self.messages[.freePassUsed] = newValue }
    }

    var hasSeenDay35: Bool {
        get { Self.messages[.hasSeenDay35] }
        set { Self.messages[.hasSeenDay35] = newValue }
    }

    var userOptedOut: Bool {
        get { Self.messages[.userOptedOut] }
        set { Self.messages[.userOptedOut] = newValue }
    }

    var hasTriggeredPostExpirationSwitcher: Bool {
        get { Self.messages[.hasTriggeredPostExpirationSwitcher] }
        set { Self.messages[.hasTriggeredPostExpirationSwitcher] = newValue }
    }

    static var isFreshInstall: Bool { messages[.isFreshInstall] }

    static func markFreshInstallIfUnknown(_ value: Bool) {
        guard defaults.object(forKey: ProMessages.Flag.isFreshInstall.key) == nil else { return }
        messages[.isFreshInstall] = value
    }

    var rememberedAppearanceStyle: Int? {
        let style = ProGatedPreferences.appearanceStyle
        return style.rememberedChoice(Self.int(style.rememberedKey))?.index
    }

    var rememberedShortcutStyle: Int? {
        let shortcut = ProGatedPreferences.shortcutStyle
        return shortcut.rememberedChoice(Self.int(shortcut.rememberedKey))?.index
    }

    func onProLockEngaged() {
        captureJourneyPreferences()
        for pref in ProGatedPreferences.all {
            guard let index = pref.proIndex(in: Preferences.store) else { continue }
            Self.setInt(pref.rememberedKey, index)
            Preferences.set(pref.key, pref.freeValue)
        }
    }

    // Restoration runs while the gate is still locked. A change notification would reopen Upgrade.
    func onProUnlocked() {
        for pref in ProGatedPreferences.all {
            if let idx = Self.int(pref.rememberedKey) {
                pref.restore(idx, in: Preferences.store)
                Self.setInt(pref.rememberedKey, nil)
            }
        }
    }

    func snapshot(licenseState: LicenseState, daysSinceTrialStart: Int, clock: Clock) -> ProTransitionManagerTestable.State {
        let now = clock.now
        return ProTransitionManagerTestable.State(
            license: licenseState,
            daysSinceTrialStart: daysSinceTrialStart,
            hasSeenWelcome: hasSeenWelcome,
            styleTour: styleTour,
            freePassUsed: freePassUsed,
            announcedExpiry: announcedExpiry,
            hasSeenDay35: hasSeenDay35,
            userOptedOut: userOptedOut,
            hasTriggeredPostExpirationSwitcher: hasTriggeredPostExpirationSwitcher,
            usesThumbnails: Preferences.effectiveAppearanceStyle(0) == .thumbnails,
            recentIntent: ProJourneyEvidence.hasRecentIntent(
                at: Self.defaults.object(forKey: "proJourney.lastIntentAt") as? Date,
                now: now
            ),
            messageShownToday: messageShownToday(now)
        )
    }

    func messageShownToday(_ now: Date) -> Bool {
        ProJourneyEvidence.isMessageToday(Lookup(storedDate: Self.defaults.object(forKey: "proJourney.lastMessageAt")),
                                          now: now, calendar: .current)
    }

    var lastMessageDate: Date? {
        Self.defaults.object(forKey: "proJourney.lastMessageAt") as? Date
    }

    func recordMessage(at date: Date = LicenseManager.shared.clock.now) {
        Self.defaults.set(date, forKey: "proJourney.lastMessageAt")
    }

    var lastIntent: ProJourneyFeature? {
        Self.defaults.string(forKey: "proJourney.lastIntent").flatMap(ProJourneyFeature.init(rawValue:))
    }

    func recordIntent(_ feature: ProJourneyFeature) {
        Self.defaults.set(feature.rawValue, forKey: "proJourney.lastIntent")
        Self.defaults.set(LicenseManager.shared.clock.now, forKey: "proJourney.lastIntentAt")
    }

    private func captureJourneyPreferences() {
        guard LicenseManager.shared.state == .trialExpired else { return }
        guard Self.defaults.object(forKey: "proJourney.preferencesCaptured") == nil else { return }
        let index = ProJourneyEvidence.captureShortcutIndex(Self.defaults.integer(forKey: "proJourney.lastTrialShortcut"),
                                                            shortcutCount: Preferences.shortcutCount)
        let styleKey = Preferences.hasOverride(.appearanceStyle, index)
            ? AppearanceOverride.appearanceStyle.key(index)
            : "appearanceStyle"
        let sizeKey = Preferences.hasOverride(.appearanceSize, index)
            ? AppearanceOverride.appearanceSize.key(index)
            : "appearanceSize"
        let style: AppearanceStylePreference = Preferences.store.choice(
            styleKey,
            AppearanceStylePreference.allCases
        )
        let size: AppearanceSizePreference = Preferences.store.choice(
            sizeKey,
            AppearanceSizePreference.allCases
        )
        let captured = ProJourneyEvidence.capture(styleIndex: style.index, autoSize: size == .auto,
            previouslyDowngraded: announcedExpiry || rememberedAppearanceStyle != nil)
        if let adopted = captured.adoptedStyle { Self.defaults.set(adopted, forKey: "proJourney.adoptedStyle") }
        if let auto = captured.usedAuto { Self.defaults.set(auto, forKey: "proJourney.usedAuto") }
        Self.defaults.set(true, forKey: "proJourney.preferencesCaptured")
    }

    #if DEBUG
    func resetAll() {
        ProMessages.Flag.allCases.forEach { Self.defaults.removeObject(forKey: $0.key) }
        let rememberedKeys = ProGatedPreferences.all.map(\.rememberedKey)
        (["nextScheduledDate"] + rememberedKeys).forEach { Self.defaults.removeObject(forKey: "proTransition.\($0)") }
        Self.defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("proJourney.") }
            .forEach { Self.defaults.removeObject(forKey: $0) }
    }
    #endif

    static func int(_ key: String) -> Int? {
        defaults.object(forKey: "proTransition.\(key)") as? Int
    }

    static func setInt(_ key: String, _ value: Int?) {
        if let value {
            defaults.set(value, forKey: "proTransition.\(key)")
        } else {
            defaults.removeObject(forKey: "proTransition.\(key)")
        }
    }
}
