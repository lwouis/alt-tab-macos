import XCTest

/// Pins the split between the two Space-switch reactions: the leading edge reads the topology and nothing
/// else, the trailing edge keeps the work that has to wait for the transition's storm to be over. Drives
/// `WindowEventReducer.reduce` directly — the replay harness buckets both branches' requests together and
/// swallows `.refreshUi`, so it cannot tell them apart. See WindowEventReducerSpaceSpecs.md.
final class WindowEventReducerSpaceTests: XCTestCase {

    private static let pid: pid_t = 4711
    private static let widA: CGWindowID = 5001
    private static let widB: CGWindowID = 5002

    private func window(_ wid: CGWindowID, spaceId: UInt64, order: Int) -> TrackedWindow {
        TrackedWindow(id: "wid-\(wid)", wid: wid, pid: Self.pid, title: "w\(wid)",
            size: CGSize(width: 1200, height: 800), position: CGPoint(x: 0, y: 40),
            spaceIds: [spaceId], spaceIndexes: [Int(spaceId)], isOnAllSpaces: false, spaceIsBorrowed: false,
            isFullscreen: false, isFullscreenMirrored: false, isMinimized: false, isMainWindow: false,
            isWindowlessApp: false, cgsPhantomLatch: false, lastFocusOrder: order,
            creationOrder: order, hasThumbnail: true)
    }

    /// One window on each of two Spaces, sitting on Space 1 — the shape a Space switch acts on.
    private func state() -> TrackedWindowState {
        var s = TrackedWindowState()
        s.windows = [window(Self.widA, spaceId: 1, order: 0), window(Self.widB, spaceId: 2, order: 1)]
        s.apps[Self.pid] = TrackedApp(
            state: ApplicationState(pid: Self.pid, bundleIdentifier: "com.apple.TextEdit",
                                    localizedName: "TextEdit", isHidden: false),
            isActive: true)
        s.visibleSpaces = [1]
        s.currentSpaceId = 1
        s.spaceIndexById = [1: 1, 2: 2]
        s.frontmostPid = Self.pid
        return s
    }

    func testMergeUsesSimultaneousDeparturesOfUnequalStandaloneWindows() {
        let arrived: CGWindowID = 5004
        let leaving: [CGWindowID] = [5001, 5002, 5003]
        let bar = TabGroupObservation.group(titles: ["Shell", "Shell", "Shell", "Shell"], token: 71)
        for (lastDeparture, shouldGroup) in [(11.02, true), (11.6, false)] {
            var s = state()
            s.windows = leaving.enumerated().map { index, wid in
                var existing = window(wid, spaceId: 1, order: index + 1)
                existing.size = CGSize(width: 860 + 8 * index, height: 490)
                existing.isOrderedIn = true
                return existing
            }
            var newWindow = window(arrived, spaceId: 1, order: 0)
            newWindow.size = CGSize(width: 877, height: 490)
            newWindow.isOrderedIn = true
            s.windows.insert(newWindow, at: 0)
            s.now = 10.8
            _ = WindowEventReducer.reduce(&s, .titleAndTabsRead(wid: arrived, tabGroup: bar,
                reconcileTabs: true, changedSoFar: false))
            for (wid, departure) in zip(leaving, [11, 11.01, lastDeparture]) {
                _ = WindowEventReducer.reduce(&s, .windowOrderedOut(wid: wid, inSpaceTransition: false))
                _ = WindowEventReducer.reduce(&s, .spaceMembershipChanged(wid: wid, spaceId: 1,
                    added: false, now: departure, inSpaceTransition: false))
            }
            s.now = lastDeparture + 0.02
            _ = WindowEventReducer.reduce(&s, .titleAndTabsRead(wid: arrived, tabGroup: bar,
                reconcileTabs: true, changedSoFar: false))
            let members = Set(s.groups.siblingWids(of: arrived) ?? [])
            XCTAssertEqual(members, shouldGroup ? Set([arrived] + leaving) : [])
        }
    }

