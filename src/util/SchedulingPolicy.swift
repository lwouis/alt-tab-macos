import Foundation

extension UInt64 {
    func deadline(after nanoseconds: UInt64) -> UInt64 {
        let sum = addingReportingOverflow(nanoseconds)
        return sum.overflow ? .max : sum.partialValue
    }
}

enum ThrottleDecision: Equatable {
    case runNow
    case scheduleTail(remainingNs: UInt64)
    case coalesce

    static func decide(lastFireNs: UInt64?, nowNs: UInt64, delayNs: UInt64, tailScheduled: Bool) -> ThrottleDecision {
        guard let last = lastFireNs, nowNs >= last else { return .runNow }
        let elapsed = nowNs - last
        if elapsed >= delayNs { return .runNow }
        return tailScheduled ? .coalesce : .scheduleTail(remainingNs: delayNs - elapsed)
    }
}

struct ThrottleSlot<Work> {
    private struct Tail {
        let due: UInt64
        var work: Work
    }

    private var window: (start: UInt64, tail: Tail?)?
    var lastFireNs: UInt64? { window?.start }
    var tailScheduled: Bool { window?.tail != nil }

    mutating func offer(_ work: Work, nowNs: UInt64, delayNs: UInt64) -> ThrottleDecision {
        let decision = ThrottleDecision.decide(lastFireNs: lastFireNs, nowNs: nowNs, delayNs: delayNs, tailScheduled: tailScheduled)
        switch decision {
        case .runNow: window = (nowNs, nil)
        case .scheduleTail(let remaining): window?.tail = Tail(due: nowNs.deadline(after: remaining), work: work)
        case .coalesce: window?.tail?.work = work
        }
        return decision
    }

    mutating func takeTail(nowNs: UInt64) -> Work? {
        guard let tail = window?.tail, nowNs >= tail.due else { return nil }
        window = (nowNs, nil)
        return tail.work
    }

    mutating func reset() { window = nil }
}

// Painting on the leading edge draws a partial catalogue and delays the rest of the same burst.
enum RepaintCoalescingPolicy {
    static let leadNs: UInt64 = 16_000_000
    static let minQuietNs: UInt64 = 16_000_000
    static let maxQuietNs: UInt64 = 200_000_000
    static let quietMultiplier: UInt64 = 4

    static func delayNs(nowNs: UInt64, notBeforeNs: UInt64) -> UInt64 {
        guard notBeforeNs > nowNs else { return leadNs }
        return max(leadNs, notBeforeNs - nowNs)
    }

    static func quietAfterNs(paintCostNs: UInt64) -> UInt64 {
        max(minQuietNs, min(paintCostNs, maxQuietNs / quietMultiplier) * quietMultiplier)
    }
}

enum RetryPolicy {
    static let backoffStepsNs: [UInt64] = [200_000_000, 1_000_000_000, 2_000_000_000, 5_000_000_000]
    static let giveUpAfterNs: UInt64 = 60_000_000_000

    static func backoffDelayNs(retryCount: Int) -> UInt64 {
        backoffStepsNs[min(max(0, retryCount), backoffStepsNs.count - 1)]
    }

    static func shouldGiveUp(elapsedSinceStartNs: UInt64) -> Bool {
        elapsedSinceStartNs >= giveUpAfterNs
    }
}

enum InactiveTabScanPolicy {
    static let retryIntervalMs = 3000
    // At cold launch Finder can take 80ms to answer the first few reads, then return a whole
    // group's tabs in 10ms. Leave time for window discovery before spending the rest (C-14/C-15).
    static let probeRecoveryMs = 350
    static let probeBudgetMs = AxTraversalPolicy.budgetMs / 3
    static let tabBarLookback: UInt64 = 48
    static let maxFruitlessMs = 3 * AxTraversalPolicy.budgetMs

    static func read<T>(_ mayStartIpc: () -> Bool, _ request: () throws -> T) -> T? {
        guard mayStartIpc() else { return nil }
        do {
            return try request()
        } catch AxError.appUnresponsive {
            guard mayStartIpc() else { return nil }
            return try? request()
        } catch {
            return nil
        }
    }

