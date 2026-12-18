import Foundation

/// Pure scheduling decisions extracted from `Throttler` / `ThrottlerWithKey` and `AXCallScheduler`, so the
/// timing logic is unit-testable without real clocks or queues (same pattern as `SelectionResolver` /
/// `AxQueryRouting`). The owners keep the actual clock reads + queue dispatch; they just branch on these.

/// The coalescing decision for one `throttleOrProceed` call: leading-edge runs immediately; calls within
/// the window collapse to a single trailing run.
enum ThrottleDecision: Equatable {
    case runNow                            // leading edge (or window already elapsed): run now, (re)start the window
    case scheduleTail(remainingNs: UInt64) // within window, no trailing run pending yet: schedule one after `remaining`
    case coalesce                          // within window, a trailing run is already pending: it now runs this call's work instead

    static func decide(lastFireNs: UInt64?, nowNs: UInt64, delayNs: UInt64, tailScheduled: Bool) -> ThrottleDecision {
        // first call ever, or a (practically impossible) backwards clock → treat as a fresh leading edge
        guard let last = lastFireNs, nowNs >= last else { return .runNow }
        let elapsed = nowNs - last
        if elapsed >= delayNs { return .runNow }
        return tailScheduled ? .coalesce : .scheduleTail(remainingNs: delayNs - elapsed)
    }
}

/// One throttle key's state: when it last ran, and the work its pending tail will run.
///
/// **The tail runs the LATEST work offered, never the one that scheduled it.** Callers hand in closures that
/// carry values (`Applications.applyObservedTitle` carries the title an app just announced), so a tail that
/// kept the closure it was scheduled with applied the second title of a burst and dropped the last one. The
/// window then kept a stale or empty title until something re-read it (#6047).
struct ThrottleSlot<Work> {
    private(set) var lastFireNs: UInt64?
    private var pending: Work?
    private var dueNs: UInt64 = 0

    var tailScheduled: Bool { pending != nil }

    /// `.runNow`: the caller runs `work` itself. `.scheduleTail`: the caller schedules one `takeTail` after
    /// `remainingNs`. `.coalesce`: nothing to do, the tail already scheduled will run `work`.
    ///
    /// A `.runNow` while a tail is still queued (its deadline passed but its queue has not got to it yet)
    /// empties the slot, so that late tail finds nothing and cannot land older work over this one.
    mutating func offer(_ work: Work, nowNs: UInt64, delayNs: UInt64) -> ThrottleDecision {
        let decision = ThrottleDecision.decide(lastFireNs: lastFireNs, nowNs: nowNs, delayNs: delayNs, tailScheduled: tailScheduled)
        switch decision {
            case .runNow:
                lastFireNs = nowNs
                pending = nil
            case .scheduleTail(let remaining):
                dueNs = nowNs &+ remaining
                pending = work
            case .coalesce: pending = work
        }
        return decision
    }

    /// The tail fired: hand back the latest work offered, and restart the window from now.
    mutating func takeTail(nowNs: UInt64) -> Work? {
        // A timer left on a busy queue can wake after reset or a new leading edge.
        guard nowNs >= dueNs, let work = pending else { return nil }
        pending = nil
        lastFireNs = nowNs
        return work
    }

    /// **Back to never having run**, so the next call is a leading edge again, and the tail already queued
    /// for the old window finds nothing. For a throttle whose window is only meant to span one episode: a
    /// quiet period carried into the next one delays the first call of that one by up to the whole delay,
    /// with nothing in between for it to have coalesced.
    mutating func reset() {
        lastFireNs = nil
        pending = nil
    }
}