    func testSwitchToIncorrectlyGroupedFinderTabKeepsTheOtherWindowVisible() {
        let join: CGWindowID = 240, leave: CGWindowID = 242, other: CGWindowID = 245
        let titles = Array(repeating: "Recents", count: 3)
        for joinFirst in [true, false] {
            var s = state()
            s.windows = [window(join, spaceId: 1, order: 2), window(leave, spaceId: 1, order: 0),
                         window(other, spaceId: 1, order: 1)]
            s.windows[0].spaceIsBorrowed = true
            s.windows[1].position = CGPoint(x: 0, y: 600)
            for i in [1, 2] {
                s.windows[i].tabGroupObservation = .group(titles: titles, token: i == 1 ? 840 : 864)
                s.windows[i].tabCount = 3
                s.windows[i].isOrderedIn = true
            }
            s.formGroup([other, join], representative: other, reason: "geometry")
            for added in [joinFirst, !joinFirst] {
                _ = WindowEventReducer.reduce(&s, .spaceMembershipChanged(wid: added ? join : leave, spaceId: 1,
                    added: added, now: added == joinFirst ? 2 : 2.001, inSpaceTransition: false))
                if !added { _ = WindowEventReducer.reduce(&s, .windowOrderedOut(wid: leave, inSpaceTransition: false)) }
            }
            _ = WindowEventReducer.reconcile(&s)
            XCTAssertEqual(Set(s.groups.siblingWids(of: join) ?? []), [join, leave])
            XCTAssertFalse(s.groups.isTabbed(other))
        }
    }

    func testCoincidentSpaceChangesCannotOverrideTwoKnownTabBars() {
        var s = state()
        s.windows = [window(100, spaceId: 1, order: 0), window(101, spaceId: 1, order: 1),
                     window(102, spaceId: 1, order: 2)]
        for i in s.windows.indices {
            s.windows[i].tabGroupObservation = .group(titles: ["Recents", "Recents"], token: i == 0 ? 700 : 800)
            s.windows[i].tabCount = 2
            s.windows[i].isOrderedIn = i != 2
        }
        s.windows[2].spaceIsBorrowed = true
        s.formGroup([101, 102], representative: 101, reason: "fixture")
        _ = WindowEventReducer.reduce(&s, .spaceMembershipChanged(wid: 100, spaceId: 1, added: false,
            now: 2, inSpaceTransition: false))
        _ = WindowEventReducer.reduce(&s, .spaceMembershipChanged(wid: 102, spaceId: 1, added: true,
            now: 2.001, inSpaceTransition: false))
        XCTAssertEqual(Set(s.groups.siblingWids(of: 102) ?? []), [101, 102])
        XCTAssertNil(s.groups.groupId(of: 100))
    }

    func testEarlyTabBarReadKeepsThePreviousWindowSecondDuringTheSwitch() {
        let join: CGWindowID = 109, leave: CGWindowID = 111, previous: CGWindowID = 114
        let bar = TabGroupObservation.group(titles: ["Recents", "Recents"], token: 247)
        var s = state()
        s.windows = [window(leave, spaceId: 1, order: 0), window(previous, spaceId: 1, order: 1),
                     window(join, spaceId: 1, order: 2), window(115, spaceId: 1, order: 3)]
        s.windows[3].isOrderedIn = true
        s.windows[0].tabGroupObservation = bar
        s.windows[1].isOrderedIn = true
        s.windows[2].tabGroupObservation = bar
        _ = WindowEventReducer.reduce(&s, .spaceMembershipChanged(wid: join, spaceId: 1, added: true,
            now: 2, inSpaceTransition: false))
        _ = WindowEventReducer.reduce(&s, .spaceMembershipChanged(wid: leave, spaceId: 1, added: false,
            now: 2.001, inSpaceTransition: false))
        XCTAssertEqual(s.window(join)?.lastFocusOrder, 0)
        let targets = s.windows.filter { $0.wid != leave }.sorted { $0.lastFocusOrder < $1.lastFocusOrder }
        XCTAssertEqual(targets.compactMap { $0.wid }, [join, previous, 115])
    }

    // MARK: - A. The leading edge is the topology read, and nothing else

