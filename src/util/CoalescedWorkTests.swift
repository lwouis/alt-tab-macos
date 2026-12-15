import XCTest

final class CoalescedWorkTests: XCTestCase {
    private final class Queue {
        var now: UInt64 = 1_000_000_000
        var jobs = [(deadline: UInt64, work: () -> Void)]()

        func enqueue(_ delay: UInt64, _ work: @escaping () -> Void) {
            jobs.append((now + delay, work))
        }

        func repaints() -> RepaintCoalescer {
            RepaintCoalescer(now: { self.now }, arm: { deadline, fire in self.jobs = [(deadline, fire)] },
                disarm: { self.jobs.removeAll() })
        }

        func runNext() {
            let job = jobs.removeFirst()
            now = max(now, job.deadline)
            job.work()
        }
    }

    func testOverdueWindowBurstStillHasOneTimerAndReadsTheLatestRevision() {
        let queue = Queue(), session = SwitcherSession()
        let coalescer = queue.repaints()
        var painted = [String]()
        for i in 0..<34 {
            session.select(index: i, id: String(i), from: .keyboard)
            coalescer.request(.layout) { _ in painted.append(session.selectedTarget!) }
            queue.now += 25_000_000
        }
        XCTAssertEqual(queue.jobs.count, 1)
        XCTAssertTrue(painted.isEmpty)
        queue.runNext()
        XCTAssertEqual(painted, ["33"])
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testSelectionCanPaintDuringStructuralQuietWithoutPullingLayoutForward() {
        let queue = Queue(), coalescer = queue.repaints()
        var work = [RepaintCoalescer.Work]()
        let paint = { (kind: RepaintCoalescer.Work) in work.append(kind) }
        coalescer.request(.layout) { _ in queue.now += 50_000_000 }
        queue.runNext()
        let deadline = queue.now + 200_000_000
        coalescer.request(.layout, paint: paint)
        coalescer.request(.selection, paint: paint)
        coalescer.request(.selection, paint: paint)
        XCTAssertEqual(queue.jobs.count, 1)
        queue.runNext()
        XCTAssertEqual(work, [.selection])
        XCTAssertEqual(queue.jobs.first?.deadline, deadline)
        queue.runNext()
        XCTAssertEqual(work, [.selection, .layout])
    }

    func testDueLayoutIncludesPendingSelectionAndReentrantInputOwnsAnotherTurn() {
        let queue = Queue(), coalescer = queue.repaints()
        var work = [RepaintCoalescer.Work]()
        coalescer.request(.selection) { _ in XCTFail("superseded") }
        coalescer.request(.layout, urgent: true) { kind in
            work.append(kind)
            coalescer.request(.layout) { work.append($0) }
            coalescer.request(.selection) { work.append($0) }
            queue.now += 21_000_000
        }
        queue.runNext()
        let quietEnds = queue.now + 84_000_000
        XCTAssertEqual(work, [.layout])
        queue.runNext()
        XCTAssertEqual(work, [.layout, .selection])
        XCTAssertEqual(queue.jobs.first?.deadline, quietEnds)
        queue.runNext()
        XCTAssertEqual(work, [.layout, .selection, .layout])
    }

    func testClosingSessionDiscardsBothKindsOfWorkEvenIfItsWakeIsAlreadyDelivering() {
        let first = Queue(), second = Queue()
        let a = first.repaints(), b = second.repaints()
        var draws = 0
        a.request(.layout) { _ in XCTFail("closed session") }
        a.request(.selection) { _ in XCTFail("closed session") }
        let stale = first.jobs[0].work
        a.cancel()
        b.request(.selection) { _ in draws += 1 }
        stale()
        XCTAssertEqual(draws, 0)
        XCTAssertEqual(second.jobs.count, 1)
        second.runNext()
        XCTAssertEqual(draws, 1)
    }

    func testSelectionIsCommittedBeforeTheFirstFrameAndOnlyLastPresentationIsRead() {
        let session = SwitcherSession()
        for (i, id) in ["a", "b", "c"].enumerated() {
            XCTAssertTrue(session.select(index: i, id: id, from: .keyboard))
            XCTAssertEqual(session.selectedTarget, id)
        }
        XCTAssertFalse(session.gridIsPresented)
        XCTAssertEqual(SelectionResolver.selectedWindow(in: ["a", "c", "d"], at: session.selectedIndex,
            target: session.selectedTarget, id: { $0 }), "c")
        let intent = session.takePresentation()
        XCTAssertEqual(intent.scrollTarget, "c")
        XCTAssertEqual(intent.responderTarget, "c")
        XCTAssertTrue(intent.refreshPreview)
        XCTAssertNil(session.takePresentation().scrollTarget)
    }

    func testMouseCanHoverWithoutSelectingOrScrollingAndKeyboardDismissesIt() {
        let s = SwitcherSession()
        s.select(index: 0, id: "a", from: .keyboard)
        s.select(index: 1, id: "b", from: .pointer(selects: false))
        XCTAssertEqual(s.selectedTarget, "a")
        XCTAssertEqual(s.hoveredTarget, "b")
        XCTAssertNil(s.takePresentation().scrollTarget)
        XCTAssertTrue(s.select(index: 0, id: "a", from: .keyboard))
        XCTAssertNil(s.hoveredTarget)
        XCTAssertEqual(s.takePresentation().responderTarget, "a")
        s.select(index: 1, id: "b", from: .pointer(selects: true))
        XCTAssertEqual(s.selectedTarget, "b")
        XCTAssertNil(s.takePresentation().scrollTarget)
    }

    func testCatalogueReanchorsWithoutScrollingWhileKeyboardScrollFollowsItsIdentity() {
        let s = SwitcherSession()
        s.select(index: 3, id: "c", from: .keyboard)
        s.select(index: 2, id: "c", from: .catalogue)
        XCTAssertEqual(s.takePresentation().scrollTarget, "c")
        s.select(index: 1, id: "c", from: .catalogue)
        XCTAssertNil(s.takePresentation().scrollTarget)
        s.select(index: 0, id: "a", from: .keyboard)
        s.select(index: 0, id: "replacement", from: .catalogue)
        XCTAssertNil(s.takePresentation().scrollTarget)
        XCTAssertEqual(s.selectedTarget, "replacement")
    }

    func testVerticalNavigationUsesPublishedDestinationBoundsAndRespectsWrap() {
        typealias Cell = SwitcherGridNavigation.Cell
        let rows = [[Cell(id: "a", minX: 0, maxX: 50), Cell(id: "b", minX: 50, maxX: 100)],
                    [Cell(id: "c", minX: 0, maxX: 35), Cell(id: "d", minX: 35, maxX: 100)]]
        let grid = SwitcherGridNavigation(rows: rows, middleX: 50, leftToRight: true)
        XCTAssertEqual(grid.neighbour(of: "b", row: 0, step: 1, allowWrap: true), "d")
        XCTAssertEqual(grid.neighbour(of: "c", row: 1, step: 1, allowWrap: true), "a")
        XCTAssertNil(grid.neighbour(of: "a", row: 0, step: -1, allowWrap: false))
        let rtl = SwitcherGridNavigation(rows: rows.map { $0.reversed() }, middleX: 50, leftToRight: false)
        XCTAssertEqual(rtl.neighbour(of: "a", row: 0, step: 1, allowWrap: true), "c")
        XCTAssertNil(rtl.neighbour(of: "removed", row: 0, step: 1, allowWrap: true))
    }

    func testSlowReadRetainsOneFollowUpAndAppliesEveryCompletedBatch() {
        let queue = Queue()
        var batches = [Set<Int>]()
        var completions = [() -> Void]()
        var applied = 0
        let coalescer = BatchCoalescer<Int>(enqueue: { queue.enqueue(0, $0) }) { batch, finish in
            batches.append(batch)
            completions.append {
                applied += 1
                finish()
            }
        }
        coalescer.request([1])
        coalescer.request([2])
        XCTAssertEqual(queue.jobs.count, 1)
        queue.runNext()
        XCTAssertEqual(batches, [[1, 2]])
        for _ in 0..<1000 { coalescer.request([1, 3]) }
        XCTAssertTrue(coalescer.accepts(1), "Geometry input must not starve the active read")
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(batches.count, 1)
        completions.removeFirst()()
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(queue.jobs.count, 1)
        queue.runNext()
        XCTAssertEqual(batches, [[1, 2], [1, 3]])
        for _ in 0..<1000 { coalescer.request([1]) }
        completions.removeFirst()()
        XCTAssertEqual(applied, 2)
        queue.runNext()
        XCTAssertEqual(batches.last, [1])
        completions.removeFirst()()
        XCTAssertEqual(applied, 3)
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testSemanticEventInvalidatesOnlyItsWindowUntilTheFollowUpStarts() {
        let queue = Queue()
        var finishes = [() -> Void]()
        let coalescer = BatchCoalescer<CGWindowID>(enqueue: { queue.enqueue(0, $0) }) { _, finish in
            finishes.append(finish)
        }
        coalescer.request([1, 2])
        queue.runNext()
        coalescer.invalidate(ReducerInput.windowOrderedOut(wid: 1, inSpaceTransition: false).invalidatedWindowStateReads)
        coalescer.request([1])
        XCTAssertFalse(coalescer.accepts(1))
        XCTAssertTrue(coalescer.accepts(2))
        finishes.removeFirst()()
        XCTAssertFalse(coalescer.accepts(2), "Finished batches must not retain window identities")
        queue.runNext()
        XCTAssertTrue(coalescer.accepts(1))
        finishes.removeFirst()()
    }

    func testOldQueryCannotUndoANewerOrderInOrOrderOut() {
        for initiallyVisible in [false, true] {
            let queue = Queue()
            var state = visibilityState(initiallyVisible)
            var complete: (() -> Void)?
            var coalescer: BatchCoalescer<CGWindowID>!
            coalescer = BatchCoalescer(enqueue: { queue.enqueue(0, $0) }) { _, finish in
                let snapshot = WsWindowSnapshot(wid: 1, position: .zero, size: CGSize(width: 800, height: 600),
                    isFullscreen: false, isVisible: initiallyVisible)
                complete = {
                    if coalescer.accepts(snapshot.wid) {
                        _ = WindowEventReducer.reduce(&state, .windowServerStateRead([snapshot]))
                    }
                    finish()
                }
            }
            coalescer.request([1])
            queue.runNext()
            let event: ReducerInput = initiallyVisible ? .windowOrderedOut(wid: 1, inSpaceTransition: false)
                : .windowOrderedIn(wid: 1, now: 1, inSpaceTransition: false)
            coalescer.invalidate(event.invalidatedWindowStateReads)
            let effects = WindowEventReducer.reduce(&state, event)
            for effect in effects {
                if case .queryWindowServerState(let wids) = effect { coalescer.request(Set(wids)) }
            }
            XCTAssertEqual(state.window(1)?.isOrderedIn, !initiallyVisible)
            complete?()
            XCTAssertEqual(state.window(1)?.isOrderedIn, !initiallyVisible,
                "An old snapshot cannot undo the semantic edge while its follow-up is queued")
            XCTAssertEqual(queue.jobs.count, 1)
        }
    }

    func testFocusDuringTheSettledSpaceReadPreservesTheFullscreenUpdate() {
        for entering in [true, false] {
            let queue = Queue()
            var state = visibilityState(true)
            state.windows[0].isFullscreen = !entering
            var batches = [Set<CGWindowID>]()
            var finishes = [() -> Void]()
            let reads = BatchCoalescer<CGWindowID>(enqueue: { queue.enqueue(0, $0) }) { batch, finish in
                batches.append(batch)
                finishes.append(finish)
            }
            for effect in WindowEventReducer.reduce(&state, .spaceChangeSettled) {
                if case .queryWindowServerState(let wids) = effect { reads.request(Set(wids)) }
            }
            guard !queue.jobs.isEmpty else { return XCTFail("Missing settled Space read") }
            queue.runNext()
            let focus = ReducerInput.attentionCommitted(wid: 1, observed: 1, at: 1)
            reads.invalidate(for: focus)
            _ = WindowEventReducer.reduce(&state, focus)
            XCTAssertFalse(reads.accepts(1))
            finishes.removeFirst()()
            guard queue.jobs.count == 1 else { return XCTFail("Focus discarded the only fullscreen update") }
            queue.runNext()
            XCTAssertEqual(batches, [[1], [1]])
            if reads.accepts(1) {
                let snapshot = WsWindowSnapshot(wid: 1, position: .zero, size: CGSize(width: 800, height: 600),
                    isFullscreen: entering, isVisible: true)
                _ = WindowEventReducer.reduce(&state, .windowServerStateRead([snapshot]))
            }
            finishes.removeFirst()()
            XCTAssertEqual(state.window(1)?.isFullscreen, entering)
            reads.invalidate(for: focus)
            XCTAssertTrue(queue.jobs.isEmpty)
        }
    }

    func testFocusRetriesOnlyOutstandingRowsAndRemovalCancelsTheRetry() {
        let queue = Queue()
        var finishes = [() -> Void]()
        var batches = [Set<CGWindowID>]()
        let reads = BatchCoalescer<CGWindowID>(enqueue: { queue.enqueue(0, $0) }) { batch, finish in
            batches.append(batch)
            finishes.append(finish)
        }
        reads.request([1, 2, 3])
        queue.runNext()
        reads.request([2, 4])
        reads.invalidate(for: .attentionCommitted(wid: 1, observed: 2, at: 1))
        reads.invalidate(for: .attentionCommitted(wid: 1, observed: 5, at: 2))
        XCTAssertFalse(reads.accepts(1))
        XCTAssertFalse(reads.accepts(2))
        XCTAssertTrue(reads.accepts(3))
        reads.cancel(2)
        finishes.removeFirst()()
        queue.runNext()
        XCTAssertEqual(batches, [[1, 2, 3], [1, 4]])
        reads.invalidate(for: .attentionCommitted(wid: 1, observed: 1, at: 3))
        finishes.removeFirst()()
        reads.cancel(1)
        queue.runNext()
        XCTAssertEqual(batches.count, 2)
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testLifecycleSpaceAndAttentionFenceReadsButGeometryDoesNot() {
        XCTAssertEqual(ReducerInput.windowDestroyed(wid: 1).invalidatedWindowStateReads, [1])
        XCTAssertEqual(ReducerInput.livenessConfirmedDead(wid: 1).invalidatedWindowStateReads, [1])
        XCTAssertEqual(ReducerInput.spaceMembershipChanged(wid: 1, spaceId: 2, added: true,
            now: 1, inSpaceTransition: true).invalidatedWindowStateReads, [1])
        XCTAssertEqual(ReducerInput.attentionCommitted(wid: 1, observed: 2, at: 1).invalidatedWindowStateReads, [1, 2])
        XCTAssertTrue(ReducerInput.windowMovedOrResized(wid: 1, inSpaceTransition: false).invalidatedWindowStateReads.isEmpty)
    }

    private func visibilityState(_ visible: Bool) -> TrackedWindowState {
        var state = TrackedWindowState()
        var window = TrackedWindow(id: "wid-1", wid: 1, pid: 42, title: "A",
            size: CGSize(width: 800, height: 600), position: .zero,
            spaceIds: [1], spaceIndexes: [1], isOnAllSpaces: false, spaceIsBorrowed: false,
            isFullscreen: false, isFullscreenMirrored: false, isMinimized: false, isMainWindow: true,
            isWindowlessApp: false, cgsPhantomLatch: false, lastFocusOrder: 0,
            creationOrder: 0, hasThumbnail: true)
        window.isOrderedIn = visible
        state.windows = [window]
        state.apps[42] = TrackedApp(state: ApplicationState(pid: 42, bundleIdentifier: "test.app",
            localizedName: "Test", isHidden: false), isActive: true)
        state.visibleSpaces = [1]
        state.currentSpaceId = 1
        state.spaceIndexById = [1: 1]
        state.frontmostPid = 42
        return state
    }

    func testEmptyReadAnswerStillReleasesPendingWork() {
        let queue = Queue()
        var finishes = [() -> Void]()
        let coalescer = BatchCoalescer<Int>(enqueue: { queue.enqueue(0, $0) }) { _, finish in
            finishes.append(finish)
        }
        coalescer.request([])
        XCTAssertTrue(queue.jobs.isEmpty)
        coalescer.request([1])
        queue.runNext()
        coalescer.request([2])
        finishes.removeFirst()()
        queue.runNext()
        XCTAssertEqual(finishes.count, 1)
        finishes.removeFirst()()
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testRequestsDuringApplyAreRetainedInTheNextRead() {
        let queue = Queue()
        var coalescer: BatchCoalescer<Int>!
        var batches = [Set<Int>]()
        coalescer = BatchCoalescer(enqueue: { queue.enqueue(0, $0) }) { batch, finish in
            batches.append(batch)
            if batches.count == 1 { coalescer.request([2]) }
            finish()
        }
        coalescer.request([1])
        queue.runNext()
        queue.runNext()
        XCTAssertEqual(batches, [[1], [2]])
        XCTAssertTrue(queue.jobs.isEmpty)
    }
}