/// Timing for catalogue changes in the open switcher (see `RepaintCoalescer`).
///
/// Trailing edge, not leading: a repaint is scheduled one frame out and everything arriving before it
/// collapses into it. A leading edge paints on the FIRST event of a burst, which is the one moment the
/// model is least settled, and then has to paint again for the rest — measured over a QA pass (785
/// requests), the leading edge cost 392 paints where this costs 361, for 200ms of p90 latency instead of
/// 30ms. Bursts are the normal shape here, not the exception: an app with 34 windows quitting emits all
/// 34 `windowDestroyed` within 14ms.
///
/// The quiet period follows the measured paint cost, targeting a fifth of main-thread time until the
/// 200ms ceiling is reached. The ceiling favors fresh UI over that target when a paint exceeds 50ms.
enum RepaintCoalescingPolicy {
    /// One frame at 60Hz, unless a previous paint left a longer quiet period.
    static let leadNs: UInt64 = 16_000_000
    /// Floor and ceiling on the quiet period, whatever the measured cost says.
    static let minQuietNs: UInt64 = 16_000_000
    static let maxQuietNs: UInt64 = 200_000_000
    /// Quiet = 4x the last paint, subject to the floor and ceiling.
    static let quietMultiplier: UInt64 = 4

    /// How long from `now` until the repaint should run, given the floor a previous paint left behind.
    /// Never sooner than one frame, so a burst spread over several runloop turns still merges.
    static func delayNs(nowNs: UInt64, notBeforeNs: UInt64) -> UInt64 {
        let earliest = nowNs &+ leadNs
        guard notBeforeNs > earliest else { return leadNs }
        return notBeforeNs &- nowNs
    }

    /// The quiet period a paint of this cost buys.
    static func quietAfterNs(paintCostNs: UInt64) -> UInt64 {
        min(maxQuietNs, max(minQuietNs, paintCostNs &* quietMultiplier))
    }
}

/// Backoff + give-up policy for retrying an AX call against an unresponsive app.
enum RetryPolicy {
    static let backoffStepsNs: [UInt64] = [200_000_000, 1_000_000_000, 2_000_000_000, 5_000_000_000] // 200ms, 1s, 2s, 5s…
    static let giveUpAfterNs: UInt64 = 60_000_000_000 // 60s

    /// retry N uses step N, clamped to the last (so it stays at 5s); negative counts floor to the first step.
    static func backoffDelayNs(retryCount: Int) -> UInt64 {
        backoffStepsNs[min(max(0, retryCount), backoffStepsNs.count - 1)]
    }

    static func shouldGiveUp(elapsedSinceStartNs: UInt64) -> Bool {
        elapsedSinceStartNs >= giveUpAfterNs
    }
}

/// May we brute-force this app's AX tree for the inactive tabs its AXTabGroup named but we hold no window for
/// (`Applications.discoverInactiveTabs`)? An inactive tab appears in no CGS list, so this scan is the ONLY way
/// to adopt one — and it is expensive (a full walk of the app's accessibility tree), so it can't simply run on
/// every tab read.
///
/// The gate is per requesting window and keyed on its missing titles and the app's window set, because
/// that is what says whether anything has changed since we last looked: a tab getting adopted, opened or closed
/// moves the count or the titles. A new situation is always eligible.
///
/// **An attempt that adopted nothing must be RETRYABLE, which is where this went wrong.** The situation used to
/// be recorded before the scan even ran, and once recorded it was refused forever — so a single fruitless
/// attempt (the app's AX tree not ready yet, the classic at launch) permanently gave up on that situation, with
/// no retry and no later trigger. Measured live: 82 tab reads named untracked tabs and the scan
/// adopted nothing at all, while a run where the first attempt happened to land adopted 57.
///
/// So a situation gets a small number of attempts rather than exactly one. Bounded, because the fruitless case
/// is ORDINARY and not an error: Finder destroys a backgrounded tab's window, so its AXTabGroup routinely names
/// tabs that have no window to find (`testFinderTabsAllUntracked`) and no number of scans will ever resolve
/// them. The cap is what keeps that from re-walking the tree on every show forever.
enum InactiveTabScanPolicy {
    static let retryIntervalMs = 3000
    // At cold launch Finder can take 80ms to answer the first few reads, then return a whole
    // group's tabs in 10ms. Leave time for window discovery before spending the rest (C-14/C-15).
    static let probeRecoveryMs = 350
    static let tabBarLookback: UInt64 = 48
    static let maxFruitlessMs = 3 * AxTraversalPolicy.budgetMs

