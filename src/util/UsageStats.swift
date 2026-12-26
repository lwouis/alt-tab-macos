import Foundation

enum UsageStats {
    private enum Metric: String, CaseIterable {
        case triggers, searches, triggersAppIcons, triggersTitles, triggersAutoSize, triggersExtraShortcuts
        var coverageKey: String { rawValue + ".reliableSince" }
    }

    private struct Ledger {
        private var entries = [Metric: UsageHistory]()
        private var dirty = Set<Metric>()
        private var defaults: UserDefaults? { UserDefaults(suiteName: "\(App.bundleIdentifier).usage") }
        var needsFlush: Bool { !dirty.isEmpty }

        mutating func history(_ metric: Metric) -> UsageHistory {
            if let history = entries[metric] { return history }
            let store = defaults
            let history = UsageHistory(store?.object(forKey: metric.rawValue), reliableSince: store?.object(forKey: metric.coverageKey))
            entries[metric] = history
            return history
        }

        mutating func record(_ metrics: [Metric], at timestamp: Int) {
            for metric in metrics {
                if entries[metric] == nil { _ = history(metric) }
                entries[metric]?.record(timestamp)
                dirty.insert(metric)
            }
        }

        mutating func prune(before cutoff: Int) {
            for metric in Metric.allCases {
                if entries[metric] == nil { _ = history(metric) }
                if entries[metric]?.prune(before: cutoff) == true { dirty.insert(metric) }
            }
            flush()
        }

        mutating func flush() {
            guard !dirty.isEmpty, let defaults else { return }
            for key in dirty {
                guard let entry = entries[key] else { continue }
                if let since = entry.reliableSince { defaults.set(since, forKey: key.coverageKey) }
                defaults.set(entry.timestamps, forKey: key.rawValue)
                if entry.reliableSince == nil, defaults.object(forKey: key.coverageKey) != nil {
                    defaults.removeObject(forKey: key.coverageKey)
                }
            }
            dirty.removeAll(keepingCapacity: true)
        }

        mutating func trialCount(_ key: Metric, start: Date?, end: Date?, now: Date) -> Int? {
            let trial = UserDefaults(suiteName: LicenseManager.defaultsSuiteName)
            let saved = "proJourney.trialCount.\(key.rawValue)"
            if let count = UsageHistory.integer(trial?.object(forKey: saved)) { return count }
            let events = history(key).trialEvents(since: start)
            let count = ProJourneyEvidence.count(events, start: start, end: end, now: now)
            if let end, now >= end, let count { trial?.set(count, forKey: saved) }
            return count
        }
    }

    private final class Journal {
        private let queue = DispatchQueue(label: "UsageStats.writeQueue", qos: .utility)
        private let ledger = Locked(Ledger())

        func record(_ metrics: [Metric]) {
            let stamp = Int(Date().timeIntervalSince1970)
            queue.async { [self] in
                let schedule = ledger.withLock { ledger in
                    let clean = !ledger.needsFlush
                    ledger.record(metrics, at: stamp)
                    return clean
                }
                if schedule {
                    queue.asyncAfter(deadline: .now() + 2) { [self] in ledger.withLock { $0.flush() } }
                }
            }
        }

        func read<Result>(_ query: @escaping (inout Ledger) -> Result,
                          then complete: @escaping (Result) -> Void) {
            queue.async { [self] in
                let answer = ledger.withLock(query)
                DispatchQueue.main.async { complete(answer) }
            }
        }

        func prune() {
            let cutoff = Int(Date().timeIntervalSince1970) - 365 * 86400
            queue.async { [self] in ledger.withLock { $0.prune(before: cutoff) } }
        }

        func flush() { queue.sync { ledger.withLock { $0.flush() } } }
    }

    private static let journal = Journal()
    private static var searchRecordedThisSession = false
    #if DEBUG
    static var qaEvidence: ProJourneyEvidence?
    static var qaPinned: [String: [Int]]?
    #endif