    // Finder 27.3 placed inactive roots at these offsets from the bar across six four-tab groups (C-17). Hints still require AX and WindowServer confirmation.
    static func finderCandidates(near bar: UInt64?) -> [UInt64] {
        guard let bar, bar >= 34, bar <= UInt64.max - 27 else { return [] }
        return [bar - 34, bar - 5, bar + 27]
    }

    // A 250 ms budget covered about 9,700 IDs. Start below the first known ID to include older inactive tabs.
    static let scanMargin: UInt64 = 4000

    static func scanStart(cursor: UInt64?, lowestKnownId: @autoclosure () -> UInt64?) -> UInt64 {
        if let cursor { return cursor }
        guard let anchor = lowestKnownId() else { return 0 }
        return anchor > scanMargin ? anchor - scanMargin : 0
    }

}

struct InactiveTabScanHistory {
    struct Slice {
        let start: UInt64
        let budgetMs: Double
        let resumeAfterMiss: UInt64?
        let preferred: [UInt64]
    }

    struct Situation: Equatable {
        let titles: [String]
        let windowSetVersion: UInt64

        init(_ titles: [String], _ windowSetVersion: UInt64) {
            self.titles = titles.sorted()
            self.windowSetVersion = windowSetVersion
        }

        func isRemainder(of previous: Self) -> Bool {
            guard titles.count <= previous.titles.count else { return false }
            var index = 0
            for title in titles {
                while index < previous.titles.count && previous.titles[index] < title { index += 1 }
                guard index < previous.titles.count, previous.titles[index] == title else { return false }
                index += 1
            }
            return true
        }
    }

    private enum Progress {
        case miss(Situation, group: UInt64?, resume: UInt64, spent: Double, retryHints: Bool)
        case partial(Situation, group: UInt64, resume: UInt64, fallback: UInt64?)
        case completed(Situation, group: UInt64?)
    }
    private var progress: Progress?

    func next(for key: Situation, availableMs: Double, tabGroup: UInt64? = nil,
              probeNearBar: Bool = false, lowestKnownId: @autoclosure () -> UInt64?) -> Slice? {
        guard availableMs.isFinite, availableMs > 0, !key.titles.isEmpty else { return nil }
        let budget = min(availableMs, InactiveTabScanPolicy.maxFruitlessMs)
        let probeBudget = min(budget, InactiveTabScanPolicy.probeBudgetMs)
        switch progress {
        case let .miss(previous, group, resume, spent, retryHints) where previous == key && group == tabGroup:
            let available = min(budget, InactiveTabScanPolicy.maxFruitlessMs - spent)
            guard available > 0 else { return nil }
            let hints = retryHints && probeNearBar ? InactiveTabScanPolicy.finderCandidates(near: group) : []
            return Slice(start: resume, budgetMs: available, resumeAfterMiss: nil, preferred: hints)
        case let .partial(previous, group, resume, fallback) where group == tabGroup && key.isRemainder(of: previous):
            // With one probe left, continuing above the cursor can strand an older sibling until refill.
            if probeNearBar, let fallback, budget <= InactiveTabScanPolicy.probeBudgetMs {
                return Slice(start: fallback, budgetMs: budget, resumeAfterMiss: nil, preferred: [])
            }
            return Slice(start: resume, budgetMs: fallback == nil ? budget : probeBudget, resumeAfterMiss: fallback, preferred: [])
        case let .completed(previous, group) where previous == key && group == tabGroup:
            break
        default:
            let lookback = InactiveTabScanPolicy.tabBarLookback
            if probeNearBar, let tabGroup, tabGroup > lookback {
                let start = InactiveTabScanPolicy.scanStart(cursor: nil, lowestKnownId: lowestKnownId())
                if tabGroup - lookback > start {
                    return Slice(start: tabGroup - lookback, budgetMs: probeBudget, resumeAfterMiss: start,
                                 preferred: InactiveTabScanPolicy.finderCandidates(near: tabGroup))
                }
                return Slice(start: start, budgetMs: budget, resumeAfterMiss: nil, preferred: [])
            }
        }
        let start = InactiveTabScanPolicy.scanStart(cursor: nil, lowestKnownId: lowestKnownId())
        return Slice(start: start, budgetMs: budget, resumeAfterMiss: nil, preferred: [])
    }

