import Foundation

enum StyleTourStatus: CaseIterable {
    case unoffered, awaitingPresentation, presented
}

struct ProMessages {
    enum Flag: String, CaseIterable {
        case hasSeenWelcome, hasSeenDay4Tour, day4TourDeferred, freePassUsed, hasSeenFullUpgrade
        case hasSeenProactiveDay15, hasSeenDay35, userOptedOut, hasTriggeredPostExpirationSwitcher, isFreshInstall

        var key: String { "proTransition." + rawValue }
    }

    let defaults: UserDefaults

    subscript(flag: Flag) -> Bool {
        get { defaults.bool(forKey: flag.key) }
        nonmutating set { defaults.set(newValue, forKey: flag.key) }
    }

    var styleTour: StyleTourStatus {
        get {
            if self[.day4TourDeferred] { return .awaitingPresentation }
            return self[.hasSeenDay4Tour] ? .presented : .unoffered
        }
        nonmutating set {
            self[.day4TourDeferred] = newValue == .awaitingPresentation
            self[.hasSeenDay4Tour] = newValue != .unoffered
        }
    }

    var announcedExpiry: Bool {
        get { self[.hasSeenFullUpgrade] || self[.hasSeenProactiveDay15] }
        nonmutating set {
            self[.hasSeenFullUpgrade] = newValue
            self[.hasSeenProactiveDay15] = newValue
        }
    }
}

enum ProTransitionManagerTestable {
    struct State {
        var license: LicenseState
        var daysSinceTrialStart: Int
        var hasSeenWelcome = false
        var styleTour = StyleTourStatus.unoffered
        var freePassUsed = false
        var announcedExpiry = false
        var hasSeenDay35 = false
        var userOptedOut = false
        var hasTriggeredPostExpirationSwitcher = false
        var usesThumbnails = true
        var recentIntent = false
        var messageShownToday = false
    }

    enum TimedAction: Equatable {
        case showWelcome
        case none
    }

    enum HardGateAction: Equatable {
        case unavailable
        case allow
        case freePass
        case showFullUpgrade
        case showHardGatePopover
    }

    enum SwitcherOpenAction: Equatable {
        case showDay4Tour
        case showDay35Final
        case showExpiration
        case triggerFreePass
        case noop
    }

    static func evaluateTimedAction(_ s: State) -> TimedAction {
        guard case .trial = s.license, !s.userOptedOut else { return .none }

        return s.hasSeenWelcome ? .none : .showWelcome
    }

    // The extra second puts each wake inside its day even when persisted dates have fractional seconds.
    static func nextTrialDeadline(after now: Date, trialStart: Date) -> Date? {
        [badgeDotDays.lowerBound, LicenseManager.trialDuration]
            .map { trialStart.addingTimeInterval(Double($0) * 86400 + 1) }
            .first { $0 > now }
    }

    static func evaluateHardGate(_ s: State) -> HardGateAction {
        if s.license.isPending { return .unavailable }
        if s.license.isProAvailable { return .allow }
        if !s.freePassUsed { return .freePass }
        if !s.announcedExpiry { return .showFullUpgrade }
        return .showHardGatePopover
    }

    static func evaluateSwitcherOpen(_ s: State) -> SwitcherOpenAction {
        if s.license.isPending || s.license == .pro { return .noop }
        if case .trial = s.license {
            if day4TourDays.contains(s.daysSinceTrialStart), s.styleTour != .presented,
               s.usesThumbnails, !s.userOptedOut, !s.messageShownToday { return .showDay4Tour }
            return .noop
        }
        if !s.hasTriggeredPostExpirationSwitcher && !s.freePassUsed {
            return .triggerFreePass
        }
        if !s.announcedExpiry && !s.userOptedOut {
            return .showExpiration
        }
        if (34...36).contains(s.daysSinceTrialStart) && !s.hasSeenDay35 && !s.userOptedOut && s.recentIntent &&
            !s.messageShownToday {
            return .showDay35Final
        }
        return .noop
    }

    // Focusing a selected window can change Spaces during the dismissal delay.
    static func spaceChangeCancelsPendingPrompt(switcherIsShown: Bool, awaitingDismissalDelay: Bool) -> Bool {
        switcherIsShown || !awaitingDismissalDelay
    }

    static let day4TourDays = 3 ... 6

    static let badgeDotDays = 12 ... 13

    static func shouldShowBadgeDot(_ s: State) -> Bool {
        guard case .trial = s.license else { return false }
        return badgeDotDays.contains(s.daysSinceTrialStart)
    }
}

enum ProJourneyFeature: String, CaseIterable {
    case search, styles, shortcuts, autoSize
}

struct ProJourneyEvidence {
    var searches: Int?
    var extraShortcuts: Int?
    var adoptedStyle: Int?
    var usedAuto: Bool?

    func used(_ feature: ProJourneyFeature) -> Bool {
        switch feature {
        case .search: return (searches ?? 0) > 0
        case .styles: return adoptedStyle != nil
        case .shortcuts: return (extraShortcuts ?? 0) > 0
        case .autoSize: return usedAuto == true
        }
    }

    func openingFeature(requested: ProJourneyFeature?) -> ProJourneyFeature {
        requested ?? preferredFeature
    }

    var preferredFeature: ProJourneyFeature {
        if adoptedStyle != nil { return .styles }
        let searchCount = searches ?? 0
        let shortcutCount = extraShortcuts ?? 0
        if max(searchCount, shortcutCount) >= 2 {
            return shortcutCount > searchCount ? .shortcuts : .search
        }
        if usedAuto == true { return .autoSize }
        return ProJourneyFeature.allCases.first(where: used) ?? .autoSize
    }

    static func count(_ timestamps: [Int]?, start: Date?, end: Date?, now: Date) -> Int? {
        guard let timestamps, let start, let end, end >= start,
              start.isValidPersistedDate, end.isValidPersistedDate, now.isValidPersistedDate,
              start >= now.addingTimeInterval(-365 * 86400) else { return nil }
        let first = Int(start.timeIntervalSince1970)
        let expiry = Int(end.timeIntervalSince1970)
        let current = Int(now.timeIntervalSince1970)
        var count = 0
        for stamp in timestamps {
            guard stamp >= 0 else { return nil }
            if stamp >= first && stamp < expiry && stamp <= current { count += 1 }
        }
        return count
    }

    static func capture(styleIndex: Int, autoSize: Bool, previouslyDowngraded: Bool) -> (adoptedStyle: Int?, usedAuto: Bool?) {
        guard !previouslyDowngraded else { return (nil, nil) }
        return (styleIndex == 0 ? nil : styleIndex, autoSize)
    }

    static func captureShortcutIndex(_ lastUsed: Int, shortcutCount: Int) -> Int {
        (0 ..< shortcutCount).contains(lastUsed) ? lastUsed : 0
    }

    static func isMessageToday(_ last: Lookup<Date>, now: Date, calendar: Calendar) -> Bool {
        switch last {
        case .unknown: return true
        case .absent: return false
        case .present(let date): return date > now || calendar.isDate(date, inSameDayAs: now)
        }
    }

    static func hasRecentIntent(at date: Date?, now: Date) -> Bool {
        guard let date else { return false }
        return (0 ... 7 * 86400).contains(now.timeIntervalSince(date))
    }
}