    /// Once the sweep passes this ID, a later slice may never visit it again. Retry only a busy
    /// reply. Checking the deadline again also leaves an interrupted ID at the resume cursor.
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

    // Finder on 27.3 placed inactive roots at these offsets from the bar across six
    // four-tab groups (C-17). These are search hints only. Every candidate needs the
    // same AX and WindowServer checks, and a miss leaves the whole region to search.
    static func finderCandidates(near bar: UInt64?) -> [UInt64] {
        guard let bar, bar >= 34, bar <= UInt64.max - 27 else { return [] }
        return [bar - 34, bar - 5, bar + 27]
    }

    /// How far BELOW an app's lowest known element id a sweep starts. Sized against the measured throughput
    /// (~9.7k ids per 250ms budget) so one attempt still covers a good stretch ABOVE the anchor too.
    static let scanMargin: UInt64 = 4000

    /// **Where to begin the brute-force sweep, which is what actually decides whether it finds anything.** The
    /// scan walks AXUIElementIDs one by one under a wall-clock budget, so it covers a WINDOW of the id space,
    /// never the space — and starting at 0 pointed that window at wherever the app was hours ago. Measured live
    /// (2026-07-30): three attempts covered ids 0..<30000 and adopted nothing, while Finder's window elements
    /// sat at ~31000 — stopping just short, every time, forever.
    ///
    /// A tab's window element is minted when the tab is, so an app's windows cluster in a narrow band, and a
    /// window we already track names that band. Anchor a margin below it (the tabs we are missing are usually
    /// OLDER than the active tab that named them) and the same 250ms lands on them immediately. A `cursor` from
    /// a previous fruitless attempt wins, so retries make progress instead of re-walking what already failed.
    static func scanStart(cursor: UInt64?, lowestKnownId: @autoclosure () -> UInt64?) -> UInt64 {
        if let cursor { return cursor }
        guard let anchor = lowestKnownId() else { return 0 }
        return anchor > scanMargin ? anchor - scanMargin : 0
    }

}