    mutating func record(_ key: Situation, adopted: Int, sweptTo: UInt64, budgetMs: Double,
                         fallbackAfterMiss: UInt64? = nil, tabGroup: UInt64? = nil) {
        if adopted == 0 {
            var spent = budgetMs
            if case let .miss(previous, group, _, used, _) = progress, previous == key, group == tabGroup {
                spent += used
            }
            if sweptTo == .max && fallbackAfterMiss == nil { spent = InactiveTabScanPolicy.maxFruitlessMs }
            // The first window query can consume the whole probe before any ID is visited.
            // Keep the older-ID fallback, but try the three local hints first within that same budget.
            let retryHints = fallbackAfterMiss != nil && tabGroup.map {
                $0 >= InactiveTabScanPolicy.tabBarLookback && sweptTo == $0 - InactiveTabScanPolicy.tabBarLookback
            } == true
            progress = .miss(key, group: tabGroup, resume: fallbackAfterMiss ?? sweptTo, spent: spent, retryHints: retryHints)
        } else if let tabGroup, adopted < key.titles.count {
            progress = .partial(key, group: tabGroup, resume: sweptTo, fallback: fallbackAfterMiss)
        } else {
            progress = .completed(key, group: tabGroup)
        }
    }
}

struct TabScanTarget<Owner: AnyObject> {
    private let requester: WindowReference<Owner>
    let token: TabGroupToken?

    init?(_ wid: UInt32, in windows: [UInt32: Owner], observation: TabGroupObservation) {
        guard let requester = WindowReference(wid, in: windows), observation != .standalone else { return nil }
        self.requester = requester
        token = observation.token
    }

    func isCurrent(in windows: [UInt32: Owner], observation: TabGroupObservation) -> Bool {
        requester.isCurrent(in: windows) && observation != .standalone && token == observation.token
    }
}

final class InactiveTabScanQueue {
    final class Wait {}
    enum Next { case idle, wait(Double), awaitBar(Wait), scan(UInt32, budgetMs: Double) }

    private enum Phase { case idle, running, awaiting(Wait), resumed }

    private struct Requests {
        private var order = ArraySlice<UInt32>()
        private var members = Set<UInt32>()
        var isEmpty: Bool { order.isEmpty }

        func contains(_ wid: UInt32) -> Bool { members.contains(wid) }

        mutating func insert(_ wid: UInt32) {
            if members.insert(wid).inserted { order.append(wid) }
        }

        mutating func cancel(_ wid: UInt32) {
            if members.remove(wid) != nil { order.removeAll { $0 == wid } }
        }

        mutating func pop() -> UInt32? {
            guard let wid = order.popFirst() else { return nil }
            members.remove(wid)
            if order.isEmpty { order = [] }
            return wid
        }
    }

    private var phase = Phase.idle
    private var pending = Requests()
    private var retries = Requests()
    private var acquisitions = [(wid: UInt32, acquire: () -> Void)]()
    private var staged = Set<UInt32>()
    private var unreadTwins = Set<UInt32>()
    private var refillAt = 0.0
    private var usedStartupRecovery = false
    private var remaining = 0.0
    private let firstScanAt: Double
    let isFinder: Bool

    init(bundleIdentifier: String?, registeredAtMs: Double) {
        // On a busy cold launch Finder answered four IDs in 85 ms while acquiring its visible windows (C-16).
        isFinder = bundleIdentifier == "com.apple.finder"
        firstScanAt = registeredAtMs + (isFinder ? 1000 : 0)
    }

    func offer(_ wid: UInt32) -> Bool {
        guard WindowNumber.isValid(wid) else { return false }
        if !retries.contains(wid) { pending.insert(wid) }
        switch phase {
        case .running, .resumed: return false
        case .idle: phase = .running
        case .awaiting: phase = .resumed
        }
        return true
    }

    func cancel(_ wid: UInt32) {
        pending.cancel(wid)
        retries.cancel(wid)
        unreadTwins.remove(wid)
        if staged.remove(wid) != nil { acquisitions.removeAll { $0.wid == wid } }
    }

