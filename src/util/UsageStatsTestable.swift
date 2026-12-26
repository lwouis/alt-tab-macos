import Foundation

enum UsageStatsTestable {
    static func formatCount(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: count)) ?? "\(count)"
    }
}

struct UsageHistory {
    private enum Origin { case missing, complete, partial(since: Int) }
    private var origin: Origin
    private(set) var timestamps: [Int]

    init(_ raw: Any?, reliableSince: Any? = nil, now: Date = Date()) {
        timestamps = []
        guard raw != nil || reliableSince != nil else { origin = .missing; return }
        origin = .partial(since: Int(exactly: now.timeIntervalSince1970.rounded(.up)) ?? .max)
        guard let values = raw as? [NSNumber] else { return }
        var parsed = [Int]()
        parsed.reserveCapacity(values.count)
        for value in values {
            guard let stamp = Self.integer(value) else { return }
            parsed.append(stamp)
        }
        timestamps = parsed
        if let reliableSince {
            if let stamp = Self.integer(reliableSince) { origin = .partial(since: stamp) }
        } else {
            origin = .complete
        }
    }

    static func integer(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let value = Int(exactly: n), value >= 0 else { return nil }
        return value
    }

    var reliableSince: Int? {
        if case .partial(let since) = origin { return since }
        return nil
    }

    var previousUse: Bool? {
        if !timestamps.isEmpty { return true }
        return reliableSince == nil ? false : nil
    }

    func complete(since start: Date?) -> [Int]? {
        if let since = reliableSince, start.map({ $0.timeIntervalSince1970 >= Double(since) }) != true { return nil }
        return timestamps
    }

    func trialEvents(since start: Date?) -> [Int]? {
        if case .missing = origin { return nil }
        return complete(since: start)
    }

    mutating func record(_ stamp: Int) {
        if case .missing = origin { origin = .complete }
        timestamps.append(stamp)
    }

    mutating func prune(before cutoff: Int) -> Bool {
        let count = timestamps.count
        timestamps.removeAll { $0 < cutoff }
        if let since = reliableSince, since <= cutoff {
            origin = .complete
            return true
        }
        return timestamps.count != count
    }

    struct Summary: Equatable {
        let week: Int?
        let month: Int?
        let year: Int?

        init(_ history: UsageHistory, through date: Date) {
            guard let end = Int(exactly: date.timeIntervalSince1970.rounded(.down)), end >= 0 else {
                (week, month, year) = (nil, nil, nil)
                return
            }
            let w = end - 7 * 86400, m = end - 30 * 86400, y = end - 365 * 86400
            var weekly = 0, monthly = 0, yearly = 0
            for stamp in history.timestamps where stamp <= end && stamp >= y {
                yearly += 1
                guard stamp >= m else { continue }
                monthly += 1
                if stamp >= w { weekly += 1 }
            }
            let since = history.reliableSince ?? Int.min
            week = w >= since ? weekly : nil
            month = m >= since ? monthly : nil
            year = y >= since ? yearly : nil
        }
    }
}
