import Foundation
import CryptoKit

final class LateReminderExperiment {
    enum Arm: String { case treatment = "t", control = "c" }

    private static let prefix = "lateReminder."
    private let defaults: UserDefaults
    private let fingerprint: () -> String?
    private let scheduleCheckoutTimeout: (MainQueueAction) -> Void
    private var armCompletions = [(Arm?) -> Void]()

    struct Context {
        var now: Date
        var trialStart: Date?
        var isFree: Bool
        var optedOut: Bool
        var lastMessage: Lookup<Date>
        var calendar = Calendar.current

        var inPopulation: Bool {
            guard isFree, !optedOut, now.isValidPersistedDate, let trialStart, trialStart.isValidPersistedDate else { return false }
            return now.timeIntervalSince(trialStart) >= 63 * 86400
        }

        var quietForSevenDays: Bool {
            switch lastMessage {
            case .absent: return true
            case .unknown: return false
            case .present(let date): return now.timeIntervalSince(date) >= 7 * 86400
            }
        }
    }

    init(defaults: UserDefaults, fingerprint: @escaping () -> String? = {
        try? MachineFingerprint.get(keychain: SystemKeychain(service: LicenseManager.keychainService))
    }, scheduleCheckoutTimeout: @escaping (MainQueueAction) -> Void = {
        $0.schedule(at: .now() + 1)
    }) {
        self.defaults = defaults
        self.fingerprint = fingerprint
        self.scheduleCheckoutTimeout = scheduleCheckoutTimeout
    }

    // The dated prefix is a permanent experiment identifier. Only the assigned arm can leave this Mac.
    static func assign(_ fingerprint: String) -> Arm {
        let data = Data(("AltTab.late-reminder.2026-12-07.v1\0" + fingerprint).utf8)
        let digest = Array(SHA256.hash(data: data))
        return digest[0] & 0x80 == 0 ? .treatment : .control
    }

    // The Keychain fallback can block while the login Keychain is locked.
    func loadArm(_ completion: @escaping (Arm?) -> Void) {
        if let raw = defaults.object(forKey: Self.prefix + "arm") {
            completion((raw as? String).flatMap(Arm.init(rawValue:)))
            return
        }
        armCompletions.append(completion)
        guard armCompletions.count == 1 else { return }
        DispatchQueue.global(qos: .utility).async { [fingerprint] in
            let arm = fingerprint().map(Self.assign)
            DispatchQueue.main.async { [self] in
                let assignment: Arm?
                if let saved = defaults.object(forKey: Self.prefix + "arm") {
                    assignment = (saved as? String).flatMap(Arm.init(rawValue:))
                } else {
                    assignment = arm
                    if let arm { defaults.set(arm.rawValue, forKey: Self.prefix + "arm") }
                }
                let completions = armCompletions
                armCompletions.removeAll()
                completions.forEach { $0(assignment) }
            }
        }
    }

    func recordActivity(_ context: Context) {
        guard context.now.isValidPersistedDate, !usedToday(context) else { return }
        defaults.set(context.now, forKey: Self.prefix + "lastUseAt")
    }

    private func usedToday(_ context: Context) -> Bool {
        guard let last = defaults.object(forKey: Self.prefix + "lastUseAt") as? Date, last <= context.now else { return false }
        return context.calendar.isDate(last, inSameDayAs: context.now)
    }

    func canOffer(_ context: Context) -> Bool {
        context.inPopulation && usedToday(context) && context.quietForSevenDays &&
            defaults.object(forKey: Self.prefix + "opportunityAt") == nil
    }

    func canAttribute(_ context: Context) -> Bool {
        guard context.inPopulation, usedToday(context) else { return false }
        switch Lookup<Date>(storedDate: defaults.object(forKey: Self.prefix + "enrolledAt")) {
        case .present: return true
        case .absent: return context.quietForSevenDays
        case .unknown: return false
        }
    }

    func enroll(at now: Date) {
        guard defaults.object(forKey: Self.prefix + "enrolledAt") == nil else { return }
        defaults.set(now, forKey: Self.prefix + "enrolledAt")
    }

    func checkoutArm(context: @escaping () -> Context, completion: @escaping (Arm?) -> Void) {
        guard canAttribute(context()) else { completion(nil); return }
        var pending: ((Arm?) -> Void)? = completion
        let finish: (Arm?) -> Void = { [self] arm in
            guard let callback = pending else { return }
            pending = nil
            let current = context()
            guard let arm, canAttribute(current) else { callback(nil); return }
            enroll(at: current.now)
            callback(arm)
        }
        let timeout = MainQueueAction { finish(nil) }
        loadArm { arm in
            timeout.cancel()
            finish(arm)
        }
        if pending != nil { scheduleCheckoutTimeout(timeout) }
    }

    func consume(at now: Date) {
        enroll(at: now)
        guard defaults.object(forKey: Self.prefix + "opportunityAt") == nil else { return }
        defaults.set(now, forKey: Self.prefix + "opportunityAt")
    }

    struct Usage {
        let months: Int
        let count: Int?

        // The 360-day cap keeps the full comparison within 365 days of retained history.
        static func months(since start: Date, now: Date) -> Int? {
            guard start.isValidPersistedDate, now.isValidPersistedDate, now >= start else { return nil }
            return min(12, max(2, Int((now.timeIntervalSince(start) / (30 * 86400)).rounded())))
        }

        static func count(_ timestamps: [Int]?, months: Int, now: Date) -> Int? {
            guard (2...12).contains(months), let timestamps, now.isValidPersistedDate else { return nil }
            let start = now.addingTimeInterval(-Double(months) * 30 * 86400).timeIntervalSince1970
            let end = now.timeIntervalSince1970
            var count = 0
            for stamp in timestamps {
                guard stamp >= 0 else { return nil }
                if Double(stamp) >= start && Double(stamp) <= end { count += 1 }
            }
            return count
        }
    }
}
