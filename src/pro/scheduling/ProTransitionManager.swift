import Cocoa

enum HardGateReason {
    case feature(ProFeature)
    case proPreferences(appearanceStyle: AppearanceStylePreference?, shortcut: Bool)
}

enum ResolvedReason {
    case extraShortcut
    case search
    case appIconsStyle
    case titlesStyle
    case nonEngaged

    var unlockHeader: String {
        switch self {
        case .extraShortcut:
            return NSLocalizedString("Unlock extra shortcuts with Pro", comment: "")
        case .search:
            return NSLocalizedString("Unlock Search with Pro", comment: "")
        case .appIconsStyle:
            return NSLocalizedString("Unlock the App Icons style with Pro", comment: "")
        case .titlesStyle:
            return NSLocalizedString("Unlock the Titles style with Pro", comment: "")
        case .nonEngaged:
            return NSLocalizedString("Get more from AltTab with Pro", comment: "")
        }
    }
}

extension HardGateReason {
    var resolved: ResolvedReason {
        switch self {
        case .feature(.extraShortcut):
            return .extraShortcut
        case .feature(.searchInSwitcher),
             .feature(.searchOnReleaseShortcut):
            return .search
        case .feature(.appIconsAndTitlesStyle):
            switch Preferences.appearanceStyle {
            case .appIcons: return .appIconsStyle
            case .titles: return .titlesStyle
            case .thumbnails: return .nonEngaged
            }
        case let .proPreferences(appearanceStyle, shortcut):
            if shortcut { return .search }
            switch appearanceStyle {
            case .appIcons: return .appIconsStyle
            case .titles: return .titlesStyle
            case .thumbnails, nil: return .nonEngaged
            }
        case .feature(.autoSize):
            return .nonEngaged
        }
    }
}

enum PendingDismissAction {
    case showFullUpgrade(HardGateReason?)
    case showDay4Tour
    case showDay35Final
    case showLateReminder

    var delayAfterDismissal: TimeInterval {
        switch self {
        case .showDay4Tour, .showDay35Final: return 35
        case .showFullUpgrade, .showLateReminder: return 1
        }
    }
}

enum ProPromptAction {
    case showWelcome
    case showDay4Tour
    case showDay15FullUpgrade(HardGateReason?)
    case showDay15HardGatePopover(HardGateReason?)
    case showDay35Final
    case showLateReminder
    case dismissAllProWindows
    case refreshBadge
}

class ProTransitionManager {
    static let shared = ProTransitionManager()

    static let proLockStateDidChangeNotification = Notification.Name("ProLockStateDidChange")

    var onAction: ((ProPromptAction) -> Void)?

    private let makeLicenseManager: () -> LicenseManager
    private let canPresentProactively: () -> Bool
    private let quietMoment: () -> Bool
    private lazy var licenseManager = makeLicenseManager()
    let state = ProTransitionState()
    let lateReminder = LateReminderExperiment(defaults: ProTransitionState.defaults)

    init(licenseManager: @escaping () -> LicenseManager = { LicenseManager.shared },
         canPresentProactively: @escaping () -> Bool = { ProPromptHost.canPresentProactively },
         quietMoment: @escaping () -> Bool = { PromptActivity.moment(age: 0).quiet }) {
        self.quietMoment = quietMoment
        makeLicenseManager = licenseManager
        self.canPresentProactively = canPresentProactively
    }
    private lazy var scheduler: ProTransitionScheduler = .init(
        defaults: ProTransitionState.defaults,
        licenseManager: licenseManager,
        state: state,
        onFire: { [weak self] in self?.evaluateAndShow($0) }
    )

    private let deferred = PendingPresentation<PendingDismissAction>()
    private var switcherIsShown = false
    var hasPendingPrompt: Bool {
        deferred.value != nil || ProPromptHost.windowPresentation.isPending
    }
    #if DEBUG
    var pendingPromptForQa: PendingDismissAction? { deferred.value }
    #endif

    private var freePassPreferencesNeedRefresh = false

    private(set) var isFreePassSessionActive: Bool = false {
        didSet {
            guard oldValue != isFreePassSessionActive else { return }
            freePassPreferencesNeedRefresh = true
            if SwitcherSession.current != nil { refreshFreePassPreferencesIfNeeded() }
        }
    }

    func refreshFreePassPreferencesIfNeeded() {
        guard freePassPreferencesNeedRefresh else { return }
        freePassPreferencesNeedRefresh = false
        App.resetPreferencesDependentComponents()
    }

    private func emit(_ action: ProPromptAction) {
        #if DEBUG
        if QaLifecycle.enabled { QaLifecycle.actions.append(String(describing: action)) }
        #endif
        onAction?(action)
    }