    // Finder windows may share frame and titles. Publishing one group's matches during the next
    // probe can remove a same-named tab from its outstanding titles (C-17).
    func stage(_ wid: UInt32, acquire: @escaping () -> Void) {
        guard WindowNumber.isValid(wid), staged.insert(wid).inserted else { return }
        acquisitions.append((wid, acquire))
    }

    func trackedIncludingStaged(_ tracked: Set<UInt32>) -> Set<UInt32> {
        staged.isEmpty ? tracked : tracked.union(staged)
    }

    private func publish() {
        phase = .running
        unreadTwins.removeAll(keepingCapacity: true)
        let batch = acquisitions
        acquisitions = []
        staged.removeAll(keepingCapacity: true)
        for item in batch { item.acquire() }
    }

    func retryAfterProbes(_ wid: UInt32) {
        guard WindowNumber.isValid(wid) else { return }
        pending.cancel(wid)
        retries.insert(wid)
    }

    func expectBar(_ wid: UInt32) {
        if WindowNumber.isValid(wid) { unreadTwins.insert(wid) }
    }

    func resumeAfterBarTimeout(_ token: Wait) -> Bool {
        guard case .awaiting(let current) = phase, token === current else { return false }
        phase = .resumed
        return true
    }

    func next(nowMs: Double) -> Next {
        switch phase {
        case .idle, .awaiting: return .idle
        case .running, .resumed: break
        }
        // A slow reply can finish the first bar but leave no time for the next one.
        // Use the same startup allowance as a retry, before publishing same-named tabs.
        if !pending.isEmpty && remaining <= 0 && nowMs < refillAt { recoverAtStartup(nowMs: nowMs) }
        // Finder can report the second window's bar just after the first probe (C-17).
        if case .running = phase, pending.isEmpty, retries.isEmpty, !staged.isEmpty,
           nowMs < refillAt, !unreadTwins.isEmpty, remaining > 0 || canRecoverAtStartup(nowMs: nowMs) {
            let wait = Wait()
            phase = .awaiting(wait)
            return .awaitBar(wait)
        }
        if pending.isEmpty || remaining <= 0 || nowMs >= refillAt { publish() }
        if pending.isEmpty && !retries.isEmpty {
            recoverAtStartup(nowMs: nowMs)
            pending = retries
            retries = Requests()
            return .wait(Double(InactiveTabScanPolicy.probeRecoveryMs) / 1000)
        }
        guard !pending.isEmpty else { phase = .idle; return .idle }
        if nowMs < firstScanAt { return .wait((firstScanAt - nowMs) / 1000) }
        if nowMs >= refillAt {
            remaining = AxTraversalPolicy.budgetMs
            refillAt = nowMs + Double(InactiveTabScanPolicy.retryIntervalMs)
        }
        guard remaining > 0 else { return .wait((refillAt - nowMs) / 1000) }
        guard let wid = pending.pop() else { phase = .idle; return .idle }
        unreadTwins.remove(wid)
        return .scan(wid, budgetMs: remaining)
    }

    private func canRecoverAtStartup(nowMs: Double) -> Bool {
        isFinder && !usedStartupRecovery && nowMs < firstScanAt + Double(InactiveTabScanPolicy.retryIntervalMs) &&
            remaining < InactiveTabScanPolicy.probeBudgetMs
    }

    private func recoverAtStartup(nowMs: Double) {
        guard canRecoverAtStartup(nowMs: nowMs) else { return }
        remaining = InactiveTabScanPolicy.probeBudgetMs
        usedStartupRecovery = true
    }

    func spent(_ milliseconds: Double) {
        if milliseconds > 0 { remaining = max(0, remaining - milliseconds) }
    }
}

struct MissingTabTitles {
    private var counts: [String: Int]
    private(set) var adopted = 0

    init(_ titles: [String]) { counts = titles.reduce(into: [:]) { $0[$1, default: 0] += 1 } }

    func needs(_ title: String) -> Bool { counts[title] != nil }

    // A single WindowServer call for the first hint can outlast the entire probe (C-15).
    mutating func confirmHints<Element, Row>(_ hints: [(UInt32, Element, String)], mayStart: () -> Bool,
        query: ([UInt32]) -> [UInt32: Row], adopt: (Row, Element, String) -> Bool) -> Bool {
        guard !hints.isEmpty, mayStart() else { return false }
        let rows = query(hints.map { $0.0 })
        for (wid, element, title) in hints {
            guard let row = rows[wid] else { continue }
            if consider(title, adopt: { adopt(row, element, title) }) { return true }
        }
        return false
    }

