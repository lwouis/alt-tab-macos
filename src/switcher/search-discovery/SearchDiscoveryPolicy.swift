import Foundation

enum SearchDiscoveryPolicy {
    static let minimumWindows = 8
    static let searchFirstWindows = 25
    static let cooldown: TimeInterval = 72 * 60 * 60
    static let displayDelay: TimeInterval = 1
    static let navigationQuietPeriod: TimeInterval = 0.5

    enum Tip { case search, extraShortcut }

    struct Audience {
        private(set) var total = 0
        private var active = 0
        var canDemonstrateActiveApp: Bool { active >= 2 && active < total }

        init<Windows: Sequence>(_ windows: Windows, frontmost: pid_t?, eligibleOwner: (Windows.Element) -> pid_t?) {
            for window in windows {
                guard let owner = eligibleOwner(window) else { continue }
                total += 1
                if owner == frontmost { active += 1 }
            }
        }
    }

    enum Access {
        case trial(day: Int)
        case pro
        case locked

        var isEligible: Bool {
            switch self {
            case let .trial(day): return (1..<LicenseManager.trialDuration).contains(day) && day != 3
            case .pro: return false
            case .locked: return false
            }
        }
    }

    struct Context {
        var access: Access = .locked
        var windowCount = 0
        var enabled = true
        var optedOut = false
        var searchActive = false
        var blockedByOtherUI = false
        var tip: Tip?

        var canDisplay: Bool { !searchActive && !blockedByOtherUI && tip != nil }

        func isEligible(history: History) -> Bool {
            guard canDisplay, enabled, !optedOut, access.isEligible else { return false }
            switch tip {
            case .search: return windowCount >= minimumWindows && history.hasSearched == false
            case .extraShortcut: return windowCount >= 3 && history.hasUsedExtraShortcut == false
            case nil: return false
            }
        }
    }

    struct History {
        private enum Count: Int { case first = 1, second, third }
        private enum Budget {
            case unused
            case shown(Count, Date, Tip)
            case unknown
        }

        private var budget: Budget
        private(set) var hasSearched: Bool?
        private(set) var hasUsedExtraShortcut: Bool?

        init(hasSearched: Bool? = nil, usedExtra: Bool? = nil, exposures: Int? = 0,
             lastExposure: Date? = nil, lastTip: Tip = .search) {
            self.hasSearched = hasSearched
            hasUsedExtraShortcut = usedExtra
            if let exposures, let count = Count(rawValue: exposures), let date = lastExposure, date.timeIntervalSince1970.isFinite {
                budget = .shown(count, date, lastTip)
            } else if exposures == 0, lastExposure == nil, lastTip == .search {
                budget = .unused
            } else {
                budget = .unknown
            }
        }

        init(defaults: UserDefaults) {
            let count = defaults.object(forKey: "searchDiscovery.exposures")
            let date = defaults.object(forKey: "searchDiscovery.lastExposure")
            let previous = defaults.object(forKey: "searchDiscovery.lastWasExtra")
            self.init(hasSearched: defaults.bool(forKey: "searchDiscovery.hasSearched") ? true : nil,
                      usedExtra: defaults.bool(forKey: "searchDiscovery.usedExtra") ? true : nil,
                      exposures: count == nil ? 0 : UsageHistory.integer(count),
                      lastExposure: date as? Date, lastTip: previous as? Bool == true ? .extraShortcut : .search)
            if (date != nil && !(date is Date)) || (previous != nil && !(previous is Bool)) { budget = .unknown }
        }

        var exposures: Int? {
            switch budget {
            case .unused: return 0
            case .unknown: return nil
            case .shown(let count, _, _): return count.rawValue
            }
        }

        var lastExposure: Date? {
            if case .shown(_, let date, _) = budget { return date }
            return nil
        }

        mutating func resolvePreviousUsage(search: Bool?, extra: Bool?) {
            if hasSearched != true { hasSearched = search }
            if hasUsedExtraShortcut != true { hasUsedExtraShortcut = extra }
        }

