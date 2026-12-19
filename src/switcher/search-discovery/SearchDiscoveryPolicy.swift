import Foundation

enum SearchDiscoveryPolicy {
    static let minimumWindows = 8
    static let searchFirstWindows = 25
    static let maximumExposures = 3
    static let cooldown: TimeInterval = 72 * 60 * 60
    static let displayDelay: TimeInterval = 1
    static let navigationQuietPeriod: TimeInterval = 0.5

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
        var hasShortcut = false
        var extraShortcut = false

        func isEligible(history: History) -> Bool {
            access.isEligible && windowCount >= (extraShortcut ? 3 : minimumWindows) && enabled && !optedOut
                && !searchActive && !blockedByOtherUI && hasShortcut
                && (extraShortcut ? history.hasUsedExtraShortcut == false : history.hasSearched == false)
        }
    }

    static func canDemonstrateActiveApp(activeWindows: Int, totalWindows: Int) -> Bool {
        activeWindows >= 2 && totalWindows > activeWindows
    }

    struct History {
        private(set) var hasSearched: Bool?
        var hasUsedExtraShortcut: Bool?
        var lastWasExtraShortcut = false
        private(set) var exposures: Int
        private(set) var lastExposure: Date?

        init(hasSearched: Bool? = nil, exposures: Int = 0, lastExposure: Date? = nil) {
            self.hasSearched = hasSearched
            self.exposures = exposures
            self.lastExposure = lastExposure
        }

        mutating func resolvePreviousSearch(_ used: Bool?) {
            // A late history read must not undo a search made since launch.
            if hasSearched != true { hasSearched = used }
        }

        mutating func recordSearch() { hasSearched = true }

        func prefersExtraShortcut(windowCount: Int, canSearch: Bool) -> Bool {
            guard hasUsedExtraShortcut == false else { return false }
            guard hasSearched == false, canSearch, windowCount >= minimumWindows else { return true }
            return exposures == 0 ? windowCount < searchFirstWindows : !lastWasExtraShortcut
        }

        func canPresent(at now: Date, messageShownToday: Bool = false) -> Bool {
            guard !messageShownToday, exposures >= 0, exposures < maximumExposures else { return false }
            guard let lastExposure else { return exposures == 0 }
            return now.timeIntervalSince(lastExposure) >= cooldown
        }

        mutating func recordExposure(at now: Date) {
            exposures += 1
            lastExposure = now
        }
    }

    final class Opportunity {
        private var scheduled = false
        private var cancelled = false
        var lastNavigationAt: TimeInterval?
        #if DEBUG
        var isPreview = false
        var previewsExtraShortcut = false
        #endif

        var recordsHistory: Bool {
            #if DEBUG
            return !isPreview
            #else
            return true
            #endif
        }

        func isEligible(context: Context, history: History) -> Bool {
            guard recordsHistory else {
                return !context.searchActive && !context.blockedByOtherUI && context.hasShortcut
            }
            return context.isEligible(history: history)
        }

        func schedule() -> Bool {
            guard !scheduled, !cancelled else { return false }
            scheduled = true
            return true
        }

        func cancel() { cancelled = true }

        func isReady(current: Opportunity?, now: TimeInterval) -> Bool {
            guard self === current, scheduled, !cancelled else { return false }
            return lastNavigationAt.map { now - $0 >= navigationQuietPeriod } ?? true
        }
    }

    struct Click {
        private var beganInside = false

        mutating func begin(inside: Bool) -> Bool {
            beganInside = inside
            return inside
        }

        mutating func end(inside: Bool) -> Bool {
            let passToAppKit = beganInside || inside
            beganInside = false
            return passToAppKit
        }
    }

    /// Above the switcher when it fits, else over its bottom edge. The window preview is ordered below the switcher, so it never matters.
    static func frame(size: CGSize, switcher: CGRect, visibleScreen: CGRect) -> CGRect? {
        let safe = visibleScreen.insetBy(dx: 8, dy: 8)
        guard size.width > 0, size.height > 0, size.width <= safe.width, size.height <= safe.height else { return nil }
        let x = min(max(switcher.midX - size.width / 2, safe.minX), safe.maxX - size.width)
        for y in [switcher.maxY + 8, max(switcher.minY + 16, safe.minY)] {
            let candidate = CGRect(origin: CGPoint(x: x, y: y), size: size)
            if safe.contains(candidate) { return candidate }
        }
        return nil
    }
}