/// The cursor belongs to the window asking for these titles. A neighbouring window starts at its own
/// anchor even if its tabs preceded the last match in this window's sweep.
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
    }

    private var situation: Situation?
    private var fruitlessMs = 0.0
    private var cursor: UInt64?
    private var group: UInt64?
    private var partial = false
    private var broadStart: UInt64?

    private func sameSearch(_ key: Situation, _ tabGroup: UInt64?) -> Bool {
        group == tabGroup && situation == key
    }

    func next(for key: Situation, availableMs: Double, tabGroup: UInt64? = nil,
              probeNearBar: Bool = false, lowestKnownId: @autoclosure () -> UInt64?) -> Slice? {
        let spent = sameSearch(key, tabGroup) ? fruitlessMs : 0
        let budget = min(availableMs, InactiveTabScanPolicy.maxFruitlessMs - spent)
        guard budget > 0 else { return nil }
        let resume: Bool
        if partial {
            // Adoption is asynchronous. A different bar can have identical pending titles and window-set version.
            resume = group == tabGroup && situation.map { key.titles.difference(from: $0.titles).insertions.isEmpty } == true
        } else {
            resume = sameSearch(key, tabGroup)
        }
        let start = InactiveTabScanPolicy.scanStart(cursor: resume ? cursor : nil, lowestKnownId: lowestKnownId())
        let probeBudget = min(budget, AxTraversalPolicy.budgetMs / 3)
        // A match near the bar says nothing about older tabs below the probe's starting ID.
        // Continue locally while finding tabs, then return to the skipped region on the first miss.
        if resume, let broadStart {
            return Slice(start: start, budgetMs: probeBudget, resumeAfterMiss: broadStart, preferred: [])
        }
        // A newly discovered Finder tab bar can be near its missing windows while the ordinary
        // sweep starts thousands of elements earlier. Give it a third of one shared slice (C-16).
        let lookback = InactiveTabScanPolicy.tabBarLookback
        if probeNearBar, !resume, let tabGroup, tabGroup > lookback, tabGroup - lookback > start {
            return Slice(start: tabGroup - lookback, budgetMs: probeBudget, resumeAfterMiss: start,
                         preferred: InactiveTabScanPolicy.finderCandidates(near: tabGroup))
        }
        return Slice(start: start, budgetMs: budget, resumeAfterMiss: nil, preferred: [])
    }

    /// A fruitless traversal used its whole slice. A window that inherited only a few milliseconds
    /// keeps the rest of its retry allowance. A partial match keeps the cursor for the same bar.
    mutating func record(_ key: Situation, adopted: Int, sweptTo: UInt64, budgetMs: Double,
                         fallbackAfterMiss: UInt64? = nil, tabGroup: UInt64? = nil) {
        fruitlessMs = adopted == 0 ? (sameSearch(key, tabGroup) ? fruitlessMs : 0) + budgetMs : 0
        if sweptTo == UInt64.max && adopted == 0 && fallbackAfterMiss == nil { fruitlessMs = InactiveTabScanPolicy.maxFruitlessMs }
        situation = key
        group = tabGroup
        partial = adopted > 0 && adopted < key.titles.count && tabGroup != nil
        broadStart = partial ? fallbackAfterMiss : nil
        cursor = adopted == 0 ? (fallbackAfterMiss ?? sweptTo) : (partial ? sweptTo : nil)
    }
}

/// One worker per app shares a traversal budget across its requesting windows. A short successful search
/// leaves time for the next window immediately. A large or unresponsive app still gets at most one slice
/// of new work per interval, plus an IPC already in flight at the deadline.
struct InactiveTabScanQueue {
    enum Next { case idle, wait(Double), awaitBar(UInt64), scan(UInt32, budgetMs: Double) }
    private var pending = [UInt32]()
    private var retries = [UInt32]()
    private var acquisitions = [(wid: UInt32, acquire: () -> Void)]()
    private var waitingForBar = false
    private var unreadTwins = Set<UInt32>()
    private var publication = UInt64(0)
    private var active = false
    private var refillAt = 0.0
    private var remaining = 0.0
    private let firstScanAt: Double

    let isFinder: Bool

    init(bundleIdentifier: String?, registeredAtMs: Double) {
        // On a busy cold launch Finder answered four IDs in 85ms while its normal windows
        // were being acquired. Reserve the shared budget for after that first second (C-16).
        isFinder = bundleIdentifier == "com.apple.finder"
        firstScanAt = registeredAtMs + (isFinder ? 1000 : 0)
    }

    mutating func offer(_ wid: UInt32) -> Bool {
        if !pending.contains(wid) && !retries.contains(wid) { pending.append(wid) }
        guard !active else { return false }
        active = true
        return true
    }

    // Two Finder windows can share both frame and titles. Publishing one group's matches
    // during the next probe can remove a same-named tab from its outstanding titles (C-17).
    mutating func stage(_ wid: UInt32, acquire: @escaping () -> Void) {
        acquisitions.append((wid, acquire))
    }

    func trackedIncludingStaged(_ tracked: Set<UInt32>) -> Set<UInt32> {
        guard !acquisitions.isEmpty else { return tracked }
        return tracked.union(acquisitions.map(\.wid))
    }

    private mutating func publish() {
        waitingForBar = false
        unreadTwins.removeAll()
        let batch = acquisitions
        acquisitions = []
        for item in batch { item.acquire() }
    }