    /// The leading edge exists to make ONE cheap fact current before the summon that follows it. A repaint
    /// here is the trap: the per-window membership and the WindowServer re-query have not run yet, so it
    /// draws the transition's window storm mid-churn and the list re-orders under the user. Exact equality,
    /// so re-adding any of it fails here rather than in a live run weeks later.
    func testSpaceTransitionStartedEmitsTheTopologyReadAlone() {
        var s = state()
        let effects = WindowEventReducer.reduce(&s, .spaceTransitionStarted)
        XCTAssertEqual(effects, [.refreshSpacesTopology])
    }

    /// It asks the shell to re-read `Spaces`; it is not a place to write the model. The per-window
    /// correction that follows a Space switch belongs to `.spacesSynced`, on real CGS answers.
    func testSpaceTransitionStartedTouchesNoWindowState() {
        var s = state()
        let before = s.windows
        _ = WindowEventReducer.reduce(&s, .spaceTransitionStarted)
        XCTAssertEqual(s.windows, before)
        XCTAssertEqual(s.currentSpaceId, 1)
        XCTAssertEqual(s.visibleSpaces, [1])
    }

    // MARK: - B. The trailing edge keeps the expensive half

    /// The half that has to wait for the transition's create/destroy storm to be over: an early answer here
    /// describes a state that stops being true a frame later, and would be written onto `spaceIds` as
    /// authoritative. Collapsing the two branches would either run this early or drop it.
    func testSpaceChangeSettledKeepsMembershipAndTheStateRequery() {
        var s = state()
        let effects = WindowEventReducer.reduce(&s, .spaceChangeSettled)
        XCTAssertTrue(effects.contains(.refreshSpacesTopologyAndSync))
        XCTAssertTrue(effects.contains(.queryWindowServerState(wids: [Self.widA, Self.widB])))
        XCTAssertTrue(effects.contains(.checkShortcutsForFocusedWindow))
        XCTAssertTrue(effects.contains { if case .refreshUi = $0 { return true } else { return false } })
        XCTAssertFalse(effects.contains(.refreshSpacesTopology),
                       "the settled pass owns the full refresh; emitting the leading edge's cheap read too "
                       + "would re-read the topology twice for nothing")
    }

    /// Every capture costs the OS's permission service three signature validations, and recapturing every
    /// window on every Space switch was enough to exhaust it on a busy desktop (#6067). Only the arriving
    /// Space's windows are recaptured; a window on a Space that is not on screen keeps its thumbnail.
    func testSpaceChangeSettledRecapturesOnlyWindowsOnVisibleSpaces() {
        var s = state()
        let effects = WindowEventReducer.reduce(&s, .spaceChangeSettled)
        XCTAssertTrue(effects.contains(.refreshUi(wids: [Self.widA], onlyWhileSwitcherOpen: false)),
                      "widA is on the visible Space 1, so the switch should recapture it")
        XCTAssertFalse(effects.contains(.refreshUi(wids: [Self.widA, Self.widB], onlyWhileSwitcherOpen: false)),
                       "widB is on Space 2, which is not on screen: recapturing it costs the OS for nothing")
    }

    // MARK: - C. The Spaces answer applies only to the windows it was asked about

    /// The pass captures its wid list on main, queries off-main, and lands later. A window discovered in that
    /// gap is in the model but was never asked about, so the map cannot place it — and applying the map to it
    /// anyway asserted "CGS places this window nowhere", the strong phantom signal, on a window whose own
    /// discovery had just read its Space. It went hidden until the next pass happened to cover it.
    func testAnAnswerDoesNotWipeAWindowItNeverAskedAbout() {
        var s = state()
        _ = WindowEventReducer.reduce(&s, .spacesSynced(windowToSpaces: [Self.widA: [1]],
            queried: [Self.widA], answered: [Self.widA], placedByWindowServer: [], topologyChanged: false))
        XCTAssertEqual(s.window(Self.widB)?.spaceIds, [2], "widB was never queried, so nothing was learnt")
        XCTAssertFalse(s.isPhantom(s.windows[1]))
    }