    var hasSeenWelcome: Bool { get { state.hasSeenWelcome } set { state.hasSeenWelcome = newValue } }
    // periphery:ignore - QA
    var freePassUsed: Bool { get { state.freePassUsed } set { state.freePassUsed = newValue } }
    var userOptedOut: Bool {
        get { state.userOptedOut }
        set {
            state.userOptedOut = newValue
            scheduler.scheduleNext()
            guard newValue else { return }
            cancelPendingPrompts()
            SearchDiscoveryHint.shared.cancel()
        }
    }
    // periphery:ignore - QA
    var hasTriggeredPostExpirationSwitcher: Bool { get { state.hasTriggeredPostExpirationSwitcher } set { state.hasTriggeredPostExpirationSwitcher = newValue } }

    var shouldShowBadgeDot: Bool {
        ProTransitionManagerTestable.shouldShowBadgeDot(currentState())
    }

    func cancelPendingPrompts() {
        ProPromptHost.windowPresentation.cancel()
        deferred.value = nil
    }

    func suspendForRecovery() {
        cancelPendingPrompts()
        emit(.dismissAllProWindows)
    }

    func activeSpaceDidChange() {
        guard ProTransitionManagerTestable.spaceChangeCancelsPendingPrompt(
            switcherIsShown: switcherIsShown, awaitingDismissalDelay: deferred.isScheduled) else { return }
        cancelPendingPrompts()
    }

    private var launchCompleted = false

    func onAppLaunchComplete(didUpdate: Bool = false) {
        let firstCompletion = !launchCompleted
        launchCompleted = true
        scheduler.onAppLaunchComplete()
        guard firstCompletion, didUpdate else { return }
        lateReminder.recordActivity(lateReminderContext())
        guard !hasPendingPrompt, lateReminder.canOffer(lateReminderContext()) else { return }
        deferred.value = .showLateReminder
        scheduleDeferredPrompt(after: 0)
    }

    func onLicenseStateChanged() {
        if licenseManager.state == .pro || licenseManager.state == .unavailable {
            scheduler.cancel()
            deferred.value = nil
            isFreePassSessionActive = false
            emit(.dismissAllProWindows)
            emit(.refreshBadge)
        }
        if licenseManager.isProLocked {
            onProLockEngaged()
        }
        if launchCompleted { scheduler.scheduleNext() }
    }

    func onSwitcherDismissed(didSwitchWindow: Bool = false) {
        switcherIsShown = false
        isFreePassSessionActive = false
        if didSwitchWindow, deferred.value == nil, lateReminder.canOffer(lateReminderContext()) {
            deferred.value = .showLateReminder
        }
        PromptActivity.focusChanged()
        if let action = deferred.value { scheduleDeferredPrompt(after: action.delayAfterDismissal) }
    }

    private func scheduleDeferredPrompt(after delay: TimeInterval) {
        deferred.schedule(using: { $0.schedule(at: .now() + delay) }) { [weak self] action in
            self?.showDeferredPrompt(action)
        }
    }

    func refreshAfterSwitcherDismissal() {
        refreshFreePassPreferencesIfNeeded()
        refreshOutlivedTrialAfterVisibleWork()
    }