    mutating func retryAfterProbes(_ wid: UInt32) {
        pending.removeAll { $0 == wid }
        if !retries.contains(wid) { retries.append(wid) }
    }

    mutating func expectBar(_ wid: UInt32) {
        unreadTwins.insert(wid)
    }

    mutating func resumeAfterBarTimeout(_ token: UInt64) -> Bool {
        guard waitingForBar, !active, token == publication else { return false }
        active = true
        return true
    }

    mutating func next(nowMs: Double) -> Next {
        // A visible Finder window can report its bar just after its twin's probe (C-17).
        // Its offer wakes the queue immediately. A standalone window gets one bounded wait.
        if pending.isEmpty, retries.isEmpty, !acquisitions.isEmpty, !waitingForBar,
           remaining > 0, nowMs < refillAt, !unreadTwins.isEmpty {
            waitingForBar = true
            active = false
            publication &+= 1
            return .awaitBar(publication)
        }
        if pending.isEmpty || remaining <= 0 || nowMs >= refillAt { publish() }
        if pending.isEmpty && !retries.isEmpty {
            pending = retries
            retries = []
            return .wait(Double(InactiveTabScanPolicy.probeRecoveryMs) / 1000)
        }
        guard !pending.isEmpty else {
            active = false
            return .idle
        }
        if nowMs < firstScanAt { return .wait((firstScanAt - nowMs) / 1000) }
        if nowMs >= refillAt {
            remaining = AxTraversalPolicy.budgetMs
            refillAt = nowMs + Double(InactiveTabScanPolicy.retryIntervalMs)
        }
        guard remaining > 0 else { return .wait((refillAt - nowMs) / 1000) }
        let wid = pending.removeFirst()
        unreadTwins.remove(wid)
        return .scan(wid, budgetMs: remaining)
    }

    mutating func spent(_ milliseconds: Double) { remaining -= milliseconds }
}

/// Native tab bars can contain repeated titles. Only a verified inactive window consumes one occurrence.
struct MissingTabTitles {
    private var counts: [String: Int]
    private(set) var adopted = 0

    init(_ titles: [String]) { counts = titles.reduce(into: [:]) { $0[$1, default: 0] += 1 } }

    func needs(_ title: String) -> Bool { counts[title] != nil }

    // A single WindowServer call for the first hint can outlast the entire probe (C-15).
    // Validate all hints from the same snapshot. Only verified windows consume a title.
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

/// May the inventory sweep spend a brute-force acquisition on this surface AGAIN
/// (`Applications.refreshWindowsViaWindowServer`)? Sibling of `InactiveTabScanPolicy`, same shape and for the
/// same reason: a bounded, situation-keyed budget over a scan that is expensive and routinely fruitless.
///
/// **The cost this exists to stop, measured live (2026-08-28, a 4-window desktop).** Before inventory
/// acquisition was batched by process, every WindowServer surface started its own wall-clock-capped remote
/// token sweep. Twelve non-window surfaces (Dock, Spotlight, Control Center, WallpaperAgent, BetterDisplay,
/// CopyQ, a Chrome surface, PAH_Extension) therefore occupied the 6-wide pool for ~550ms per show and issued
/// 82,167 of its 82,221 AX round trips. The inventory now shares one traversal across all eligible wids of a
/// process, but a repeatedly unresolved set is still ordinary and still needs a finite retry budget.
///
/// **Only the periodic SWEEP is gated, never an event.** A surface that changes state (order-in, move, focus,
/// Space join) reaches `Applications.discoverWindow` on its own event, and that path uses the cheap
/// `kAXWindows` route with no brute-force at all. So refusing the sweep cannot make a window undiscoverable;
/// it only stops re-asking a question three attempts have already answered.
///
/// The situation is the owning app's window-set version (`Windows.appWindowSetVersion`), because an app
/// gaining or losing a window is what plausibly makes a previously-unreachable element reachable — an app
/// still building its accessibility tree at launch moves it repeatedly, so a genuinely-slow app keeps
/// getting fresh budget rather than being written off on a startup race.
///
/// A window set is not the only thing that can move, so the caller drops its records outright at the two
/// other moments its verdicts stop meaning anything: the process starts answering accessibility after
/// answering nothing (`Applications.forgetAcquisitionFailures`), and it never records one reached while the
/// screen is locked, where every app publishes zero windows and the sweep would write off the whole machine
/// (#6031).
enum SurfaceAcquisitionPolicy {
    static let maxAttemptsPerSituation = 3

