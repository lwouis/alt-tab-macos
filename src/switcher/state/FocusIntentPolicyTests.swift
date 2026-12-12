import XCTest

/// Pins the supersede-and-repair rule that keeps a slow focus operation from raising its window after a
/// faster one already switched. See FocusIntentPolicySpecs.md.
final class FocusIntentPolicyTests: XCTestCase {
    private let safari: pid_t = 500
    private let terminal: pid_t = 600
    private let finder: pid_t = 700

    func testOnlyReturningToADifferentWindowOfABackgroundAppCanRequireDragPreparation() {
        XCTAssertTrue(FocusIntentPolicy.returningToSibling(1, finder, frontPid: safari, focusedWid: 2))
        XCTAssertFalse(FocusIntentPolicy.returningToSibling(1, finder, frontPid: finder, focusedWid: 2))
        XCTAssertFalse(FocusIntentPolicy.returningToSibling(1, finder, frontPid: safari, focusedWid: 1))
        XCTAssertFalse(FocusIntentPolicy.returningToSibling(1, finder, frontPid: safari, focusedWid: nil))
        XCTAssertFalse(FocusIntentPolicy.returningToSibling(1, finder, frontPid: nil, focusedWid: 2))
    }

    func testDeferredRaiseRequiresTheSameNativeFocusAtExecution() {
        XCTAssertTrue(FocusOutcomePolicy.mayRaise(1, safari, frontPid: safari, focusedWid: 1,
            current: true, now: 10.2, deadline: 11))
        XCTAssertFalse(FocusOutcomePolicy.mayRaise(1, safari, frontPid: terminal, focusedWid: 1,
            current: true, now: 10.2, deadline: 11))
        XCTAssertFalse(FocusOutcomePolicy.mayRaise(1, safari, frontPid: safari, focusedWid: 2,
            current: true, now: 10.2, deadline: 11))
        XCTAssertFalse(FocusOutcomePolicy.mayRaise(1, safari, frontPid: safari, focusedWid: nil,
            current: true, now: 10.2, deadline: 11))
    }

    func testDeferredRaiseStopsAfterTheDeadlineOrANewerAltTab() {
        XCTAssertFalse(FocusOutcomePolicy.mayRaise(1, safari, frontPid: safari, focusedWid: 1,
            current: true, now: 11.01, deadline: 11))
        XCTAssertFalse(FocusOutcomePolicy.mayRaise(1, safari, frontPid: safari, focusedWid: 1,
            current: false, now: 10.2, deadline: 11))
    }

    private func surface(_ wid: CGWindowID, _ pid: pid_t,
                         _ frame: CGRect = CGRect(x: 0, y: 0, width: 100, height: 100),
                         layer: Int = 0, alpha: Double = 1) -> FocusOutcomePolicy.Surface {
        .init(wid: wid, pid: pid, layer: layer, bounds: frame, alpha: alpha)
    }

    func testCurrentTargetCoveredByAnotherAppNeedsARaise() {
        let surfaces = [surface(2, terminal), surface(1, safari)]
        XCTAssertTrue(FocusOutcomePolicy.needsRaise(1, safari, safari, true, surfaces))
    }

    func testCorrectZOrderNeedsNoRaise() {
        let surfaces = [surface(1, safari), surface(2, terminal)]
        XCTAssertFalse(FocusOutcomePolicy.needsRaise(1, safari, safari, true, surfaces))
    }

    func testSupersededOrNoLongerFrontTargetNeedsNoRaise() {
        let surfaces = [surface(2, terminal), surface(1, safari)]
        XCTAssertFalse(FocusOutcomePolicy.needsRaise(1, safari, safari, false, surfaces))
        XCTAssertFalse(FocusOutcomePolicy.needsRaise(1, safari, terminal, true, surfaces))
    }

    func testATargetMissingFromTheScreenNeedsNoRaise() {
        XCTAssertFalse(FocusOutcomePolicy.needsRaise(1, safari, safari, true, [surface(2, terminal)]))
    }