        mutating func recordSearch() { hasSearched = true }
        mutating func recordExtraShortcut() { hasUsedExtraShortcut = true }

        func prefersExtraShortcut(windowCount: Int, canSearch: Bool) -> Bool {
            guard hasUsedExtraShortcut == false else { return false }
            guard hasSearched == false, canSearch, windowCount >= minimumWindows else { return true }
            switch budget {
            case .unused: return windowCount < searchFirstWindows
            case .shown(_, _, let previous): return previous == .search
            case .unknown: return false
            }
        }

        func canPresent(at now: Date, messageShownToday: Bool = false) -> Bool {
            guard !messageShownToday, now.timeIntervalSince1970.isFinite else { return false }
            switch budget {
            case .unused: return true
            case .unknown, .shown(.third, _, _): return false
            case .shown(_, let date, _): return now.timeIntervalSince(date) >= cooldown
            }
        }

        @discardableResult
        mutating func recordExposure(at now: Date, tip: Tip = .search) -> Bool {
            guard canPresent(at: now), let exposures, let next = Count(rawValue: exposures + 1) else { return false }
            budget = .shown(next, now, tip)
            return true
        }

        func persistUsage(in defaults: UserDefaults) {
            if hasSearched == true { defaults.set(true, forKey: "searchDiscovery.hasSearched") }
            if hasUsedExtraShortcut == true { defaults.set(true, forKey: "searchDiscovery.usedExtra") }
        }

        func persistExposure(in defaults: UserDefaults) {
            guard case .shown(let count, let date, let tip) = budget else { return }
            defaults.set(count.rawValue, forKey: "searchDiscovery.exposures")
            defaults.set(date, forKey: "searchDiscovery.lastExposure")
            defaults.set(tip == .extraShortcut, forKey: "searchDiscovery.lastWasExtra")
        }
    }

    final class Opportunity {
        private enum Phase { case available, scheduled, displayed, cancelled }
        private var phase = Phase.available
        var lastNavigationAt: TimeInterval?
        #if DEBUG
        var preview: Tip?
        #endif

        var recordsHistory: Bool {
            #if DEBUG
            return preview == nil
            #else
            return true
            #endif
        }

        func isEligible(context: Context, history: History) -> Bool {
            recordsHistory ? context.isEligible(history: history) : context.canDisplay
        }

        func schedule() -> Bool {
            guard phase == .available else { return false }
            phase = .scheduled
            return true
        }

        func cancel() { phase = .cancelled }

        func isReady(current: Opportunity?, now: TimeInterval) -> Bool {
            guard self === current, phase == .scheduled, now.isFinite else { return false }
            return lastNavigationAt.map { now - $0 >= navigationQuietPeriod } ?? true
        }

        func beginDisplay(current: Opportunity?, now: TimeInterval) -> Bool {
            guard isReady(current: current, now: now) else { return false }
            phase = .displayed
            return true
        }

        func isDisplayed(current: Opportunity?) -> Bool { self === current && phase == .displayed }
    }

    static func frame(size: CGSize, switcher: CGRect, visibleScreen: CGRect) -> CGRect? {
        guard switcher.isUsableWindowFrame, visibleScreen.isUsableWindowFrame,
              CGRect(origin: .zero, size: size).isUsableWindowFrame else { return nil }
        let safe = visibleScreen.insetBy(dx: 8, dy: 8)
        guard safe.isUsableWindowFrame, size.width <= safe.width, size.height <= safe.height else { return nil }
        let x = min(max(switcher.midX - size.width / 2, safe.minX), safe.maxX - size.width)
        for y in [switcher.maxY + 8, max(switcher.minY + 16, safe.minY)] {
            let candidate = CGRect(origin: CGPoint(x: x, y: y), size: size)
            if safe.contains(candidate) { return candidate }
        }
        return nil
    }
}