    /// Skipping is for SILENCE only. `Spaces.query` enumerates every Space and keeps whatever CGS lists, so
    /// the map is not limited to the wids the pass asked about — a window appended mid-flight is usually in
    /// it, and that answer beats the current-Space GUESS its discovery fell back on when its own per-window
    /// query came back empty. Dropping it would leave the window drawn under the wrong Space.
    func testAnAnswerIsAppliedEvenToAWindowItNeverAskedAbout() {
        var s = state()
        _ = WindowEventReducer.reduce(&s, .spacesSynced(windowToSpaces: [Self.widB: [1]],
            queried: [Self.widA], answered: [Self.widA, Self.widB],
            placedByWindowServer: [], topologyChanged: false))
        XCTAssertEqual(s.window(Self.widB)?.spaceIds, [1])
    }

    /// The other half, which must keep working: a wid the pass DID ask about, the map does not place, and the
    /// WindowServer does not place either. THAT is CGS answering "no Space", and it is what retires a group's
    /// dead members and hands a closed window to the sweep, so neither skip above may swallow it.
    func testAQueriedWindowWhoseDirectQueryFailedKeepsItsLastMembership() {
        var s = state()
        _ = WindowEventReducer.reduce(&s, .spacesSynced(windowToSpaces: [Self.widA: [1]],
            queried: [Self.widA, Self.widB], answered: [Self.widA],
            placedByWindowServer: [], topologyChanged: false))
        XCTAssertEqual(s.window(Self.widB)?.spaceIds, [2])
        XCTAssertFalse(s.isPhantom(s.windows[1]))
    }

    func testAnExplicitEmptyAnswerWipesAQueriedWindow() {
        var s = state()
        _ = WindowEventReducer.reduce(&s, .spacesSynced(
            windowToSpaces: [Self.widA: [1], Self.widB: []], queried: [Self.widA, Self.widB],
            answered: [Self.widA, Self.widB], placedByWindowServer: [], topologyChanged: false))
        XCTAssertEqual(s.window(Self.widB)?.spaceIds, [])
        XCTAssertTrue(s.isPhantom(s.windows[1]))
    }

    // MARK: - D. An empty Space answer is not evidence on its own (#5954)

    /// CGS answers a non-NULL EMPTY array for a wid it has no record of at all — measured on macOS 26 for
    /// wid 0, 1, 999999 and UINT32_MAX — so "this window is on no Space" and "there is no such window" reach
    /// the reducer as the same value, and the strong phantom signal used to hide the window on both. When the
    /// WindowServer contradicts the emptiness (it knows the wid and places it on a Space), the window keeps
    /// the last membership CGS itself reported instead of being wiped and hidden with no way back.
    func testAContradictedEmptyKeepsTheLastKnownMembership() {
        var s = state()
        _ = WindowEventReducer.reduce(&s, .spacesSynced(
            windowToSpaces: [Self.widA: [1], Self.widB: []], queried: [Self.widA, Self.widB],
            answered: [Self.widA, Self.widB], placedByWindowServer: [Self.widB], topologyChanged: false))
        XCTAssertEqual(s.window(Self.widB)?.spaceIds, [2], "the last CGS-reported membership, not a guess")
        XCTAssertFalse(s.isPhantom(s.windows[1]))
    }

    /// The contradiction must not resurrect a window CGS places somewhere new: a real answer always wins over
    /// the keep, or a window that genuinely moved Space would be frozen at its old one.
    func testAPlacedWindowStillTakesItsNewSpace() {
        var s = state()
        _ = WindowEventReducer.reduce(&s, .spacesSynced(windowToSpaces: [Self.widA: [1], Self.widB: [1]],
            queried: [Self.widA, Self.widB], answered: [Self.widA, Self.widB],
            placedByWindowServer: [Self.widB], topologyChanged: false))
        XCTAssertEqual(s.window(Self.widB)?.spaceIds, [1])
    }

    // MARK: - E. A transition that never commits, and transitions that overlap

    /// **A swipe the user abandons.** Three fingers travel a little and lift below the Dock's commit
    /// threshold: the WindowServer really does begin moving windows, so the transition's leading edge fires,
    /// and then the Space it settles on is the one it started on. Nothing changed, and the reducer must
    /// agree that nothing changed — a model that took the START of a transition as its answer would be left
    /// filtering and sorting for a Space the user never reached, with no second event coming to correct it.
    ///
    /// Only reachable live once a dock swipe could be synthesized; a
    /// commanded `SLSManagedDisplaySetCurrentSpace` always commits, so this shape could not be produced.
    func testATransitionThatNeverCommitsLeavesTheModelWhereItWas() {
        var s = state()
        let before = s.windows
        _ = WindowEventReducer.reduce(&s, .spaceTransitionStarted)
        _ = WindowEventReducer.reduce(&s, .spaceChangeSettled)
        XCTAssertEqual(s.currentSpaceId, 1)
        XCTAssertEqual(s.visibleSpaces, [1])
        XCTAssertEqual(s.windows, before, "an abandoned transition is not evidence about any window")
    }