    static func shouldAttempt(recordedSituation: UInt64?, attempts: Int, situation: UInt64) -> Bool {
        guard recordedSituation == situation else { return true }
        return attempts < maxAttemptsPerSituation
    }

    /// The attempt count to store after a FAILED acquisition. A success records nothing — the caller drops
    /// the entry entirely, because a surface that acquired is a tracked window and the sweep skips it anyway.
    static func attemptsAfterFailure(previousAttempts: Int, sameSituation: Bool) -> Int {
        (sameSituation ? previousAttempts : 0) + 1
    }

    /// Whether the sweep has now DEFINITIVELY given up on a surface, as opposed to merely being between
    /// tries. `shouldAttempt` answers "ask again?"; this answers "will anything ever describe it, at this
    /// arrangement?", which is the question an admission resting on attention alone has been waiting on.
    ///
    /// Same threshold, deliberately: the give-up point must be the moment the sweep stops paying for the
    /// surface, or a caller could act on a verdict the sweep had not reached yet.
    static func hasGivenUp(attempts: Int) -> Bool {
        attempts >= maxAttemptsPerSituation
    }
}

/// Bounds private AXUIElementID traversal by elapsed time, not by an ID ceiling: callers that start at zero
/// must be able to reach high, sparse IDs while time remains. An IPC already in flight may finish after the
/// budget, but no subsequent IPC starts once the deadline has been observed.
enum AxTraversalPolicy {
    static let budgetMs: Double = 250

    static func mayStartIpc(elapsedMs: Double, budget: Double = budgetMs) -> Bool {
        elapsedMs < budget
    }

    /// Only fully inspected ids advance the resume cursor. A deadline refused between two IPCs leaves
    /// that candidate for the next slice.
    static func scan<Candidate>(from startId: UInt64, preferred: [UInt64] = [], budget: Double = budgetMs,
                                elapsedMs: @escaping () -> Double,
                                candidate: (UInt64) -> Candidate?,
                                inspect: (Candidate, () -> Bool) -> Bool) -> UInt64 {
        // An out-of-order probe cannot advance the contiguous resume cursor.
        for id in preferred {
            guard mayStartIpc(elapsedMs: elapsedMs(), budget: budget) else { return startId }
            if let element = candidate(id), inspect(element, { mayStartIpc(elapsedMs: elapsedMs(), budget: budget) }) {
                return startId
            }
        }
        for id in startId..<UInt64.max {
            guard mayStartIpc(elapsedMs: elapsedMs(), budget: budget) else { return id }
            var interrupted = false
            var stop = false
            if let element = candidate(id) {
                stop = inspect(element) {
                    let allowed = mayStartIpc(elapsedMs: elapsedMs(), budget: budget)
                    interrupted = interrupted || !allowed
                    return allowed
                }
            }
            guard !interrupted else { return id }
            if stop { return id + 1 }
        }
        return UInt64.max
    }
}

/// For independently published values. A read followed by a write is not an atomic update.
@propertyWrapper
final class LockedSnapshot<Value: Sendable> {
    private let lock = NSLock()
    private var value: Value

    init(wrappedValue: Value) { value = wrappedValue }

    var wrappedValue: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}
