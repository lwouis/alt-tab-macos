import XCTest

/// Pins the pure timing decisions of the AX scheduling layer — coalescing (leading + trailing + drop) and
/// retry backoff/give-up — deterministically, with no clocks or queues. The owners (`Throttler`,
/// `ThrottlerWithKey`, `AXCallScheduler`) branch on these, so keeping them green keeps that behavior fixed.
final class SchedulingPolicyTests: XCTestCase {

    // MARK: - A. ThrottleDecision

    func testThrottleFirstCallRunsNow() {
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: nil, nowNs: 1000, delayNs: 200, tailScheduled: false), .runNow)
    }

    func testThrottleAfterWindowRunsNow() {
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: 1000, nowNs: 1200, delayNs: 200, tailScheduled: false), .runNow) // elapsed == delay
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: 1000, nowNs: 5000, delayNs: 200, tailScheduled: true), .runNow)  // well past, even with a stale tail flag
    }

    func testThrottleWithinWindowSchedulesTail() {
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: 1000, nowNs: 1050, delayNs: 200, tailScheduled: false), .scheduleTail(remainingNs: 150))
    }

    func testThrottleWithinWindowWithPendingTailCoalesces() {
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: 1000, nowNs: 1050, delayNs: 200, tailScheduled: true), .coalesce)
    }

    func testThrottleClockGoingBackwardsRunsNow() {
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: 1000, nowNs: 500, delayNs: 200, tailScheduled: false), .runNow)
    }

    func testThrottleBurstCoalescesAfterOneTail() {
        // a live drag: leading call runs; the first follower schedules the single trailing run; the rest coalesce
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: nil, nowNs: 0, delayNs: 200, tailScheduled: false), .runNow)
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: 0, nowNs: 10, delayNs: 200, tailScheduled: false), .scheduleTail(remainingNs: 190))
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: 0, nowNs: 20, delayNs: 200, tailScheduled: true), .coalesce)
        XCTAssertEqual(ThrottleDecision.decide(lastFireNs: 0, nowNs: 30, delayNs: 200, tailScheduled: true), .coalesce)
    }

    // MARK: - A1. ThrottleSlot

    /// #6047: a page load retitles a Chrome window several times within 200ms, and the switcher must end on
    /// the last title, not the second one
    func testThrottleSlotTailRunsTheLatestWorkOfABurst() {
        var slot = ThrottleSlot<String>()
        XCTAssertEqual(slot.offer("A", nowNs: 0, delayNs: 200), .runNow)
        XCTAssertEqual(slot.offer("B", nowNs: 30, delayNs: 200), .scheduleTail(remainingNs: 170))
        XCTAssertEqual(slot.offer("C", nowNs: 60, delayNs: 200), .coalesce)
        XCTAssertEqual(slot.offer("D", nowNs: 90, delayNs: 200), .coalesce)
        XCTAssertEqual(slot.takeTail(nowNs: 200), "D")
    }

    func testThrottleSlotTailRestartsTheWindow() {
        var slot = ThrottleSlot<String>()
        _ = slot.offer("A", nowNs: 0, delayNs: 200)
        _ = slot.offer("B", nowNs: 30, delayNs: 200)
        XCTAssertEqual(slot.takeTail(nowNs: 200), "B")
        XCTAssertFalse(slot.tailScheduled)
        XCTAssertEqual(slot.offer("C", nowNs: 250, delayNs: 200), .scheduleTail(remainingNs: 150))
    }

    func testThrottleSlotTailWithNothingPendingRunsNothing() {
        var slot = ThrottleSlot<String>()
        _ = slot.offer("A", nowNs: 0, delayNs: 200)
        XCTAssertNil(slot.takeTail(nowNs: 200))
        XCTAssertEqual(slot.lastFireNs, 0)
    }

    /// the tail's deadline passed but its queue was busy, and a newer call ran on the leading edge first
    func testThrottleSlotLateTailCannotLandOlderWorkOverNewer() {
        var slot = ThrottleSlot<String>()
        _ = slot.offer("A", nowNs: 0, delayNs: 200)
        _ = slot.offer("B", nowNs: 30, delayNs: 200)
        XCTAssertEqual(slot.offer("C", nowNs: 500, delayNs: 200), .runNow)
        XCTAssertNil(slot.takeTail(nowNs: 510))
    }

    /// A reset leaves the slot as it was built: the next offer is a leading edge however recently the last
    /// one ran, and the tail queued for the window being abandoned finds nothing to run.
    func testThrottleSlotResetRestoresTheLeadingEdge() {
        var slot = ThrottleSlot<String>()
        _ = slot.offer("A", nowNs: 0, delayNs: 200)
        XCTAssertEqual(slot.offer("B", nowNs: 30, delayNs: 200), .scheduleTail(remainingNs: 170))
        slot.reset()
        XCTAssertEqual(slot.offer("C", nowNs: 60, delayNs: 200), .runNow)
        XCTAssertNil(slot.takeTail(nowNs: 200))
    }

    // MARK: - A2. RepaintCoalescingPolicy

    func testRepaintLoneRequestWaitsOneFrame() {
        // nothing painted yet, so no floor: the trailing edge is one frame out, never sooner
        XCTAssertEqual(RepaintCoalescingPolicy.delayNs(nowNs: 1_000_000_000, notBeforeNs: 0), 16_000_000)
    }

    func testRepaintWaitsOutAFloorLeftByThePreviousPaint() {
        // the previous paint's quiet ends 50ms out, which is further than one frame
        XCTAssertEqual(RepaintCoalescingPolicy.delayNs(nowNs: 1_000_000_000, notBeforeNs: 1_050_000_000), 50_000_000)
    }

    func testRepaintFloorInsideOneFrameStillWaitsAFullFrame() {
        // a floor only 5ms out must not pull the paint in ahead of the burst-merging window
        XCTAssertEqual(RepaintCoalescingPolicy.delayNs(nowNs: 1_000_000_000, notBeforeNs: 1_005_000_000), 16_000_000)
    }

    func testRepaintQuietIsFourTimesTheMeasuredCost() {
        // 21ms is a 35-tile paint, measured: it buys 84ms of quiet, i.e. repaints own at most a fifth of main
        XCTAssertEqual(RepaintCoalescingPolicy.quietAfterNs(paintCostNs: 21_000_000), 84_000_000)
    }

    func testRepaintQuietFloorsAtOneFrame() {
        // a 1ms paint would buy 4ms, which is less than a frame and would let the next one land in the same one
        XCTAssertEqual(RepaintCoalescingPolicy.quietAfterNs(paintCostNs: 1_000_000), 16_000_000)
        XCTAssertEqual(RepaintCoalescingPolicy.quietAfterNs(paintCostNs: 0), 16_000_000)
    }

    func testRepaintQuietCapsSoAPathologicalPaintCannotStarveTheSwitcher() {
        // the 517ms paint seen in a capture would otherwise buy two full seconds of silence
        XCTAssertEqual(RepaintCoalescingPolicy.quietAfterNs(paintCostNs: 517_000_000), 200_000_000)
    }

    // MARK: - B. RetryPolicy

    func testRetryBackoffSequence() {
        XCTAssertEqual(RetryPolicy.backoffDelayNs(retryCount: 0), 200_000_000)
        XCTAssertEqual(RetryPolicy.backoffDelayNs(retryCount: 1), 1_000_000_000)
        XCTAssertEqual(RetryPolicy.backoffDelayNs(retryCount: 2), 2_000_000_000)
        XCTAssertEqual(RetryPolicy.backoffDelayNs(retryCount: 3), 5_000_000_000)
        XCTAssertEqual(RetryPolicy.backoffDelayNs(retryCount: 4), 5_000_000_000)
    }

    func testRetryBackoffClampsAndFloors() {
        XCTAssertEqual(RetryPolicy.backoffDelayNs(retryCount: 999), 5_000_000_000) // clamp to last step
        XCTAssertEqual(RetryPolicy.backoffDelayNs(retryCount: -1), 200_000_000)    // floor to first step
    }

    func testRetryGivesUpAtThreshold() {
        XCTAssertTrue(RetryPolicy.shouldGiveUp(elapsedSinceStartNs: 60_000_000_000))
        XCTAssertTrue(RetryPolicy.shouldGiveUp(elapsedSinceStartNs: 120_000_000_000))
    }

    func testRetryDoesNotGiveUpEarly() {
        XCTAssertFalse(RetryPolicy.shouldGiveUp(elapsedSinceStartNs: 0))
        XCTAssertFalse(RetryPolicy.shouldGiveUp(elapsedSinceStartNs: 59_999_999_999))
    }

    // MARK: - C. InactiveTabScanPolicy

    func testFinderRecoversOneBusyTabWithoutLosingDistantTabs() {
        checkFinderSweep([500, 600], busy: 500)
        checkFinderSweep([500, 600], busy: 600)
        checkFinderSweep([500, 720], busy: 500)
        checkFinderSweep([500, 17000], busy: nil)
        checkFinderSweep([500, 600, 17000], busy: 500)
    }

    private func checkFinderSweep(_ roots: Set<UInt64>, busy: UInt64?, line: UInt = #line) {
        var history = InactiveTabScanHistory()
        var found = Set<UInt64>()
        var refused = false
        var remaining = AxTraversalPolicy.budgetMs
        for _ in 0..<8 where roots != found {
            let key = InactiveTabScanHistory.Situation(Array(repeating: "Sounds", count: roots.count - found.count), UInt64(found.count))
            guard let slice = history.next(for: key, availableMs: remaining, tabGroup: 754,
                                           probeNearBar: true, lowestKnownId: min(found.min() ?? 709, 709)) else { break }
            var elapsed = 0.0
            var missing = MissingTabTitles(key.titles)
            let end = AxTraversalPolicy.scan(from: slice.start, preferred: slice.preferred, budget: slice.budgetMs,
                elapsedMs: { elapsed }, candidate: { $0 }) { id, allowed in
                defer { elapsed += 0.05 }
                guard roots.contains(id), !found.contains(id) else { return false }
                let title = InactiveTabScanPolicy.read(allowed) {
                    if id == busy && !refused {
                        refused = true
                        throw AxError.appUnresponsive
                    }
                    return "Sounds"
                }
                guard let title else { return false }
                return missing.consider(title) { allowed() && found.insert(id).inserted }
            }
            history.record(key, adopted: missing.adopted, sweptTo: end, budgetMs: slice.budgetMs,
                           fallbackAfterMiss: slice.resumeAfterMiss, tabGroup: 754)
            remaining = elapsed < remaining ? remaining - elapsed : AxTraversalPolicy.budgetMs
        }
        XCTAssertEqual(refused, busy != nil, line: line)
        XCTAssertEqual(found, roots, line: line)
    }

    func testBusyTabReadStopsAtOneRetryOrAtTheDeadline() {
        var calls = 0
        func busy() throws -> Int {
            calls += 1
            throw AxError.appUnresponsive
        }
        XCTAssertNil(InactiveTabScanPolicy.read({ true }, busy))
        XCTAssertEqual(calls, 2)
        calls = 0
        let next = AxTraversalPolicy.scan(from: 500, budget: 1, elapsedMs: { Double(calls) }, candidate: { $0 }) { _, allowed in
            InactiveTabScanPolicy.read(allowed, busy) != nil
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(next, 500)
        calls = 0
        let dead: Int? = InactiveTabScanPolicy.read({ true }) {
            calls += 1
            throw AxError.noAnswer
        }
        XCTAssertNil(dead)
        XCTAssertEqual(calls, 1)
    }

    func testReplacementBarDoesNotInheritAnExhaustedSearch() {
        var history = InactiveTabScanHistory()
        let key = InactiveTabScanHistory.Situation(["Sounds"], 2)
        for _ in 0..<3 {
            history.record(key, adopted: 0, sweptTo: 9000, budgetMs: 250, tabGroup: 754)
        }
        XCTAssertNil(history.next(for: key, availableMs: 250, tabGroup: 754, lowestKnownId: 709))
        XCTAssertEqual(history.next(for: key, availableMs: 250, tabGroup: 850, probeNearBar: true, lowestKnownId: 709)?.start, 802)
    }

    func testBroadTabScanResumesAfterAdoptionChangesTheMissingTitlesAndWindowSet() throws {
        var history = InactiveTabScanHistory()
        let before = InactiveTabScanHistory.Situation(["Sounds", "Sounds"], 2)
        let after = InactiveTabScanHistory.Situation(["Sounds"], 3)
        let first = try XCTUnwrap(history.next(for: before, availableMs: 80, tabGroup: 30, lowestKnownId: 709))
        XCTAssertNil(first.resumeAfterMiss)
        history.record(before, adopted: 1, sweptTo: 721, budgetMs: first.budgetMs, tabGroup: 30)
        XCTAssertEqual(history.next(for: after, availableMs: 170, tabGroup: 30, lowestKnownId: 709)?.start, 721)
        XCTAssertEqual(history.next(for: before, availableMs: 170, tabGroup: 31, lowestKnownId: 709)?.start, 0)
        let changed = InactiveTabScanHistory.Situation(["Other"], 3)
        XCTAssertEqual(history.next(for: changed, availableMs: 170, tabGroup: 30, lowestKnownId: 709)?.start, 0)
    }

    func testColdTabGroupSharesItsBudgetAndFallsBackToTheWholeRegion() throws {
        var history = InactiveTabScanHistory()
        let key = InactiveTabScanHistory.Situation(["Sounds", "Fonts"], 1)
        let budget = AxTraversalPolicy.budgetMs
        let first = try XCTUnwrap(history.next(for: key, availableMs: budget, tabGroup: 1102, probeNearBar: true, lowestKnownId: 900))
        XCTAssertLessThan(first.start, 1102)
        XCTAssertGreaterThan(first.start, 900)
        XCTAssertLessThan(first.budgetMs, budget)
        let resume = try XCTUnwrap(first.resumeAfterMiss)
        history.record(key, adopted: 0, sweptTo: 1130, budgetMs: first.budgetMs, fallbackAfterMiss: resume, tabGroup: 1102)
        let fallback = try XCTUnwrap(history.next(for: key, availableMs: budget - first.budgetMs, tabGroup: 1102, probeNearBar: true, lowestKnownId: 900))
        XCTAssertNil(fallback.resumeAfterMiss)
        XCTAssertEqual(fallback.start, 0)
        XCTAssertEqual(fallback.budgetMs + first.budgetMs, budget)
        history.record(key, adopted: 1, sweptTo: 1130, budgetMs: first.budgetMs, fallbackAfterMiss: resume, tabGroup: 1102)
        XCTAssertEqual(history.next(for: key, availableMs: budget - first.budgetMs, tabGroup: 1102, probeNearBar: true, lowestKnownId: 900)?.start, 1130)
    }

    func testPartialScanRequiresTheSameTabBarEvenBeforeTheWindowListChanges() {
        var history = InactiveTabScanHistory()
        let key = InactiveTabScanHistory.Situation(["Sounds", "Sounds"], 2)
        history.record(key, adopted: 1, sweptTo: 721, budgetMs: 80, fallbackAfterMiss: 0, tabGroup: 754)
        XCTAssertEqual(history.next(for: key, availableMs: 170, tabGroup: 754, probeNearBar: true, lowestKnownId: 709)?.start, 721)
        XCTAssertEqual(history.next(for: key, availableMs: 170, tabGroup: 850, probeNearBar: true, lowestKnownId: 709)?.start, 802)
        XCTAssertEqual(history.next(for: key, availableMs: 170, lowestKnownId: 709)?.start, 0)
    }

    func testFruitlessScansRetryUntilThreeFullSlices() {
        var history = InactiveTabScanHistory()
        let key = InactiveTabScanHistory.Situation(["Sounds"], 1)
        let slice = AxTraversalPolicy.budgetMs
        for cursor in 1...3 {
            XCTAssertEqual(history.next(for: key, availableMs: slice, lowestKnownId: nil)?.budgetMs, slice)
            history.record(key, adopted: 0, sweptTo: UInt64(cursor), budgetMs: slice)
        }
        XCTAssertNil(history.next(for: key, availableMs: slice, lowestKnownId: nil))
        let newTitles = InactiveTabScanHistory.Situation(["Fonts"], 1)
        let newWindows = InactiveTabScanHistory.Situation(["Sounds"], 2)
        XCTAssertEqual(history.next(for: newTitles, availableMs: slice, lowestKnownId: nil)?.start, 0)
        XCTAssertEqual(history.next(for: newWindows, availableMs: slice, lowestKnownId: nil)?.start, 0)
    }

    func testColdTabProbeContinuesAfterAdoptionChangesTheMissingTitlesAndWindowSet() throws {
        var history = InactiveTabScanHistory()
        let before = InactiveTabScanHistory.Situation(["Sounds", "Sounds"], 2)
        let after = InactiveTabScanHistory.Situation(["Sounds"], 3)
        let budget = AxTraversalPolicy.budgetMs
        let group: UInt64 = 754
        let first = try XCTUnwrap(history.next(for: before, availableMs: budget, tabGroup: group, probeNearBar: true, lowestKnownId: 709))
        XCTAssertEqual(first.start, 706)
        history.record(before, adopted: 1, sweptTo: 721, budgetMs: first.budgetMs,
                       fallbackAfterMiss: first.resumeAfterMiss, tabGroup: group)
        XCTAssertEqual(history.next(for: after, availableMs: budget - first.budgetMs, tabGroup: group, probeNearBar: true, lowestKnownId: 709)?.start, 721)
        XCTAssertEqual(history.next(for: after, availableMs: budget, tabGroup: 850, probeNearBar: true, lowestKnownId: 709)?.start, 802)
    }

    func testPartialFinderProbeRecoversSameNamedTabBeforeTheProbeStart() throws {
        var history = InactiveTabScanHistory()
        var found = Set<UInt64>()
        let group: UInt64 = 754
        let roots: Set<UInt64> = [680, 720]
        var remaining = AxTraversalPolicy.budgetMs
        for attempt in 0..<3 {
            let key = InactiveTabScanHistory.Situation(Array(repeating: "Sounds", count: roots.count - found.count), UInt64(found.count))
            let slice = try XCTUnwrap(history.next(for: key, availableMs: remaining, tabGroup: group,
                                                   probeNearBar: true, lowestKnownId: 709))
            if attempt == 0 {
                XCTAssertEqual(slice.start, 706)
                XCTAssertTrue(slice.preferred.contains(720))
            } else {
                XCTAssertTrue(slice.preferred.isEmpty)
            }
            var missing = MissingTabTitles(key.titles)
            var elapsed = 0.0
            let end = AxTraversalPolicy.scan(from: slice.start, preferred: slice.preferred, budget: slice.budgetMs,
                elapsedMs: { elapsed }, candidate: { $0 }) { id, _ in
                defer { elapsed += 0.05 }
                guard roots.contains(id), !found.contains(id) else { return false }
                return missing.consider("Sounds") { found.insert(id).inserted }
            }
            history.record(key, adopted: missing.adopted, sweptTo: end, budgetMs: slice.budgetMs,
                           fallbackAfterMiss: slice.resumeAfterMiss, tabGroup: group)
            remaining -= elapsed
            if slice.resumeAfterMiss == nil || found == roots || remaining <= 0 { break }
        }
        XCTAssertEqual(found, roots)
        XCTAssertGreaterThan(remaining, 0)
    }

    func testAPartialSliceConsumesOnlyItsShareOfTheRetryBudget() {
        var history = InactiveTabScanHistory()
        let key = InactiveTabScanHistory.Situation(["Sounds"], 1)
        let slice = AxTraversalPolicy.budgetMs
        for cursor in 1...3 {
            history.record(key, adopted: 0, sweptTo: UInt64(cursor), budgetMs: 20)
        }
        for cursor in 4...5 {
            XCTAssertEqual(history.next(for: key, availableMs: slice, lowestKnownId: nil)?.budgetMs, slice)
            history.record(key, adopted: 0, sweptTo: UInt64(cursor), budgetMs: slice)
        }
        let last = history.next(for: key, availableMs: slice, lowestKnownId: nil)
        XCTAssertEqual(last?.start, 5)
        XCTAssertEqual(last?.budgetMs, slice - 60)
        history.record(key, adopted: 0, sweptTo: 6, budgetMs: slice - 60)
        XCTAssertNil(history.next(for: key, availableMs: slice, lowestKnownId: nil))
    }

    /// **Where the sweep begins is what decided whether it found anything.** The scan walks AXUIElementIDs one
    /// by one under a wall-clock budget, so it covers a WINDOW of the id space and never the space itself.
    /// Starting at 0 aimed that window at wherever the app was hours ago: measured live 2026-07-30, three
    /// attempts covered ids 0..<30000 and adopted nothing, while Finder's window elements sat at ~31000 —
    /// stopping just short every time. Anchoring a margin below a window we already track finds them in one.
    func testTheSweepStartsNearTheAppsOwnElementsNotAtZero() {
        XCTAssertEqual(InactiveTabScanPolicy.scanStart(cursor: nil, lowestKnownId: 31130), 27130)
        // ...and low anchors floor at 0 rather than wrapping around the UInt64 space
        XCTAssertEqual(InactiveTabScanPolicy.scanStart(cursor: nil, lowestKnownId: 500), 0)
        // nothing tracked yet ⇒ nothing to anchor on
        XCTAssertEqual(InactiveTabScanPolicy.scanStart(cursor: nil, lowestKnownId: nil), 0)
    }

    /// A retry RESUMES: the cursor from a fruitless attempt wins over the anchor, so successive attempts make
    /// progress up the id space instead of re-walking the ids that already failed.
    func testARetryResumesWhereTheLastSweepStopped() {
        XCTAssertEqual(InactiveTabScanPolicy.scanStart(cursor: 18585, lowestKnownId: 31130), 18585)
    }

    func testEachWindowSearchesTheWholeRegionForItsOwnTabs() {
        let first = InactiveTabScanHistory.Situation(["Sounds", "Fonts"], 1)
        let same = InactiveTabScanHistory.Situation(["Fonts", "Sounds"], 1)
        let changed = InactiveTabScanHistory.Situation(["Sounds", "Fonts"], 2)
        var a = InactiveTabScanHistory()
        let b = InactiveTabScanHistory()
        a.record(first, adopted: 0, sweptTo: 21267, budgetMs: 250)
        XCTAssertEqual(a.next(for: same, availableMs: 250, lowestKnownId: 24000)?.start, 21267)
        XCTAssertEqual(b.next(for: same, availableMs: 250, lowestKnownId: 24000)?.start, 20000)
        XCTAssertEqual(a.next(for: changed, availableMs: 250, lowestKnownId: 24000)?.start, 20000)
        a.record(same, adopted: 2, sweptTo: 22000, budgetMs: 250)
        XCTAssertEqual(a.next(for: same, availableMs: 250, lowestKnownId: 24000)?.start, 20000)
    }

    func testFinderValidatesSameNamedHintsInOneSnapshotEvenIfTheReplyIsLate() {
        let hints: [(UInt32, String, String)] = [(10, "a", "Sounds"), (20, "b", "Sounds"), (30, "c", "Sounds")]
        var missing = MissingTabTitles(["Sounds", "Sounds"])
        var elapsed = 2.0
        var matches = [String]()
        let complete = missing.confirmHints(hints, mayStart: { elapsed < 83 }, query: { ids in
            XCTAssertEqual(ids, [10, 20, 30])
            elapsed += 145
            return [30: true, 20: false, 10: true]
        }) { eligible, element, _ in
            guard eligible else { return false }
            matches.append(element)
            return true
        }
        XCTAssertTrue(complete)
        XCTAssertEqual(matches, ["a", "c"])
        XCTAssertEqual(elapsed, 147)
        var next = MissingTabTitles(["Sounds"])
        XCTAssertFalse(next.confirmHints(hints, mayStart: { elapsed < 83 }, query: { _ in
            XCTFail("query after deadline")
            return [10: true]
        }, adopt: { _, _, _ in true }))
        XCTAssertEqual(next.adopted, 0)
        XCTAssertFalse(next.confirmHints(hints, mayStart: { true }, query: { _ in [UInt32: Bool]() },
            adopt: { _, _, _ in XCTFail("absent row"); return true }))
        XCTAssertTrue(next.needs("Sounds"))
    }

    func testWrongWindowAndSurplusDuplicatesDoNotFillTheMissingTitles() {
        var titles = MissingTabTitles(["Sounds", "Sounds", "Fonts"])
        XCTAssertFalse(titles.consider("Sounds") { false })
        XCTAssertFalse(titles.consider("Sounds") { true })
        XCTAssertFalse(titles.consider("Sounds") { true })
        XCTAssertFalse(titles.consider("Sounds") { XCTFail("extra copy was offered for adoption"); return true })
        XCTAssertFalse(titles.consider("Other") { XCTFail("unrequested title was offered for adoption"); return true })
        XCTAssertFalse(titles.consider("Fonts") { false })
        XCTAssertEqual(titles.adopted, 2)
        XCTAssertTrue(titles.consider("Fonts") { true })
        XCTAssertEqual(titles.adopted, 3)
    }

    func testOtherAppsKeepTheirImmediateBroadScan() throws {
        var queue = InactiveTabScanQueue(bundleIdentifier: "com.apple.Terminal", registeredAtMs: 100)
        XCTAssertTrue(queue.offer(10))
        guard case let .scan(_, budget) = queue.next(nowMs: 100) else { return XCTFail("delayed a non-Finder app") }
        let key = InactiveTabScanHistory.Situation(["Shell"], 1)
        let slice = try XCTUnwrap(InactiveTabScanHistory().next(for: key, availableMs: budget, tabGroup: 754,
            probeNearBar: queue.isFinder, lowestKnownId: 709))
        XCTAssertEqual(slice.start, 0)
        XCTAssertEqual(slice.budgetMs, AxTraversalPolicy.budgetMs)
    }

    func testFinderPublishesMatchesAfterAllPendingBarsHaveProbed() {
        var queue = InactiveTabScanQueue(bundleIdentifier: "com.apple.finder", registeredAtMs: 0)
        var acquired = [UInt32]()
        for wid: UInt32 in [10, 20, 30] { XCTAssertEqual(queue.offer(wid), wid == 10) }
        for wid: UInt32 in [10, 20, 30] {
            guard case .scan(wid, _) = queue.next(nowMs: 1000 + Double(wid)) else { return XCTFail("skipped bar") }
            XCTAssertTrue(acquired.isEmpty)
            for id in (wid + 1)...(wid + 3) {
                queue.stage(id) { acquired.append(id) }
                XCTAssertTrue(queue.trackedIncludingStaged([10, 20, 30]).contains(id))
            }
            queue.spent(10)
        }
        guard case .idle = queue.next(nowMs: 1040) else { return XCTFail("unexpected retry") }
        XCTAssertEqual(acquired, [11, 12, 13, 21, 22, 23, 31, 32, 33])
        XCTAssertEqual(queue.trackedIncludingStaged([10]), [10])
    }

    func testLateFinderBarWakesItsTwinAndCannotPublishTheNextBatch() {
        var queue = InactiveTabScanQueue(bundleIdentifier: "com.apple.finder", registeredAtMs: 0)
        var acquired = [UInt32]()
        XCTAssertTrue(queue.offer(10))
        guard case .scan(10, _) = queue.next(nowMs: 1000) else { return XCTFail("first bar") }
        queue.stage(11) { acquired.append(11) }
        queue.expectBar(30)
        queue.spent(10)
        guard case .awaitBar(let first) = queue.next(nowMs: 1010) else { return XCTFail("published before late bar") }
        XCTAssertTrue(queue.offer(30))
        guard case .scan(30, let left) = queue.next(nowMs: 1052) else { return XCTFail("late bar") }
        XCTAssertEqual(left, AxTraversalPolicy.budgetMs - 10)
        XCTAssertTrue(acquired.isEmpty)
        XCTAssertFalse(queue.resumeAfterBarTimeout(first))
        queue.stage(31) { acquired.append(31) }
        guard case .idle = queue.next(nowMs: 1060) else { return XCTFail("late bar did not finish") }
        XCTAssertEqual(acquired, [11, 31])
        XCTAssertTrue(queue.offer(40))
        guard case .scan(40, _) = queue.next(nowMs: 1100) else { return XCTFail("next group") }
        queue.stage(41) { acquired.append(41) }
        queue.expectBar(50)
        guard case .awaitBar(let second) = queue.next(nowMs: 1110) else { return XCTFail("missing wait") }
        XCTAssertFalse(queue.resumeAfterBarTimeout(first))
        XCTAssertTrue(queue.resumeAfterBarTimeout(second))
        guard case .idle = queue.next(nowMs: 1460) else { return XCTFail("waited twice") }
        XCTAssertEqual(acquired, [11, 31, 41])
        XCTAssertFalse(queue.resumeAfterBarTimeout(second))
    }

    func testFinderPartialProbesShareOneRecoveryAfterFreshBars() {
        var queue = InactiveTabScanQueue(bundleIdentifier: "com.apple.finder", registeredAtMs: 0)
        var acquired = [UInt32]()
        for wid: UInt32 in [10, 20, 30] { _ = queue.offer(wid) }
        for wid: UInt32 in [10, 20] {
            guard case .scan(wid, _) = queue.next(nowMs: 1000) else { return XCTFail("delayed fresh bar") }
            queue.stage(wid + 1) { acquired.append(wid + 1) }
            XCTAssertFalse(queue.offer(wid))
            queue.retryAfterProbes(wid)
            XCTAssertFalse(queue.offer(wid))
            queue.spent(50)
        }
        guard case .scan(30, _) = queue.next(nowMs: 1100) else { return XCTFail("last bar waited") }
        XCTAssertTrue(acquired.isEmpty)
        guard case .wait(let delay) = queue.next(nowMs: 1100) else { return XCTFail("missing recovery") }
        XCTAssertEqual(delay, 0.35, accuracy: 0.001)
        XCTAssertEqual(acquired, [11, 21])
        guard case .scan(10, let budget) = queue.next(nowMs: 1450) else { return XCTFail("lost first retry") }
        XCTAssertEqual(budget, AxTraversalPolicy.budgetMs - 100)
        guard case .scan(20, _) = queue.next(nowMs: 1450) else { return XCTFail("lost second retry") }
        guard case .idle = queue.next(nowMs: 1450) else { return XCTFail("duplicate retry") }
        XCTAssertEqual(acquired, [11, 21])
    }

    func testWindowsShareTheRemainingTimeAndKeepTheirPlaceInTheQueue() {
        var queue = InactiveTabScanQueue(bundleIdentifier: "com.apple.finder", registeredAtMs: 100)
        XCTAssertTrue(queue.isFinder)
        XCTAssertTrue(queue.offer(10))
        XCTAssertFalse(queue.offer(20))
        XCTAssertFalse(queue.offer(30))
        XCTAssertFalse(queue.offer(20))
        guard case let .wait(startupDelay) = queue.next(nowMs: 400) else { return XCTFail("spent the traversal budget during registration") }
        XCTAssertEqual(startupDelay, 0.7, accuracy: 0.001)
        guard case let .scan(first, initial) = queue.next(nowMs: 1100) else { return XCTFail("first window did not run") }
        XCTAssertEqual(first, 10)
        XCTAssertEqual(initial, AxTraversalPolicy.budgetMs)
        queue.spent(40)
        guard case let .scan(second, remaining) = queue.next(nowMs: 1140) else { return XCTFail("second window waited despite available time") }
        XCTAssertEqual(second, 20)
        XCTAssertEqual(remaining, initial - 40)
        var acquired = false
        queue.stage(21) { acquired = true }
        queue.spent(remaining + 1)
        guard case let .wait(delay) = queue.next(nowMs: 1351) else { return XCTFail("started work after exhaustion") }
        XCTAssertTrue(acquired)
        XCTAssertEqual(delay, 2.749, accuracy: 0.001)
        guard case let .scan(third, fresh) = queue.next(nowMs: 4100) else { return XCTFail("lost the waiting window") }
        XCTAssertEqual(third, 30)
        XCTAssertEqual(fresh, initial)
        guard case .idle = queue.next(nowMs: 4150) else { return XCTFail("queue did not drain") }
        XCTAssertTrue(queue.offer(20))
    }

    func testPartialTabBudgetResumesTheUnfinishedWindow() {
        var elapsed = 0.0
        var inspected = [UInt64]()
        let cursor = AxTraversalPolicy.scan(from: 100, budget: 5, elapsedMs: { elapsed }, candidate: { $0 }) { id, mayStart in
            guard mayStart() else { return false }
            elapsed += 3
            guard mayStart() else { return false }
            inspected.append(id)
            return false
        }
        XCTAssertEqual(inspected, [100])
        XCTAssertEqual(cursor, 101)
    }

    // MARK: - D. SurfaceAcquisitionPolicy

    /// a surface with no failure on record is swept, as before
    func testAFreshSurfaceIsAlwaysAttempted() {
        XCTAssertTrue(SurfaceAcquisitionPolicy.shouldAttempt(recordedSituation: nil, attempts: 0, situation: 7))
    }

    /// a failure is not a verdict: the situation keeps its attempts, because an app still building its
    /// accessibility tree at launch fails transiently
    func testAFailedSurfaceIsRetriedWithinTheBudget() {
        for spent in 0..<SurfaceAcquisitionPolicy.maxAttemptsPerSituation {
            XCTAssertTrue(SurfaceAcquisitionPolicy.shouldAttempt(recordedSituation: 7, attempts: spent, situation: 7))
        }
    }

    /// past the cap the sweep leaves it out of subsequent process batches
    func testAFailedSurfaceStopsAtTheCap() {
        XCTAssertFalse(SurfaceAcquisitionPolicy.shouldAttempt(recordedSituation: 7,
            attempts: SurfaceAcquisitionPolicy.maxAttemptsPerSituation, situation: 7))
    }

    /// the app gaining or losing a window is what plausibly makes a previously-unreachable element
    /// reachable, so it restarts the budget however exhausted the last situation was
    func testANewWindowSetMakesTheSurfaceEligibleAgain() {
        XCTAssertTrue(SurfaceAcquisitionPolicy.shouldAttempt(recordedSituation: 7, attempts: 99, situation: 8))
    }

    /// the counter is per situation, not cumulative, so a long-lived app that churns windows never
    /// accumulates its way into a permanent refusal
    func testAttemptsResetOnANewSituation() {
        XCTAssertEqual(SurfaceAcquisitionPolicy.attemptsAfterFailure(previousAttempts: 2, sameSituation: true), 3)
        XCTAssertEqual(SurfaceAcquisitionPolicy.attemptsAfterFailure(previousAttempts: 2, sameSituation: false), 1)
    }

    /// a busy app is still inside its budget, so nothing that waits on the give-up verdict may act yet
    func testGivingUpDoesNotHappenWhileTriesRemain() {
        for spent in 0..<SurfaceAcquisitionPolicy.maxAttemptsPerSituation {
            XCTAssertFalse(SurfaceAcquisitionPolicy.hasGivenUp(attempts: spent))
        }
    }

    /// giving up is the same moment the sweep stops paying, never a later one: a caller must not act on a
    /// verdict the sweep has not reached
    func testGivingUpIsExactlyWhereTheSweepStops() {
        XCTAssertTrue(SurfaceAcquisitionPolicy.hasGivenUp(attempts: SurfaceAcquisitionPolicy.maxAttemptsPerSituation))
        XCTAssertFalse(SurfaceAcquisitionPolicy.shouldAttempt(recordedSituation: 7,
            attempts: SurfaceAcquisitionPolicy.maxAttemptsPerSituation, situation: 7))
    }

    /// a new window set restarts the budget, so the app is not permanently condemned by one bad arrangement:
    /// `hasGivenUp` reads the count the caller just stored, and that count resets with the situation
    func testGivingUpIsUndoneByANewSituation() {
        let afterReset = SurfaceAcquisitionPolicy.attemptsAfterFailure(previousAttempts: 99, sameSituation: false)
        XCTAssertFalse(SurfaceAcquisitionPolicy.hasGivenUp(attempts: afterReset))
    }

    // MARK: - E. AX traversal bounds

    func testFinderHintsLeaveTheWholeSearchAvailableAfterAMiss() {
        let preferred = InactiveTabScanPolicy.finderCandidates(near: 267)
        XCTAssertEqual(preferred, [233, 262, 294])
        XCTAssertTrue(InactiveTabScanPolicy.finderCandidates(near: nil).isEmpty)
        XCTAssertTrue(InactiveTabScanPolicy.finderCandidates(near: UInt64.max).isEmpty)
        var visited = [UInt64]()
        let cursor = AxTraversalPolicy.scan(from: 219, preferred: preferred, elapsedMs: { 0 }, candidate: { $0 }) { id, _ in
            visited.append(id)
            return id == 220
        }
        XCTAssertEqual(visited, preferred + [219, 220])
        XCTAssertEqual(cursor, 221)
    }

    func testFinderHintsShareTheDeadlineAndNeverSkipUnvisitedIds() {
        var elapsed = 0.0
        var visited = [UInt64]()
        let cursor = AxTraversalPolicy.scan(from: 219, preferred: [233, 262, 294], budget: 2,
            elapsedMs: { elapsed }, candidate: { $0 }) { id, allowed in
            XCTAssertTrue(allowed())
            visited.append(id)
            elapsed += 1
            return false
        }
        XCTAssertEqual(visited, [233, 262])
        XCTAssertEqual(cursor, 219)
    }

    func testTraversalReachesHighIdsWhileTimeRemains() {
        var elapsed = 0.0
        let target: UInt64 = 30_000
        var found: UInt64?
        let next = AxTraversalPolicy.scan(from: 0, elapsedMs: { elapsed }, candidate: { id -> UInt64? in
            elapsed += 0.001
            return id == target ? id : nil
        }) { id, mayStart in
            guard mayStart() else { return false }
            found = id
            return true
        }
        XCTAssertEqual(found, target)
        XCTAssertEqual(next, target + 1)
        XCTAssertLessThan(elapsed, AxTraversalPolicy.budgetMs)
    }

    func testTraversalResumesWithoutGapsAfterTheDeadline() {
        var visited = [UInt64]()
        var elapsed = 0.0
        let next = AxTraversalPolicy.scan(from: 0, elapsedMs: { elapsed }, candidate: { $0 }) { id, mayStart in
            guard mayStart() else { return false }
            visited.append(id)
            elapsed += 1
            return false
        }
        XCTAssertEqual(visited.count, Int(AxTraversalPolicy.budgetMs))
        XCTAssertTrue(visited.enumerated().allSatisfy { UInt64($0.offset) == $0.element })
        XCTAssertEqual(next, UInt64(visited.count))
        let end = AxTraversalPolicy.scan(from: next, elapsedMs: { 0 }, candidate: { $0 }) { id, mayStart in
            XCTAssertTrue(mayStart())
            visited.append(id)
            return true
        }
        XCTAssertEqual(visited.last, next)
        XCTAssertEqual(end, next + 1)
    }

    func testTraversalResumesCandidateInterruptedBetweenItsWindowAndRoleReads() {
        var elapsed = 0.0
        var roleReads = [UInt64]()
        let next = AxTraversalPolicy.scan(from: 41, elapsedMs: { elapsed }, candidate: { $0 }) { id, mayStart in
            guard mayStart() else { return false }
            if id == 42 { elapsed = AxTraversalPolicy.budgetMs }
            guard mayStart() else { return false }
            roleReads.append(id)
            return false
        }
        XCTAssertEqual(next, 42)
        XCTAssertEqual(roleReads, [41])
        let end = AxTraversalPolicy.scan(from: next, elapsedMs: { 0 }, candidate: { $0 }) { id, mayStart in
            XCTAssertTrue(mayStart())
            roleReads.append(id)
            return true
        }
        XCTAssertEqual(end, 43)
        XCTAssertEqual(roleReads, [41, 42])
    }

    func testTraversalRetriesCandidateWhenConstructionUsesTheRemainingTime() {
        var elapsed = 0.0
        let next = AxTraversalPolicy.scan(from: 7, elapsedMs: { elapsed }, candidate: { id in
            elapsed = AxTraversalPolicy.budgetMs
            return id
        }) { _, mayStart in
            XCTAssertFalse(mayStart())
            return false
        }
        XCTAssertEqual(next, 7)
    }

    func testTraversalCountsMissingCandidatesAndDoesNotWrapAtTheLastId() {
        var constructed = 0
        let next = AxTraversalPolicy.scan(from: 10, elapsedMs: { Double(constructed) }, candidate: { _ -> UInt64? in
            constructed += 1
            return nil
        }) { _, _ in XCTFail("A missing element cannot be inspected"); return false }
        XCTAssertEqual(constructed, Int(AxTraversalPolicy.budgetMs))
        XCTAssertEqual(next, UInt64(10 + constructed))
        XCTAssertEqual(AxTraversalPolicy.scan(from: UInt64.max - 1, elapsedMs: { 0 }, candidate: { $0 }) {
            _, mayStart in mayStart()
        }, UInt64.max)
    }

    func testAxTraversalStopsAtTheWallClockBudget() {
        XCTAssertTrue(AxTraversalPolicy.mayStartIpc(elapsedMs: AxTraversalPolicy.budgetMs - 0.001))
        XCTAssertFalse(AxTraversalPolicy.mayStartIpc(elapsedMs: AxTraversalPolicy.budgetMs))
    }
}