    mutating func consider(_ title: String, adopt: () -> Bool) -> Bool {
        guard let count = counts[title], adopt() else { return false }
        counts[title] = count == 1 ? nil : count - 1
        adopted += 1
        return counts.isEmpty
    }
}

// On a four-window desktop, twelve ineligible surfaces accounted for 82,167 of 82,221 AX calls.
struct SurfaceAcquisitionPolicy {
    enum Coverage { case complete, partial }
    enum Decision { case retry, keep, dropUndescribedCandidate }

    private struct Failure {
        var count = 0
        var coverage = Coverage.complete
    }

    static let maxAttemptsPerSituation = 3
    private(set) var version: UInt64 = 0
    private var failures = [UInt32: Failure]()
    private var confirmedClosed = Set<UInt32>()

    mutating func resetAttempts() {
        version &+= 1
        failures.removeAll(keepingCapacity: true)
    }

    mutating func confirmedClose(_ wid: UInt32) {
        confirmedClosed.insert(wid)
        failures[wid] = nil
    }

    func isClosed(_ wid: UInt32) -> Bool { confirmedClosed.contains(wid) }

    mutating func listed(_ all: Set<UInt32>, visible: Set<UInt32>) {
        if !confirmedClosed.isEmpty {
            confirmedClosed.formIntersection(all)
            confirmedClosed.subtract(visible)
        }
        if !failures.isEmpty { failures = failures.filter { all.contains($0.key) } }
    }

    mutating func acquired(_ wid: UInt32) {
        confirmedClosed.remove(wid)
        failures[wid] = nil
    }

    func shouldAttempt(_ wid: UInt32) -> Bool {
        !isClosed(wid) && (failures[wid]?.count ?? 0) < Self.maxAttemptsPerSituation
    }

    mutating func failed(_ wid: UInt32, at issued: UInt64, coverage: Coverage) -> Decision {
        guard version == issued, shouldAttempt(wid) else { return .keep }
        var record = failures[wid] ?? Failure()
        record.count += 1
        if coverage == .partial { record.coverage = .partial }
        failures[wid] = record
        guard record.count == Self.maxAttemptsPerSituation else { return .retry }
        return record.coverage == .complete ? .dropUndescribedCandidate : .keep
    }
}

// One IPC may finish after the deadline. The next one must check the budget before starting.
enum AxTraversalPolicy {
    static let budgetMs: Double = 250

    static func mayStartIpc(elapsedMs: Double, budget: Double = budgetMs) -> Bool {
        elapsedMs < budget
    }

    static func scan<Candidate>(from startId: UInt64, preferred: [UInt64] = [], budget: Double = budgetMs,
                                elapsedMs: @escaping () -> Double, whileNeeded: @escaping () -> Bool = { true },
                                candidate: (UInt64) -> Candidate?,
                                inspect: (Candidate, () -> Bool) -> Bool) -> UInt64 {
        func allowed() -> Bool { mayStartIpc(elapsedMs: elapsedMs(), budget: budget) && whileNeeded() }
        for id in preferred {
            guard allowed() else { return startId }
            if let element = candidate(id), inspect(element, { allowed() }) {
                return startId
            }
        }
        for id in startId..<UInt64.max {
            guard allowed() else { return id }
            var interrupted = false
            var stop = false
            if let element = candidate(id) {
                stop = inspect(element) {
                    let permitted = allowed()
                    interrupted = interrupted || !permitted
                    return permitted
                }
            }
            guard !interrupted else { return id }
            if stop { return id + 1 }
        }
        return UInt64.max
    }
}

// NSLock is available on macOS 12. All access, including snapshots, stays inside its critical section.
final class Locked<State> {
    private let lock = NSLock()
    private var state: State

    init(_ initial: State) { state = initial }

    @discardableResult
    @inline(__always) func withLock<T>(_ body: (inout State) -> T) -> T {
        lock.withLock { body(&state) }
    }

    var snapshot: State {
        get { withLock { $0 } }
        set { withLock { $0 = newValue } }
    }
}