    static func recordTrigger(_ shortcutIndex: Int) {
        if case .trial = LicenseManager.shared.state, !LicenseManager.shared.isMocked {
            DispatchQueue.main.async { rememberTrialShortcut(shortcutIndex) }
        }
        var metrics = [Metric.triggers]
        if shortcutIndex > 0 && shortcutIndex < Preferences.maxShortcutCount {
            metrics.append(.triggersExtraShortcuts)
            SearchDiscoveryHint.shared.extraShortcutWasUsed()
        }
        switch Preferences.effectiveAppearanceStyle(shortcutIndex) {
        case .appIcons: metrics.append(.triggersAppIcons)
        case .titles: metrics.append(.triggersTitles)
        case .thumbnails: break
        }
        if Preferences.effectiveAppearanceSize(shortcutIndex) == .auto { metrics.append(.triggersAutoSize) }
        journal.record(metrics)
    }

    static func recordSearchIfFirst() {
        guard !searchRecordedThisSession else { return }
        searchRecordedThisSession = true
        SearchDiscoveryHint.shared.searchWasUsed()
        journal.record([.searches])
    }

    static func loadPreviousUsage(_ completion: @escaping (Bool?, Bool?) -> Void) {
        journal.read({ history in
            (history.history(.searches).previousUse, history.history(.triggersExtraShortcuts).previousUse)
        }) { completion($0.0, $0.1) }
    }

    private static func rememberTrialShortcut(_ index: Int) {
        let key = "proJourney.lastTrialShortcut"
        guard ProTransitionState.defaults.object(forKey: key) as? Int != index else { return }
        ProTransitionState.defaults.set(index, forKey: key)
    }

    static func resetSession() { searchRecordedThisSession = false }
    static func prune() { journal.prune() }
    static func flushNow() { journal.flush() }
    static func formatCount(_ n: Int) -> String { UsageStatsTestable.formatCount(n) }

    static func loadSummary(_ completion: @escaping (UsageHistory.Summary) -> Void) {
        let now = Date()
        #if DEBUG
        if let qaPinned {
            completion(UsageHistory.Summary(UsageHistory(qaPinned["triggers"] ?? []), through: now))
            return
        }
        #endif
        journal.read({ UsageHistory.Summary($0.history(.triggers), through: now) }, then: completion)
    }

    static func loadLateReminderUsage(months: Int, now: Date, completion: @escaping (LateReminderExperiment.Usage) -> Void) {
        let start = now.addingTimeInterval(-Double(months) * 30 * 86400)
        #if DEBUG
        if let qaPinned {
            completion(.init(months: months, count: LateReminderExperiment.Usage.count(qaPinned["triggers"] ?? [], months: months, now: now)))
            return
        }
        #endif
        journal.read({ ledger in
            let history = ledger.history(.triggers).complete(since: start)
            return LateReminderExperiment.Usage(months: months, count: LateReminderExperiment.Usage.count(history, months: months, now: now))
        }, then: completion)
    }

    static var trialPreferenceEvidence: ProJourneyEvidence {
        guard LicenseManager.shared.state != .proExpired else { return ProJourneyEvidence() }
        return ProJourneyEvidence(adoptedStyle: ProTransitionState.defaults.object(forKey: "proJourney.adoptedStyle") as? Int,
                                  usedAuto: ProTransitionState.defaults.object(forKey: "proJourney.usedAuto") as? Bool)
    }

    static func loadTrialEvidence(from preferences: ProJourneyEvidence = trialPreferenceEvidence,
                                  _ completion: @escaping (ProJourneyEvidence) -> Void) {
        guard LicenseManager.shared.state != .proExpired else { completion(ProJourneyEvidence()); return }
        #if DEBUG
        if let qaEvidence { completion(qaEvidence); return }
        if LicenseManager.shared.isMocked {
            completion(ProJourneyEvidence(searches: qaPinned?["searches"]?.count,
                                          extraShortcuts: qaPinned?["triggersExtraShortcuts"]?.count))
            return
        }
        #endif
        let start = LicenseManager.shared.trialStartDate
        let end = start?.addingTimeInterval(Double(LicenseManager.trialDuration) * 86400)
        let now = LicenseManager.shared.clock.now
        journal.read({ ledger in
            ProJourneyEvidence(searches: ledger.trialCount(.searches, start: start, end: end, now: now),
                               extraShortcuts: ledger.trialCount(.triggersExtraShortcuts, start: start, end: end, now: now),
                               adoptedStyle: preferences.adoptedStyle, usedAuto: preferences.usedAuto)
        }, then: completion)
    }
}