    // Expiry rebuilds the switcher. It must run after focus and outside any reopened session.
    private func refreshOutlivedTrialAfterVisibleWork() {
        guard licenseManager.trialEndedSinceLastRefresh else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !switcherIsShown else { return }
            licenseManager.refreshState()
        }
    }

    private func showDeferredPrompt(_ action: PendingDismissAction) {
        guard !switcherIsShown, !currentState().license.isPending else { return }
        switch action {
        case .showDay4Tour, .showDay35Final:
            guard quietMoment() else { return }
        case .showFullUpgrade, .showLateReminder: break
        }
        let userInitiated: Bool
        switch action {
        case .showFullUpgrade(.some(.feature)): userInitiated = true
        default: userInitiated = false
        }
        guard userInitiated ? ProPromptHost.sessionIsAvailable : canPresentProactively() else {
            return
        }
        if case .pro = licenseManager.state { return }
        switch action {
        case let .showFullUpgrade(feature): showFullUpgradeWindow(for: feature)
        case .showDay4Tour:
            guard ProTransitionManagerTestable.evaluateSwitcherOpen(currentState()) == .showDay4Tour else { return }
            emit(.showDay4Tour)
        case .showDay35Final:
            guard ProTransitionManagerTestable.evaluateSwitcherOpen(currentState()) == .showDay35Final else { return }
            emit(.showDay35Final)
        case .showLateReminder:
            guard lateReminder.canOffer(lateReminderContext()) else { return }
            emit(.showLateReminder)
        }
    }

    func onSwitcherShown() {
        guard !switcherIsShown else { return }
        refreshFreePassPreferencesIfNeeded()
        switcherIsShown = true
        lateReminder.recordActivity(lateReminderContext())
        ProPromptHost.windowPresentation.cancel()
        ProPromptPopover.cancelPendingPresentations()
        deferred.pause()
        if case .showLateReminder = deferred.value { deferred.value = nil }
        let snapshot = currentState()
        switch ProTransitionManagerTestable.evaluateSwitcherOpen(snapshot) {
        case .showDay4Tour:
            state.styleTour = .awaitingPresentation
            deferred.value = .showDay4Tour
        case .triggerFreePass:
            state.freePassUsed = true
            state.hasTriggeredPostExpirationSwitcher = true
            isFreePassSessionActive = true
            let style = state.rememberedAppearanceStyle.flatMap { AppearanceStylePreference.allCases[safe: $0] }
            let reason = HardGateReason.proPreferences(
                appearanceStyle: style,
                shortcut: state.rememberedShortcutStyle != nil)
            if !snapshot.userOptedOut && !snapshot.announcedExpiry {
                deferred.value = .showFullUpgrade(reason)
            }
        case .showExpiration:
            if deferred.value == nil { deferred.value = .showFullUpgrade(nil) }
        case .showDay35Final:
            deferred.value = .showDay35Final
        case .noop:
            break
        }
    }

    func attemptHardGatedFeature(_ feature: ProFeature) -> Bool {
        let action = ProTransitionManagerTestable.evaluateHardGate(currentState())
        if action != .allow && action != .unavailable {
            state.recordIntent(feature.journeyFeature)
        }
        switch action {
        case .unavailable: return false
        case .allow: return true
        case .freePass:
            state.freePassUsed = true
            isFreePassSessionActive = true
            deferred.value = .showFullUpgrade(.feature(feature))
            return true
        case .showFullUpgrade:
            presentBlockedAnnouncement(.feature(feature))
            return false
        case .showHardGatePopover:
            cancelPendingPrompts()
            emit(.showDay15HardGatePopover(.feature(feature)))
            return false
        }
    }

    private func presentBlockedAnnouncement(_ reason: HardGateReason) {
        deferred.value = .showFullUpgrade(reason)
        if SwitcherSession.isActive {
            App.hideUi()
        } else {
            onSwitcherDismissed()
        }
    }

    func showFullUpgradeWindow(for reason: HardGateReason? = nil) {
        deferred.value = nil
        emit(.showDay15FullUpgrade(reason))
    }

    func onProLockEngaged() {
        state.onProLockEngaged()
        NotificationCenter.default.post(name: Self.proLockStateDidChangeNotification, object: nil)
    }

    func onProUnlocked() {
        state.onProUnlocked()
        NotificationCenter.default.post(name: Self.proLockStateDidChangeNotification, object: nil)
    }

    private func evaluateAndShow(_ wake: ProTransitionScheduler.Wake) {
        emit(.refreshBadge)
        guard !switcherIsShown else { return }
        if licenseManager.trialEndedSinceLastRefresh { licenseManager.refreshState() }
        guard wake == .welcome, !hasPendingPrompt, canPresentProactively() else { return }
        let action = ProTransitionManagerTestable.evaluateTimedAction(currentState())
        switch action {
        case .showWelcome:
            emit(.showWelcome)
        case .none:
            break
        }
    }

    func currentState() -> ProTransitionManagerTestable.State {
        state.snapshot(
            licenseState: licenseManager.state,
            daysSinceTrialStart: licenseManager.daysSinceTrialStart,
            clock: licenseManager.clock
        )
    }

    func lateReminderContext() -> LateReminderExperiment.Context {
        LateReminderExperiment.Context(now: licenseManager.clock.now, trialStart: licenseManager.trialStartDate,
            isFree: licenseManager.state == .trialExpired, optedOut: userOptedOut,
            lastMessage: Lookup(storedDate: ProTransitionState.defaults.object(forKey: "proJourney.lastMessageAt")))
    }

    static func openCheckout(from origin: CheckoutOrigin) {
        shared.lateReminder.checkoutArm(context: shared.lateReminderContext) { arm in
            NSWorkspace.shared.open(Endpoints.checkoutUrl(from: origin, trialDay: LicenseManager.shared.trialDay, arm: arm))
        }
    }

    #if DEBUG
    func rescheduleForQa() {
        scheduler.invalidateTimerForQa()
        onAppLaunchComplete()
    }

    func clearSessionForQa() {
        ProPromptHost.windowPresentation.cancel()
        scheduler.cancel()
        scheduler.resetForQa()
        deferred.value = nil
        switcherIsShown = false
        isFreePassSessionActive = false
        state.onboardingInProgress = false
    }

    func resetAllState() {
        clearSessionForQa()
        onProUnlocked()
        state.resetAll()
        NotificationCenter.default.post(name: Self.proLockStateDidChangeNotification, object: nil)
        scheduler.scheduleNext()
    }
    #endif
}

extension HardGateReason {
    var attemptedFeature: ProJourneyFeature? {
        guard case let .feature(feature) = self else { return nil }
        return feature.journeyFeature
    }
}

extension ProFeature {
    var journeyFeature: ProJourneyFeature {
        switch self {
        case .searchInSwitcher, .searchOnReleaseShortcut: return .search
        case .appIconsAndTitlesStyle: return .styles
        case .extraShortcut: return .shortcuts
        case .autoSize: return .autoSize
        }
    }
}