    /// The settled pass still asks, even when nothing moved. The reducer cannot know the swipe was abandoned
    /// — only the answer can say so — so the requery is what makes the two cases converge rather than the
    /// reducer guessing between them.
    func testAnAbandonedTransitionStillRequeries() {
        var s = state()
        _ = WindowEventReducer.reduce(&s, .spaceTransitionStarted)
        let effects = WindowEventReducer.reduce(&s, .spaceChangeSettled)
        XCTAssertTrue(effects.contains(.refreshSpacesTopologyAndSync))
        XCTAssertTrue(effects.contains(.queryWindowServerState(wids: [Self.widA, Self.widB])))
    }

    /// **Swipes faster than the animation.** Each one starts a transition while the last is still running, so
    /// the leading edges arrive back to back with no settle between them. The edge carries no per-transition
    /// state, so a second one must be exactly the first — anything accumulated here would be a leak that
    /// grows with how fast the user swipes.
    func testOverlappingTransitionsAreIdempotent() {
        var s = state()
        let first = WindowEventReducer.reduce(&s, .spaceTransitionStarted)
        let snapshot = s.windows
        let second = WindowEventReducer.reduce(&s, .spaceTransitionStarted)
        XCTAssertEqual(first, second)
        XCTAssertEqual(s.windows, snapshot)
        XCTAssertEqual(s.currentSpaceId, 1)
    }

    // MARK: - G. A window admitted on attention learns its Space when its discovery lands

    private func discoveryLanded(_ wid: CGWindowID, spaceIds: [UInt64]) -> ReducerInput {
        .discoveryLanded(wid: wid, accepted: true, newlyTracked: false, adoptedAsInactiveTab: false,
                         spaceMembership: .known(spaceIds), isOrderedIn: true, tabGroup: .standalone)
    }

    /// Without the membership, the app confirming the close is read as out of scope and the window is kept.
    func testAWindowAdmittedOnAttentionLearnsItsSpaceWhenDiscoveryLands() {
        var s = state()
        _ = WindowEventReducer.reduce(&s, discoveryLanded(Self.widA, spaceIds: [1]))
        XCTAssertEqual(s.window(Self.widA)?.spaceMembershipObservation, .known([1]))
    }

    func testALaterDiscoveryDoesNotOverwriteAnObservedMembership() {
        var s = state()
        s.windows[1].spaceMembershipObservation = .known([2])
        _ = WindowEventReducer.reduce(&s, discoveryLanded(Self.widB, spaceIds: [1]))
        XCTAssertEqual(s.window(Self.widB)?.spaceMembershipObservation, .known([2]))
        XCTAssertEqual(s.window(Self.widB)?.spaceIds, [2])
    }

    // MARK: - H. A window discovered with no frame asks the WindowServer for one

    /// A window created at 0x0 and sized a millisecond later: the resize arrived while it was untracked,
    /// nothing re-read the frame, and the tile kept a 0x0 window whose capture never matched it.
    func testADiscoveryWithNoFrameAsksTheWindowServerForOne() {
        var s = state()
        s.windows[0].size = CGSize(width: 0, height: 0)
        let effects = WindowEventReducer.reduce(&s, discoveryLanded(Self.widA, spaceIds: [1]))
        XCTAssertTrue(effects.contains(.queryWindowServerState(wids: [Self.widA])))
    }

    func testADiscoveryWithAFrameAsksNothingMore() {
        var s = state()
        let effects = WindowEventReducer.reduce(&s, discoveryLanded(Self.widA, spaceIds: [1]))
        XCTAssertFalse(effects.contains(.queryWindowServerState(wids: [Self.widA])))
    }
}
