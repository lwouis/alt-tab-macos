import XCTest
import CoreGraphics

final class AttentionDriverTests: XCTestCase {
    private let pid: pid_t = 10
    private let otherPid: pid_t = 20

    /// Every wid belongs to `pid` and stands for itself, unless a test says otherwise.
    private func context(representatives: [CGWindowID: CGWindowID] = [:],
                         request: FocusIntentPolicy? = nil) -> AttentionDriver.Context {
        AttentionDriver.Context(
            generation: { ProcessGeneration(pid: $0, generation: 1) },
            representativeOf: { representatives[$0] ?? $0 },
            frontmostPid: { nil },
            awaitedGeneration: { request?.awaitedGeneration(from: $0, window: $1, now: 0.1) })
    }

    private func activated(_ driver: inout AttentionDriver, _ pid: pid_t) {
        _ = driver.decide(.appActivated(pid: pid, now: 0), context: context())
    }

    private func confirmed(_ driver: inout AttentionDriver, _ pid: pid_t, _ wid: CGWindowID) {
        activated(&driver, pid)
        _ = driver.decide(.axFocusedWindowRead(pid: pid, wid: wid, viaActivationRead: true), context: context())
    }

    // MARK: what is, and is not, attention

    /// The load-bearing one: an 808 is not a member of the vocabulary at all, so it declines without needing
    /// a rule to decline with. Every WindowServer order and focus event maps to nothing.
    func testPhysicalEventsAreNotAttention() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        for input: ReducerInput in [.windowFocused(wid: 5, now: 1),
                                    .windowOrderedIn(wid: 5, now: 1, inSpaceTransition: false),
                                    .windowOrderedOut(wid: 5, inSpaceTransition: false),
                                    .zOrderRead(widsTopFirst: [5])] {
            let outcome = driver.decide(input, context: context())
            XCTAssertNil(outcome.wid, "\(input) moved the front")
            XCTAssertEqual(outcome.reason, "noInput")
        }
    }

    func testSpaceAndDiscoveryInputsNameNothing() {
        var driver = AttentionDriver()
        let outcome = driver.decide(.spacesSynced(windowToSpaces: [:], queried: [],
            answered: [], placedByWindowServer: [], topologyChanged: false), context: context())
        XCTAssertEqual(outcome.reason, "noInput")
    }

    // MARK: the two levels

    /// An activation of an app nobody has answered for is where the bounded read fires. R6: it is the one
    /// hole nothing else fills, because a plain activation names no window from any source.
    func testActivationWithNoFactAsksForARead() {
        var driver = AttentionDriver()
        let outcome = driver.decide(.appActivated(pid: pid, now: 0), context: context())
        XCTAssertNil(outcome.wid)
        XCTAssertEqual(outcome.reason, "needsRead")
        XCTAssertEqual(outcome.readPid, pid)
    }

    /// Repeated activations while the first bounded call is still in flight share that call. Besides saving
    /// IPC, this leaves one unambiguous issue sequence for the answer to consume.
    func testBusyFirstObservationCanRecoverWithoutAnotherActivation() {
        var driver = AttentionDriver()
        let process = ProcessGeneration(pid: pid, generation: 1)
        let activation = driver.decide(.appActivated(pid: pid, now: 0), context: context())
        XCTAssertEqual(activation.readPid, pid)
        XCTAssertTrue(driver.shouldRetryFirstRead(process))
        let recovered = driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: true), context: context())
        XCTAssertEqual(recovered.wid, 2)
        XCTAssertFalse(driver.shouldRetryFirstRead(process))
    }

    func testFirstObservationStopsRetryingWhenSuperseded() throws {
        let process = ProcessGeneration(pid: pid, generation: 1)
        var driver = AttentionDriver()
        activated(&driver, pid)
        var offered = driver
        _ = try XCTUnwrap(offered.offerSemantic(pid: pid, wid: 2, context: context()))
        XCTAssertFalse(offered.shouldRetryFirstRead(process))
        activated(&driver, otherPid)
        XCTAssertFalse(driver.shouldRetryFirstRead(process))
        activated(&driver, pid)
        XCTAssertFalse(driver.shouldRetryFirstRead(process))
        let fresh = driver.decide(.axFocusedWindowReadFailed(pid: pid), context: context())
        XCTAssertEqual(fresh.readPid, pid)
        XCTAssertTrue(driver.shouldRetryFirstRead(process))
    }

    func testRepeatedFactlessActivationDoesNotDuplicateTheRead() {
        var driver = AttentionDriver()
        let first = driver.decide(.appActivated(pid: pid, now: 0), context: context())
        let second = driver.decide(.appActivated(pid: pid, now: 1), context: context())
        XCTAssertEqual(first.readPid, pid)
        XCTAssertNil(second.readPid)
        XCTAssertEqual(second.reason, "needsRead")
    }

    /// An app's own answer puts its window in front once that app is the front process.
    func testAnAppAnswerFrontsItsWindow() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        let outcome = driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: false),
            context: context())
        XCTAssertEqual(outcome.wid, 2)
        XCTAssertEqual(outcome.reason, "front")
    }

    func testSemanticAnswerKeepsIngressOrderAcrossSettleDelay() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        let offer = driver.offerSemantic(pid: pid, wid: 1, context: context())!
        XCTAssertEqual(driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: false),
            context: context()).wid, 2)
        let late = driver.decideSemantic(offer, context: context())
        XCTAssertNil(late.wid)
        XCTAssertEqual(late.reason, "ignored.staleSequence")
        XCTAssertEqual(driver.attention.visibleFront?.wid, 2)
    }

    /// R2, every namer writes a fact and never a command: an answer from an app the user is NOT in records
    /// the fact and moves nothing. It is not refused, and it is not thrown away.
    func testAnAnswerFromABackgroundAppIsRecordedAndMovesNothing() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        let outcome = driver.decide(.axFocusedWindowRead(pid: otherPid, wid: 9, viaActivationRead: false),
            context: context())
        XCTAssertNil(outcome.wid)
        XCTAssertEqual(outcome.reason, "recorded")
    }

    func testReactivationConfirmsTheWindowUsingItsCurrentRepresentative() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        _ = driver.decide(.axFocusedWindowRead(pid: pid, wid: 8, viaActivationRead: true),
            context: context(representatives: [8: 3]))
        activated(&driver, otherPid)
        let regrouped = context(representatives: [8: 4])
        let activation = driver.decide(.appActivated(pid: pid, now: 2), context: regrouped)
        XCTAssertNil(activation.wid)
        XCTAssertEqual(activation.readPid, pid)
        let answer = driver.decide(.axFocusedWindowRead(pid: pid, wid: 8, viaActivationRead: true), context: regrouped)
        XCTAssertEqual(answer.wid, 4)
        XCTAssertEqual(answer.observedWid, 8)
    }

    func testClickAloneCannotChangeEitherLevelOfAttention() {
        var driver = AttentionDriver()
        confirmed(&driver, otherPid, 8)
        confirmed(&driver, pid, 1)
        let before = driver.attention
        driver.activationClick(otherPid, wid: 9, context: context())
        XCTAssertEqual(driver.attention, before)
        let activation = driver.decide(.appActivated(pid: otherPid, now: 1), context: context())
        XCTAssertNil(activation.wid)
        XCTAssertEqual(activation.readPid, otherPid)
        XCTAssertNil(driver.attention.visibleFront)
        XCTAssertNil(driver.decide(.axFocusedWindowReadFailed(pid: otherPid), context: context()).wid)
        XCTAssertNil(driver.attention.visibleFront)
        XCTAssertEqual(driver.attention.lastAttendedWindow(otherPid)?.wid, 8)
        let answer = driver.decide(.axFocusedWindowRead(pid: otherPid, wid: 7, viaActivationRead: false), context: context())
        XCTAssertEqual(answer.wid, 7)
    }

    func testOnlyANewAnswerCanConfirmAClickActivation() throws {
        var driver = AttentionDriver()
        confirmed(&driver, pid, 1)
        let stale = try XCTUnwrap(driver.offerSemantic(pid: otherPid, wid: 8, context: context()))
        driver.activationClick(otherPid, wid: 9, context: context())
        XCTAssertNil(driver.decideSemantic(stale, context: context()).wid)
        let fresh = try XCTUnwrap(driver.offerSemantic(pid: otherPid, wid: 7, context: context()))
        let activation = driver.decide(.appActivated(pid: otherPid, now: 1), context: context())
        XCTAssertNil(activation.wid)
        XCTAssertNil(activation.readPid)
        XCTAssertEqual(driver.decideSemantic(fresh, context: context()).wid, 7)
    }

    func testVerifiedRaiseOnlyChangesDisplayOrderUntilTheAppAnswers() throws {
        var driver = AttentionDriver()
        confirmed(&driver, otherPid, 8)
        confirmed(&driver, pid, 1)
        let event = try XCTUnwrap(driver.activationClick(otherPid, wid: 9, context: context()))
        activated(&driver, otherPid)
        let before = driver.attention
        XCTAssertTrue(driver.needsOrderCheck(event))
        driver.observedOrder(event, first: 9)
        XCTAssertEqual(driver.raisedWindow, event.window)
        XCTAssertEqual(driver.attention, before)
        XCTAssertEqual((0...4).map { AttentionDriver.switcherOrder($0, raisedRank: 3) }, [1, 2, 3, 0, 4])
        let redirected = driver.decide(.axFocusedWindowRead(pid: otherPid, wid: 7, viaActivationRead: true), context: context())
        XCTAssertEqual(redirected.wid, 7)
        XCTAssertNil(driver.raisedWindow)
        XCTAssertEqual(driver.attention.visibleFront?.wid, 7)
    }

    func testRaiseRequiresActivationMatchingWindowAndSameVisit() throws {
        enum Scenario: CaseIterable { case noActivation, wrongWindow, returned, closed, exited, answerPending }
        for scenario in Scenario.allCases {
            var driver = AttentionDriver()
            confirmed(&driver, pid, 1)
            let click = try XCTUnwrap(driver.activationClick(otherPid, wid: 9, context: context()))
            if scenario != .noActivation { activated(&driver, otherPid) }
            switch scenario {
            case .returned:
                activated(&driver, pid)
                activated(&driver, otherPid)
            case .closed: _ = driver.decide(.windowDestroyed(wid: 9), context: context())
            case .exited: driver.processExited(click.window.process)
            case .answerPending: _ = driver.offerSemantic(pid: otherPid, wid: 7, context: context())
            case .noActivation, .wrongWindow: break
            }
            driver.observedOrder(click, first: scenario == .wrongWindow ? 8 : 9)
            XCTAssertNil(driver.raisedWindow, "scenario \(scenario)")
        }
    }

    func testLeavingAnUnconfirmedWindowDropsTheRaisedRankAndKeepsItsLastAnswer() throws {
        var driver = AttentionDriver()
        confirmed(&driver, otherPid, 8)
        confirmed(&driver, pid, 1)
        let event = try XCTUnwrap(driver.activationClick(otherPid, wid: 9, context: context()))
        activated(&driver, otherPid)
        driver.observedOrder(event, first: 9)
        XCTAssertEqual(driver.raisedWindow, event.window)
        activated(&driver, pid)
        XCTAssertNil(driver.raisedWindow)
        XCTAssertEqual(driver.attention.lastAttendedWindow(otherPid)?.wid, 8)
        XCTAssertEqual(driver.attention.visibleFront?.wid, 1)
    }

    /// #6055: AltTab's own switch names nothing. When the focus did not take, no activation follows, and the
    /// read AltTab makes of the target app afterwards is a fact about that app, so the front stays where the
    /// OS left it.
    func testAFocusThatDidNotTakeLeavesTheFrontAlone() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        _ = driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: false), context: context())
        let outcome = driver.decide(.axFocusedWindowRead(pid: otherPid, wid: 9, viaActivationRead: false),
            context: context())
        XCTAssertNil(outcome.wid)
        XCTAssertEqual(driver.attention.visibleFront?.wid, 2)
    }

    /// Picking another window of an app AltTab has just asked to switch: the activation arrives before the
    /// app has answered, and its cached answer is the window the user is leaving. Fronting that one would
    /// leave it at the top of the order until the real answer lands, and one tile from the next default pick.
    func testAnActivationWeAreStillWaitingOnDoesNotFrontTheCachedWindow() {
        var driver = AttentionDriver()
        activated(&driver, otherPid)
        _ = driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: false), context: context())
        var request = FocusIntentPolicy()
        _ = request.request(wid: 5, pid: pid, now: 0)
        let activation = driver.decide(.appActivated(pid: pid, now: 1), context: context(request: request))
        XCTAssertNil(activation.wid)
        XCTAssertNil(activation.readPid, "the read that answers this one is already out")
        let answer = driver.decide(.axFocusedWindowRead(pid: pid, wid: 5, viaActivationRead: false),
            context: context())
        XCTAssertEqual(answer.wid, 5)
    }

    func testReturningAppReportingItsOldWindowBeforeTheRequestedOneDoesNotMoveBoth() throws {
        var driver = AttentionDriver()
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        var request = FocusIntentPolicy()
        _ = request.request(wid: 2, pid: pid, now: 0)
        let ctx = context(request: request)
        let old = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 1, context: ctx))
        var timer = AttentionSettlePolicy()
        let delay = driver.settleInterval(for: old, recentInputAge: 0.02)
        let armed = timer.offer(old, now: 0, settle: delay)
        XCTAssertNil(driver.decide(.appActivated(pid: pid, now: 0.01), context: ctx).wid)
        if armed.deadline <= 0.20, let due = timer.fire(pid: pid, token: armed.token) {
            XCTAssertNil(driver.decideSemantic(due, context: ctx).wid, "Do not move the previous window up")
        }
        let target = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: ctx))
        XCTAssertNotNil(target.requestedBy)
        XCTAssertEqual(driver.decideSemantic(target, context: ctx).wid, 2)
        XCTAssertNil(driver.decideSemantic(old, context: ctx).wid)
    }

    func testADifferentWindowCanStillWinWhenTheRequestedSwitchFails() throws {
        var driver = AttentionDriver()
        var request = FocusIntentPolicy()
        _ = request.request(wid: 2, pid: pid, now: 0)
        let ctx = context(request: request)
        _ = driver.decide(.appActivated(pid: pid, now: 0.01), context: ctx)
        let actual = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 3, context: ctx))
        XCTAssertEqual(driver.settleInterval(for: actual, recentInputAge: 0), AttentionSettlePolicy.programmaticSettle)
        XCTAssertEqual(driver.decideSemantic(actual, context: ctx).wid, 3)
        let other = try XCTUnwrap(driver.offerSemantic(pid: otherPid, wid: 9, context: ctx))
        XCTAssertEqual(driver.settleInterval(for: other, recentInputAge: 0), AttentionSettlePolicy.userSettle)
    }

    func testActivationConfirmsOnlyTheWindowNamedDuringTheSameSwitch() throws {
        enum Scenario: CaseIterable { case match, differentWindow, earlierSwitch, beforeRequest, replaced }
        for scenario in Scenario.allCases {
            var driver = AttentionDriver()
            confirmed(&driver, pid, 1)
            confirmed(&driver, otherPid, 9)
            var request = FocusIntentPolicy()
            if scenario != .beforeRequest { _ = request.request(wid: 2, pid: pid, now: 0) }
            let answer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: scenario == .differentWindow ? 3 : 2,
                context: context(request: request)))
            if scenario == .earlierSwitch || scenario == .beforeRequest {
                _ = request.request(wid: 2, pid: pid, now: 0.05)
            }
            if scenario == .replaced { _ = driver.offerSemantic(pid: pid, wid: 3, context: context(request: request)) }
            let activation = driver.decide(.appActivated(pid: pid, now: 0.1), context: context(request: request))
            XCTAssertEqual(activation.wid, scenario == .match ? 2 : nil, String(describing: scenario))
            XCTAssertNil(activation.readPid)
            if scenario == .match { XCTAssertNil(driver.decideSemantic(answer, context: context()).wid) }
        }
    }

    /// An app that answers with a background tab names the tile that stands for it, since that is what the
    /// switcher draws.
    func testAnAnswerMapsThroughTheTabRepresentative() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        let outcome = driver.decide(.axFocusedWindowRead(pid: pid, wid: 8, viaActivationRead: false),
            context: context(representatives: [8: 3]))
        XCTAssertEqual(outcome.wid, 3)
        XCTAssertEqual(outcome.observedWid, 8, "the tile is what moves; the wid the app named is reported")
    }

    /// R5, unknown is a value: an app that cannot say which of its windows is focused does not get one
    /// guessed for it from stacking order. The bounded read coming back empty is the one input that says so.
    func testAnAppThatCannotAnswerMovesNothing() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        let outcome = driver.decide(.axFocusedWindowReadFailed(pid: pid), context: context())
        XCTAssertNil(outcome.wid)
    }

    // MARK: process generations

    /// An app already running when AltTab started must not answer as a stale generation.
    func testUnseenPidIsRegisteredBeforeItsEvent() {
        var driver = AttentionDriver()
        let outcome = driver.decide(.appActivated(pid: pid, now: 0), context: context())
        XCTAssertEqual(outcome.reason, "needsRead")
    }

    /// A relaunched pid does not inherit the dead process's facts.
    func testRelaunchedPidDoesNotInheritTheDeadProcessesFact() {
        var driver = AttentionDriver()
        activated(&driver, pid)
        _ = driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: false), context: context())
        driver.processExited(ProcessGeneration(pid: pid, generation: 1))
        let relaunched = AttentionDriver.Context(
            generation: { ProcessGeneration(pid: $0, generation: 2) },
            representativeOf: { $0 },
            frontmostPid: { nil })
        let outcome = driver.decide(.appActivated(pid: pid, now: 1),
            context: relaunched)
        XCTAssertEqual(outcome.reason, "needsRead", "the new generation starts with no fact of its own")
    }

    /// R1, per-process monotonicity: the bounded read's answer carries the sequence it was ISSUED at, so an
    /// app that spoke for itself in the meantime keeps the last word.
    func testTheBoundedReadLosesToAnAnswerThatOvertookIt() {
        var driver = AttentionDriver()
        let outcome = driver.decide(.appActivated(pid: pid, now: 0), context: context())
        XCTAssertEqual(outcome.reason, "needsRead")
        _ = driver.decide(.axFocusedWindowRead(pid: pid, wid: 3, viaActivationRead: false), context: context())
        let late = driver.decide(.axFocusedWindowRead(pid: pid, wid: 1, viaActivationRead: true), context: context())
        XCTAssertEqual(late.reason, "ignored.staleSequence")
        XCTAssertEqual(driver.attention.visibleFront?.wid, 3)
    }

    func testActivationReadFromAnEarlierVisitAsksAgain() {
        for failed in [false, true] {
            var driver = AttentionDriver()
            activated(&driver, pid)
            activated(&driver, otherPid)
            activated(&driver, pid)
            let old: ReducerInput = failed ? .axFocusedWindowReadFailed(pid: pid)
                : .axFocusedWindowRead(pid: pid, wid: 1, viaActivationRead: true)
            let retry = driver.decide(old, context: context())
            XCTAssertNil(retry.wid)
            XCTAssertEqual(retry.readPid, pid)
            let fresh = driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: true), context: context())
            XCTAssertEqual(fresh.wid, 2)
        }
    }

    func testWindowOfferedBeforeActivationBeatsFallbackInEitherDeliveryOrder() throws {
        for answerFirst in [false, true] {
            var driver = AttentionDriver()
            confirmed(&driver, pid, 1)
            confirmed(&driver, otherPid, 9)
            let offer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: context()))
            let activated = driver.decide(.appActivated(pid: pid, now: 1), context: context())
            XCTAssertNil(activated.readPid)
            XCTAssertNil(activated.wid)
            let read = ReducerInput.axFocusedWindowRead(pid: pid, wid: 1, viaActivationRead: true)
            if answerFirst { XCTAssertNil(driver.decide(read, context: context()).wid) }
            XCTAssertEqual(driver.decideSemantic(offer, context: context()).wid, 2)
            if !answerFirst { XCTAssertNil(driver.decide(read, context: context()).wid) }
            XCTAssertEqual(driver.attention.visibleFront?.wid, 2)
        }
    }

    func testPostFocusAnswerBeforeActivationSupersedesTheSettlingNotification() throws {
        for readWindow: CGWindowID in [1, 2] {
            var driver = AttentionDriver()
            confirmed(&driver, pid, 1)
            confirmed(&driver, otherPid, 9)
            let settling = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 1, context: context()))
            let read = driver.decide(.axFocusedWindowRead(pid: pid, wid: readWindow, viaActivationRead: false), context: context())
            XCTAssertNil(read.wid)
            let activation = driver.decide(.appActivated(pid: pid, now: 1), context: context())
            let delayed = driver.decideSemantic(settling, context: context())
            XCTAssertEqual(activation.wid, readWindow)
            XCTAssertNil(activation.readPid)
            XCTAssertNil(delayed.wid)
            XCTAssertEqual(driver.attention.visibleFront?.wid, readWindow)
        }
    }

    func testAnInFlightReadCannotBeatAnOfferedWindow() throws {
        for readFirst in [false, true] {
            var driver = AttentionDriver()
            activated(&driver, otherPid)
            let activation = driver.decide(.appActivated(pid: pid, now: 1), context: context())
            XCTAssertEqual(activation.readPid, pid)
            let offer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: context()))
            let read = ReducerInput.axFocusedWindowRead(pid: pid, wid: 1, viaActivationRead: true)
            if readFirst { XCTAssertNil(driver.decide(read, context: context()).wid) }
            XCTAssertEqual(driver.decideSemantic(offer, context: context()).wid, 2)
            if !readFirst { XCTAssertNil(driver.decide(read, context: context()).wid) }
            XCTAssertEqual(driver.attention.visibleFront?.wid, 2)
        }
    }

    func testAWindowOfferedDuringAnEarlierVisitCannotConfirmTheNextOne() throws {
        var driver = AttentionDriver()
        activated(&driver, pid)
        let old = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 1, context: context()))
        activated(&driver, otherPid)
        activated(&driver, pid)
        XCTAssertNil(driver.decideSemantic(old, context: context()).wid)
        XCTAssertNil(driver.attention.visibleFront)
    }

    func testAnOfferThatSettlesInTheBackgroundUpdatesTheNextOrdinaryVisit() throws {
        var driver = AttentionDriver()
        confirmed(&driver, pid, 1)
        let offer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: context()))
        confirmed(&driver, otherPid, 9)
        let background = driver.decideSemantic(offer, context: context())
        XCTAssertEqual(background.reason, "recorded")
        XCTAssertNil(background.wid)
        let returned = driver.decide(.appActivated(pid: pid, now: 1), context: context())
        XCTAssertEqual(returned.wid, 2)
        XCTAssertNil(returned.readPid)
    }

    func testMultiWindowActivationNeverCommitsThePreviousVisitsWindow() throws {
        var driver = AttentionDriver()
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        var ctx = context()
        ctx.hasOtherWindow = { $0.wid == 1 }
        let activation = driver.decide(.appActivated(pid: pid, now: 1), context: ctx)
        XCTAssertNil(activation.wid)
        XCTAssertEqual(activation.readPid, pid)
        XCTAssertNil(driver.attention.visibleFront)
        XCTAssertEqual(driver.previousWindowWhileConfirming?.wid, 9)
        let answer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: ctx))
        XCTAssertFalse(driver.shouldSendScheduledRead(answer.process))
        XCTAssertEqual(driver.decideSemantic(answer, context: ctx).wid, 2)
        XCTAssertNil(driver.previousWindowWhileConfirming)
    }

    func testMultiWindowActivationUsesOneReadWhenTheAppIsSilent() {
        for answer: CGWindowID? in [1, 2, nil] {
            var driver = AttentionDriver()
            confirmed(&driver, pid, 1)
            confirmed(&driver, otherPid, 9)
            var ctx = context()
            ctx.hasOtherWindow = { _ in true }
            let activation = ReducerInput.appActivated(pid: pid, now: 1)
            XCTAssertEqual(driver.decide(activation, context: ctx).readPid, pid)
            XCTAssertNil(driver.decide(activation, context: ctx).readPid)
            let read = answer.map { ReducerInput.axFocusedWindowRead(pid: pid, wid: $0, viaActivationRead: true) }
            XCTAssertEqual(driver.decide(read ?? .axFocusedWindowReadFailed(pid: pid), context: ctx).wid, answer)
            XCTAssertEqual(driver.attention.visibleFront?.wid, answer)
        }
    }

    func testAnAnswerReceivedWhileAwayAvoidsAnotherMultiWindowRead() {
        var driver = AttentionDriver()
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        var ctx = context()
        ctx.hasOtherWindow = { _ in true }
        let answer = driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: false), context: ctx)
        XCTAssertNil(answer.wid)
        let activation = driver.decide(.appActivated(pid: pid, now: 1), context: ctx)
        XCTAssertEqual(activation.wid, 2)
        XCTAssertNil(activation.readPid)
    }

    func testKnownApplicationsCanAlternateWithoutWindowReads() {
        var driver = AttentionDriver()
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        for index in 0..<100 {
            let (app, window): (pid_t, CGWindowID) = index.isMultiple(of: 2) ? (pid, 1) : (otherPid, 9)
            let activation = driver.decide(.appActivated(pid: app, now: Double(index)), context: context())
            XCTAssertEqual(activation.wid, window)
            XCTAssertNil(activation.readPid)
        }
    }

    func testAnObservedOverviewOrAnInvisibleSpaceRequiresWindowEvidence() {
        for afterOverview in [false, true] {
            var driver = AttentionDriver()
            var observations = context()
            observations.onOtherSpace = { !afterOverview && $0 == 1 }
            observations.selectionSnapshot = { (afterOverview ? 1 : 0, false) }
            confirmed(&driver, pid, 1)
            confirmed(&driver, otherPid, 9)
            let activation = driver.decide(.appActivated(pid: pid, now: 1), context: observations)
            XCTAssertNil(activation.wid)
            XCTAssertEqual(activation.readPid, pid)
            let answer = driver.decide(.axFocusedWindowRead(pid: pid, wid: 2, viaActivationRead: true), context: observations)
            XCTAssertEqual(answer.wid, 2)
        }
    }

    func testSwitchToAnActualOtherSpaceVerifiesTheWindowWhenThatSpaceBecomesVisible() {
        var driver = AttentionDriver()
        var observations = context()
        observations.onOtherSpace = { $0 == 1 }
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        XCTAssertEqual(driver.decide(.appActivated(pid: pid, now: 1), context: observations).readPid, pid)
        let read = ReducerInput.axFocusedWindowRead(pid: pid, wid: 1, viaActivationRead: true)
        XCTAssertNil(driver.decide(read, context: observations).wid)
        XCTAssertNil(driver.spacesUpdated(context: observations))
        XCTAssertEqual(driver.spacesUpdated(context: context()), pid)
        XCTAssertEqual(driver.decide(read, context: context()).wid, 1)
        XCTAssertNil(driver.spacesUpdated(context: context()))
    }

    func testSelectionReportedAfterDismissalNeedsNoFallbackCall() throws {
        var driver = AttentionDriver()
        var open = context()
        open.selectionSnapshot = { (1, true) }
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        XCTAssertNil(driver.decide(.appActivated(pid: pid, now: 1), context: open).readPid)
        XCTAssertNil(driver.overviewEnded(context: open).readPid)
        XCTAssertEqual(driver.overviewEnded(context: context()).readPid, pid)
        let selected = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: context()))
        XCTAssertEqual(driver.decideSemantic(selected, context: context()).wid, 2)
        XCTAssertFalse(driver.shouldSendScheduledRead(selected.process))
    }

    func testQuickOverviewPickSettlesEvenWhenTheSystemDoesNotReportTheClick() throws {
        for activationFirst in [false, true] {
            var driver = AttentionDriver()
            confirmed(&driver, pid, 1)
            confirmed(&driver, otherPid, 9)
            var open = context()
            open.selectionSnapshot = { (1, true) }
            open.onOtherSpace = { $0 == 1 }
            let activation = ReducerInput.appActivated(pid: pid, now: 0)
            if activationFirst { _ = driver.decide(activation, context: open) }
            let pick = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: open))
            let delay = driver.settleInterval(for: pick, recentInputAge: 1)
            XCTAssertEqual(delay, AttentionSettlePolicy.userSettle)
            if !activationFirst { _ = driver.decide(activation, context: open) }
            if delay <= 0.357 { XCTAssertNil(driver.decideSemantic(pick, context: open).wid) }
            var closed = open
            closed.selectionSnapshot = { (1, false) }
            XCTAssertEqual(driver.overviewEnded(context: closed).wid, 2)
            let ordinary = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 3, context: closed))
            XCTAssertEqual(driver.settleInterval(for: ordinary, recentInputAge: 1), AttentionSettlePolicy.programmaticSettle)
        }
    }

    func testDismissalCommitsTheLastSettledOnSpaceWindowBeforeTheQuickReturn() throws {
        var driver = AttentionDriver()
        var open = context()
        open.selectionSnapshot = { (1, true) }
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        XCTAssertNil(driver.decide(.appActivated(pid: pid, now: 1), context: open).wid)
        for wid: CGWindowID in [1, 3, 2] {
            let offer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: wid, context: open))
            XCTAssertNil(driver.decideSemantic(offer, context: open).wid)
        }
        let dismissed = driver.overviewEnded(context: context())
        XCTAssertEqual(dismissed.wid, 2)
        XCTAssertNil(dismissed.readPid)
        activated(&driver, otherPid)
        XCTAssertEqual(driver.attention.lastAttendedWindow(pid)?.wid, 2)
    }

    func testCachedWindowReportedDuringOverviewCannotDisplaceTheWindowWeLeft() throws {
        for settlesAfterDismissal in [true, false] {
            var driver = AttentionDriver()
            var open = context()
            open.selectionSnapshot = { (1, true) }
            confirmed(&driver, pid, 1)
            confirmed(&driver, otherPid, 9)
            XCTAssertNil(driver.decide(.appActivated(pid: pid, now: 1), context: open).wid)
            let echo = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 1, context: open))
            if settlesAfterDismissal { XCTAssertNil(driver.overviewEnded(context: context()).readPid) }
            let ignored = driver.decideSemantic(echo, context: settlesAfterDismissal ? context() : open)
            XCTAssertNil(ignored.wid)
            XCTAssertEqual(ignored.readPid, settlesAfterDismissal ? pid : nil)
            if !settlesAfterDismissal { XCTAssertEqual(driver.overviewEnded(context: context()).readPid, pid) }
            let selected = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: context()))
            XCTAssertEqual(driver.decideSemantic(selected, context: context()).wid, 2)
        }
    }

    func testOverviewEchoReceivedBeforeActivationCannotConfirmTheDismissedOverview() throws {
        var driver = AttentionDriver()
        var open = context()
        open.selectionSnapshot = { (1, true) }
        var closed = context()
        closed.selectionSnapshot = { (1, false) }
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        let echo = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 1, context: open))
        _ = driver.overviewEnded(context: closed)
        XCTAssertNil(driver.decide(.appActivated(pid: pid, now: 1), context: closed).wid)
        let rejected = driver.decideSemantic(echo, context: closed)
        XCTAssertNil(rejected.wid)
        XCTAssertEqual(rejected.readPid, pid)
        XCTAssertEqual(driver.previousWindowWhileConfirming?.wid, 9)
        let picked = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: closed))
        XCTAssertEqual(driver.decideSemantic(picked, context: closed).wid, 2)
    }

    func testCancellingAnOverviewKeepsTheBackgroundAppsOwnAnswer() throws {
        for settlesWhileOpen in [true, false] {
            var driver = AttentionDriver()
            var ctx = context()
            var visible = true
            ctx.selectionSnapshot = { (1, visible) }
            confirmed(&driver, pid, 1)
            confirmed(&driver, otherPid, 9)
            let offer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: ctx))
            if settlesWhileOpen { XCTAssertNil(driver.decideSemantic(offer, context: ctx).wid) }
            visible = false
            XCTAssertNil(driver.overviewEnded(context: ctx).wid)
            if !settlesWhileOpen { XCTAssertNil(driver.decideSemantic(offer, context: ctx).wid) }
            XCTAssertEqual(driver.attention.visibleFront?.wid, 9)
            XCTAssertEqual(driver.attention.lastAttendedWindow(pid)?.wid, 2)
            let later = driver.decide(.appActivated(pid: pid, now: 2), context: ctx)
            XCTAssertNil(later.wid)
            XCTAssertEqual(later.readPid, pid)
        }
    }

    func testWindowDestroyedDuringAnOverviewCannotConfirmTheActivation() throws {
        var driver = AttentionDriver()
        var ctx = context()
        var visible = true
        ctx.selectionSnapshot = { (1, visible) }
        confirmed(&driver, otherPid, 9)
        let offer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 2, context: ctx))
        XCTAssertNil(driver.decideSemantic(offer, context: ctx).wid)
        _ = driver.decide(.windowDestroyed(wid: 2), context: ctx)
        XCTAssertNil(driver.decide(.appActivated(pid: pid, now: 1), context: ctx).wid)
        visible = false
        let dismissed = driver.overviewEnded(context: ctx)
        XCTAssertNil(dismissed.wid)
        XCTAssertEqual(dismissed.readPid, pid)
    }

    func testDeferredReadForAnEarlierVisitIsDroppedBeforeCallingTheApp() {
        var driver = AttentionDriver()
        var changed = context()
        changed.onOtherSpace = { $0 == 1 }
        confirmed(&driver, pid, 1)
        confirmed(&driver, otherPid, 9)
        XCTAssertEqual(driver.decide(.appActivated(pid: pid, now: 0), context: changed).readPid, pid)
        activated(&driver, otherPid)
        XCTAssertNil(driver.decide(.appActivated(pid: pid, now: 1), context: changed).readPid)
        let process = ProcessGeneration(pid: pid, generation: 1)
        XCTAssertFalse(driver.shouldSendScheduledRead(process))
        XCTAssertEqual(driver.decide(.axFocusedWindowReadFailed(pid: pid), context: changed).readPid, pid)
        XCTAssertTrue(driver.shouldSendScheduledRead(process))
    }

    func testAnUnrepresentableOfferReleasesItsClaimOnConfirmation() throws {
        var driver = AttentionDriver()
        let offer = try XCTUnwrap(driver.offerSemantic(pid: pid, wid: 1, context: context()))
        XCTAssertNil(driver.decide(.appActivated(pid: pid, now: 1), context: context()).readPid)
        XCTAssertEqual(driver.readAfterUnrepresentedOffer(offer, context: context()), pid)
        XCTAssertNil(driver.readAfterUnrepresentedOffer(offer, context: context()))
        _ = driver.decide(.axFocusedWindowReadFailed(pid: pid), context: context())
        XCTAssertEqual(driver.decide(.appActivated(pid: pid, now: 2), context: context()).readPid, pid)
    }

    /// A failed factless read is forgotten, and once the app later supplies a fact its next activation does
    /// not spend another IPC verifying the fact it just supplied.
    func testAFailedReadDoesNotCauseAnotherReadAfterTheAppAnswers() {
        var driver = AttentionDriver()
        XCTAssertEqual(driver.decide(.appActivated(pid: pid, now: 0),
            context: context()).reason, "needsRead")
        _ = driver.decide(.axFocusedWindowReadFailed(pid: pid), context: context())
        _ = driver.decide(.axFocusedWindowRead(pid: pid, wid: 3, viaActivationRead: false), context: context())
        XCTAssertEqual(driver.attention.visibleFront?.wid, 3)
        let next = driver.decide(.appActivated(pid: pid, now: 1), context: context())
        XCTAssertEqual(driver.attention.visibleFront?.wid, 3)
        XCTAssertNil(next.readPid)
    }

    /// Destroying the cached target clears the per-app fact. The next plain activation asks the app again
    /// instead of emitting attention for a wid the reducer can no longer apply.
    func testDestroyedCachedWindowMakesTheNextActivationReadAgain() {
        var driver = AttentionDriver()
        _ = driver.decide(.appActivated(pid: pid, now: 0), context: context())
        _ = driver.decide(.axFocusedWindowRead(pid: pid, wid: 3, viaActivationRead: true), context: context())
        _ = driver.decide(.windowDestroyed(wid: 3), context: context())
        let next = driver.decide(.appActivated(pid: pid, now: 1), context: context())
        XCTAssertEqual(next.reason, "needsRead")
        XCTAssertEqual(next.readPid, pid)
    }

    /// The observer already knows which process posted the notification. A recycled or not-yet-tracked wid
    /// must not be attributed through the current window table.
    func testSemanticAnswerUsesTheProvidersPid() {
        var driver = AttentionDriver()
        activated(&driver, otherPid)
        let offer = driver.offerSemantic(pid: otherPid, wid: 9, context: context())!
        let outcome = driver.decideSemantic(offer, context: context())
        XCTAssertEqual(outcome.wid, 9)
        XCTAssertEqual(driver.attention.visibleFront?.process.pid, otherPid)
    }

    // MARK: reason codes

    /// Every input maps to a reason code, so nothing can be attributed to "focus" in general.
    func testEveryInputHasADistinctReasonCode() {
        let inputs: [ReducerInput] = [
            .windowFocused(wid: 1, now: 0),
            .windowOrderedIn(wid: 1, now: 0, inSpaceTransition: false),
            .appActivated(pid: 1, now: 0),
            .axFocusedWindowRead(pid: 1, wid: 1, viaActivationRead: false),
            .axFocusedWindowRead(pid: 1, wid: 1, viaActivationRead: true),
            .axFocusedWindowReadFailed(pid: 1),
            .zOrderRead(widsTopFirst: []),
        ]
        let reasons = inputs.map { AttentionDriver.reason(for: $0) }
        XCTAssertEqual(reasons, ["ws808", "ws815", "activation", "axFocusedRead", "axActivationRead",
                                 "axReadFailed", "zOrderSeed"])
    }
}