    func testNonCoveringAndTransparentWindowsNeedNoRaise() {
        let away = CGRect(x: 200, y: 200, width: 100, height: 100)
        XCTAssertFalse(FocusOutcomePolicy.needsRaise(1, safari, safari, true,
            [surface(2, terminal, away), surface(1, safari)]))
        XCTAssertFalse(FocusOutcomePolicy.needsRaise(1, safari, safari, true,
            [surface(2, terminal, alpha: 0), surface(1, safari)]))
        XCTAssertFalse(FocusOutcomePolicy.needsRaise(1, safari, safari, true,
            [surface(2, terminal, layer: 3), surface(1, safari)]))
        XCTAssertFalse(FocusOutcomePolicy.needsRaise(1, safari, safari, true,
            [surface(2, safari), surface(1, safari)]))
    }

    /// The fast alt-tab, in one line. Both operations are in flight; only the newest may act.
    func testANewerRequestSupersedesTheOlderOne() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        let second = policy.request(wid: 2, pid: terminal, now: 0.2)
        XCTAssertFalse(policy.mayProceed(first), "a superseded operation was still allowed to touch the screen")
        XCTAssertTrue(policy.mayProceed(second))
    }

    /// A backlog collapses to its last member rather than replaying every switch the user passed through.
    func testTheNewestRequestAlwaysProceeds() {
        var policy = FocusIntentPolicy()
        let generations = (0..<5).map { policy.request(wid: CGWindowID($0), pid: safari, now: Double($0) * 0.2) }
        for generation in generations.dropLast() {
            XCTAssertFalse(policy.mayProceed(generation))
        }
        XCTAssertTrue(policy.mayProceed(generations.last!))
    }

    /// **The case a bail alone misses.** Safari's raise was posted before Terminal was ever requested, and a
    /// posted event cannot be recalled: it lands late and puts Safari back on top of Terminal. The stale
    /// operation has to re-assert the current intent on its way out.
    func testASupersededOpThatAlreadyReorderedAsksForARepair() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        policy.noteReordered(first, now: 0.01)
        let second = policy.request(wid: 2, pid: terminal, now: 0.2)
        let repair = policy.finish(first, wid: 1, now: 0.5)
        XCTAssertEqual(repair?.generation, second, "the stale raise landed and nothing re-asserted the switch")
        XCTAssertEqual(repair?.wid, 2)
        XCTAssertEqual(repair?.pid, terminal)
    }

    /// It stopped at a checkpoint before fronting or raising anything, so the screen is already right and a
    /// repair would be a redundant re-front.
    func testASupersededOpThatNeverReorderedAsksForNoRepair() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        _ = policy.request(wid: 2, pid: terminal, now: 0.2)
        XCTAssertNil(policy.finish(first, wid: 1, now: 0.5))
    }

    /// The ordinary single switch: nobody overtook it, so it owes nothing.
    func testTheCurrentOpAsksForNoRepair() {
        var policy = FocusIntentPolicy()
        let only = policy.request(wid: 1, pid: safari, now: 0)
        policy.noteReordered(only, now: 0.01)
        XCTAssertNil(policy.finish(only, wid: 1, now: 0.02))
    }

    /// Past the horizon the user has had a second to click somewhere themselves. Re-asserting then would take
    /// the front away from them, which is worse than the stale raise it repairs.
    func testARepairIsRefusedOnceTheIntentIsStale() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        policy.noteReordered(first, now: 0.01)
        _ = policy.request(wid: 2, pid: terminal, now: 0.2)
        XCTAssertNil(policy.finish(first, wid: 1, now: 0.2 + FocusIntentPolicy.repairHorizon + 0.01))
    }

    /// Both stale operations clobbered the same intent, and the first repair already re-asserted it.
    func testTwoStaleOpsProduceOneRepair() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        policy.noteReordered(first, now: 0.01)
        let second = policy.request(wid: 2, pid: terminal, now: 0.1)
        policy.noteReordered(second, now: 0.11)
        _ = policy.request(wid: 3, pid: safari, now: 0.2)
        XCTAssertNotNil(policy.finish(first, wid: 1, now: 0.5))
        XCTAssertNil(policy.finish(second, wid: 2, now: 0.6), "the intent was re-asserted twice for one clobber")
    }

    /// An operation reports its outcome once, so the re-assert cannot start another round of repairs.
    func testARepairDoesNotCascade() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        policy.noteReordered(first, now: 0.01)
        _ = policy.request(wid: 2, pid: terminal, now: 0.2)
        XCTAssertNotNil(policy.finish(first, wid: 1, now: 0.5))
        XCTAssertNil(policy.finish(first, wid: 1, now: 0.6))
    }

    /// The generation is per request, not per window: holding the shortcut through a window and back still
    /// leaves the older operation superseded.
    func testARepeatedFocusOfTheSameWindowStillSupersedes() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        let second = policy.request(wid: 1, pid: safari, now: 0.2)
        XCTAssertFalse(policy.mayProceed(first))
        XCTAssertTrue(policy.mayProceed(second))
    }

    /// Its late raise lands on the very window the newest intent wants on top. Re-fronting would be work for
    /// a screen that is already right, and a synthetic mouse-down posted into an app for nothing.
    func testAStaleOpAimedAtTheCurrentTargetAsksForNoRepair() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        policy.noteReordered(first, now: 0.01)
        _ = policy.request(wid: 1, pid: safari, now: 0.2)
        XCTAssertNil(policy.finish(first, wid: 1, now: 0.5))
    }

    /// **What "one repair per intent" is allowed to swallow.** Terminal's operation fronted at 0.03 and its
    /// raise did not land until 0.6, after Safari's repair at 0.3 — so that repair covers the front and not
    /// the raise, and Terminal still owes one. Stamping only the first touch reads 0.03 here, decides the
    /// repair already covered it, and leaves Terminal's window on top of Finder.
    func testTheLastTouchIsWhatTheOneRepairRuleCompares() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        policy.noteReordered(first, now: 0.01)
        let second = policy.request(wid: 2, pid: terminal, now: 0.02)
        policy.noteReordered(second, now: 0.03)
        _ = policy.request(wid: 3, pid: finder, now: 0.1)
        XCTAssertNotNil(policy.finish(first, wid: 1, now: 0.3))
        policy.noteReordered(second, now: 0.6)
        XCTAssertEqual(policy.finish(second, wid: 2, now: 0.65)?.wid, 3,
                       "the raise landed after the repair that was supposed to cover it, and nothing re-asserted")
    }

    /// AltTab's own window and a windowless app: `Window.focus()` gets there with no target wid, so pending
    /// operations must stop even though there is nothing to re-assert them to.
    func testSupersedingWithoutATargetStopsPendingOpsAndOwesNoRepair() {
        var policy = FocusIntentPolicy()
        let pending = policy.request(wid: 1, pid: safari, now: 0)
        policy.noteReordered(pending, now: 0.01)
        policy.supersede()
        XCTAssertFalse(policy.mayProceed(pending), "an operation kept acting after a focus it cannot repair to")
        XCTAssertNil(policy.finish(pending, wid: 1, now: 0.3))
        XCTAssertNil(policy.awaitedAnswer(now: 0.3), "nothing was asked of an app, so nothing is awaited")
    }

    /// The switch is awaited from the request until the app it aimed at answers. Only that app can: a read
    /// about anyone else says nothing about where this switch landed.
    func testASwitchIsAwaitedUntilItsOwnAppAnswers() {
        var policy = FocusIntentPolicy()
        _ = policy.request(wid: 1, pid: safari, now: 0)
        XCTAssertEqual(policy.awaitedAnswer(now: 0.05)?.wid, 1)
        policy.heardBack(pid: terminal)
        XCTAssertEqual(policy.awaitedAnswer(now: 0.06)?.wid, 1)
        policy.heardBack(pid: safari)
        XCTAssertNil(policy.awaitedAnswer(now: 0.07))
    }

    func testOnlyTheCurrentSwitchTargetCanConfirmARapidVisit() {
        var policy = FocusIntentPolicy()
        let first = policy.request(wid: 1, pid: safari, now: 0)
        let second = policy.request(wid: 2, pid: safari, now: 0.02)
        XCTAssertFalse(policy.mayProceed(first))
        XCTAssertTrue(policy.mayProceed(second))
        XCTAssertNil(policy.awaitedGeneration(from: safari, window: 1, now: 0.03))
        XCTAssertNil(policy.awaitedGeneration(from: terminal, window: 2, now: 0.03))
        XCTAssertEqual(policy.awaitedGeneration(from: safari, window: 2, now: 0.03), second)
        policy.heardBack(pid: safari)
        XCTAssertNil(policy.awaitedGeneration(from: safari, window: 2, now: 0.04))
    }

    /// The read can beat the app to its own key change, and then names the window being left.
    func testAnAnswerNamingAnotherWindowOfTheAwaitedAppIsAskedAgain() {
        var policy = FocusIntentPolicy()
        _ = policy.request(wid: 1, pid: safari, now: 0)
        XCTAssertTrue(policy.answeredTooEarly(pid: safari, wid: 2, attempt: 0, now: 0.01))
        XCTAssertFalse(policy.answeredTooEarly(pid: safari, wid: 1, attempt: 0, now: 0.01))
    }

    /// #6055: a switch that did not take keeps naming the window that kept focus, and that is the truth.
    func testAnAnswerThatPersistsThroughTheRereadsIsBelieved() {
        var policy = FocusIntentPolicy()
        _ = policy.request(wid: 1, pid: safari, now: 0)
        XCTAssertTrue(policy.answeredTooEarly(pid: safari, wid: 2, attempt: FocusIntentPolicy.earlyAnswerRereads - 1,
                                              now: 0.3))
        XCTAssertFalse(policy.answeredTooEarly(pid: safari, wid: 2, attempt: FocusIntentPolicy.earlyAnswerRereads,
                                               now: 0.4))
    }

    /// Only an answer about the awaited switch can be early: another app, no window, or nothing awaited.
    func testOnlyAnAnswerAboutTheAwaitedSwitchIsAskedAgain() {
        var policy = FocusIntentPolicy()
        XCTAssertFalse(policy.answeredTooEarly(pid: safari, wid: 2, attempt: 0, now: 0))
        _ = policy.request(wid: 1, pid: safari, now: 0)
        XCTAssertFalse(policy.answeredTooEarly(pid: terminal, wid: 2, attempt: 0, now: 0.01))
        XCTAssertFalse(policy.answeredTooEarly(pid: safari, wid: nil, attempt: 0, now: 0.01))
        XCTAssertFalse(policy.answeredTooEarly(pid: safari, wid: 2, attempt: 0,
                                               now: FocusIntentPolicy.repairHorizon + 0.01))
        policy.heardBack(pid: safari)
        XCTAssertFalse(policy.answeredTooEarly(pid: safari, wid: 2, attempt: 0, now: 0.02))
    }

    func testFocusedWindowReadPropagatesOnlyBusyErrors() {
        XCTAssertThrowsError(try FocusIntentPolicy.focusedWindowAnswer { () -> CGWindowID? in throw AxError.appUnresponsive }) { error in
            guard case AxError.appUnresponsive = error else { return XCTFail("The scheduler requires the original busy error") }
        }
        XCTAssertNil(try FocusIntentPolicy.focusedWindowAnswer { () -> CGWindowID? in throw AxError.noAnswer })
        XCTAssertNil(try FocusIntentPolicy.focusedWindowAnswer { () -> CGWindowID? in throw NSError(domain: "test", code: 1) })
        XCTAssertNil(try FocusIntentPolicy.focusedWindowAnswer { nil as CGWindowID? })
        XCTAssertEqual(try FocusIntentPolicy.focusedWindowAnswer { CGWindowID(1) }, 1)
    }

    /// An operation that bailed before its read never answers, so the wait expires on the same horizon a
    /// repair does rather than leaving every later activation of that app waiting on it.
    func testAnUnansweredSwitchStopsBeingAwaitedAtTheHorizon() {
        var policy = FocusIntentPolicy()
        _ = policy.request(wid: 1, pid: safari, now: 0)
        XCTAssertNotNil(policy.awaitedAnswer(now: FocusIntentPolicy.repairHorizon))
        XCTAssertNil(policy.awaitedAnswer(now: FocusIntentPolicy.repairHorizon + 0.01))
    }
}
