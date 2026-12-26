import Foundation

struct TrialDays: Equatable {
    static let duration = 14
    let remaining: Int

    init?(elapsed: Int) {
        guard elapsed < Self.duration else { return nil }
        remaining = Self.duration - max(0, elapsed)
    }
}

enum LicenseState: Equatable {
    case unavailable
    case trialNotStarted
    case trial(TrialDays)
    case pro
    case proExpired
    case trialExpired

    static func trial(afterDays elapsed: Int) -> LicenseState {
        TrialDays(elapsed: elapsed).map(Self.trial) ?? .trialExpired
    }

    var isPending: Bool { self == .trialNotStarted || self == .unavailable }

    var isProAvailable: Bool {
        switch self {
        case .trial, .pro: return true
        case .unavailable, .trialNotStarted, .proExpired, .trialExpired: return false
        }
    }

    var isProLocked: Bool { self == .trialExpired || self == .proExpired }

    enum UpgradePage {
        case enterKey, discover, manage
    }

    var upgradePage: UpgradePage {
        switch self {
        case .unavailable, .trialNotStarted: .enterKey
        case .trial, .trialExpired, .proExpired: .discover
        case .pro: .manage
        }
    }

    var debugProfileLabel: String {
        switch self {
        case .unavailable: return "Unavailable"
        case .trialNotStarted: return "Setup"
        case .trial: return "Trial"
        case .pro: return "Pro"
        case .proExpired, .trialExpired: return "Free"
        }
    }

    var appcastTier: String {
        switch self {
        case .unavailable, .trialNotStarted: return ""
        case .trial: return "trial"
        case .pro: return "pro"
        case .proExpired: return "proExpired"
        case .trialExpired: return "trialExpired"
        }
    }
}

extension Lookup where Value == Date {
    init(storedDate raw: Any?) {
        guard let raw else { self = .absent; return }
        guard let date = raw as? Date, date.isValidPersistedDate else { self = .unknown; return }
        self = .present(date)
    }

    init(unixSeconds raw: Any?) {
        guard let raw else { self = .absent; return }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { self = .unknown; return }
        let date = Date(timeIntervalSince1970: number.doubleValue)
        self = date.isValidPersistedDate ? .present(date) : .unknown
    }
}

extension Date {
    var isValidPersistedDate: Bool {
        timeIntervalSince1970.isFinite && self >= .distantPast && self <= .distantFuture
    }
}
