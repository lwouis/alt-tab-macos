# WindowEventReducer — Space-transition effects — Specs

## Summary

Pins the SPLIT between the two reactions to a Space switch: `spaceTransitionStarted` (the leading edge of
the 1329/1401 burst) and `spaceChangeSettled` (its trailing edge, 250ms later). Specs + Tests without a
same-named kernel, like `WindowEventReducerPhantom`: the subject is which effects each branch emits, not a
pure function of its own.

Driven through `WindowEventReducer.reduce` directly. The replay harness cannot judge this — it records both
branches' requests into the same `pendingRequests` bucket and swallows `.refreshUi` entirely as display-side,
so a scenario replay sees no difference between the two.

## Why this exists (#5864)

v11.3.1 reacted to a Space switch on the LEADING edge of `NSWorkspace.activeSpaceDidChange`. The WindowServer
migration replaced that with a trailing-only 250ms debounce, so the active Space stayed stale for ~273ms after
every switch (measured live) and a Cmd+Tab inside that window was filtered, sorted and DISCOVERED against the
Space the user had just left. That is not merely a display filter: `Window.init` defaults a new window to
`[Spaces.currentSpaceId]` and the Space-join branch gates promotion on `visibleSpaces`, so a stale active
Space poisons the model exactly while the arriving Space's windows are being reported.

The reaction is therefore split by cost, and the split is what these tests hold in place:

- the topology is **a fact that flips** — one CGS round-trip (p50 0.097ms, measured), valid immediately
  because CGS already answers with the new Space at the first 1329. It goes on the leading edge.
- per-window membership and the WindowServer state re-query are **a state that settles** — they are what the
  transition's window storm is churning, so an early answer is a wrong answer that has to be re-taken. They
  stay on the trailing edge.

**The trap the first test guards.** The leading edge must NOT repaint. Painting the instant the Space flips
draws the transition's window storm mid-churn: the per-window membership and the WindowServer re-query have
not run, so the list is filtered and sorted against facts that are about to change, and the user watches it
re-order under them. It looks free and it is not.

## Scenarios

### A. The leading edge is the topology read, and nothing else

- **testSpaceTransitionStartedEmitsTheTopologyReadAlone** — `.spaceTransitionStarted` emits exactly
  `[.refreshSpacesTopology]`: no repaint (the mid-churn trap above), and none of the settled branch's
  expensive work.
- **testSpaceTransitionStartedTouchesNoWindowState** — the leading edge starts collecting untracked joins
  and asks the shell to re-read the topology. The tracked windows and current Space stay unchanged.

### B. The trailing edge keeps the expensive half

- **testWindowsJoiningDuringASpaceSwitchAreDiscoveredWithoutTakingFocus** — a window opened during the
  animation can join the desktop without another focus or geometry event. At reconciliation discover
  each untracked joiner still on a visible desktop once. Drop destroyed or departed surfaces and those
  already tracked. After reconciliation, discover visible arrivals immediately. Neither route promotes
  a window on a join while creation events are muted.

- **testSpaceChangeSettledKeepsMembershipAndTheStateRequery** — `.spaceChangeSettled` still emits the
  per-window Space sync, the WindowServer state re-query for every tracked window, the shortcut re-check and
  the repaint. Collapsing the two branches into one would either run this storm-time work early or lose it.
- **testSpaceChangeSettledRecapturesOnlyWindowsOnVisibleSpaces** — the repaint asks to recapture only the
  windows on a Space now on screen. Each capture costs the OS three signature validations in its permission
  service, and recapturing every window on every switch was enough to exhaust it on a busy desktop and make
  macOS ask for Screen Recording again (#6067). Windows elsewhere keep their thumbnail until focused or until
  the switcher opens.

### C. Scope and completion are separate facts

`syncSpacesState` captures the tracked wid list on main, does its Space enumeration plus per-window backfill
off-main, and applies the result when it lands. A window discovered in that gap is in the model but was never
part of the question, so the pass has nothing to say about it unless its Space enumeration happened to list it.
Treating that silence as an answer turned it into a verdict — "CGS places this window nowhere", the strong
phantom signal — and hid a window whose own discovery had just read its Space correctly, until a later pass
happened to cover it. The input carries both the wids in the issue-time scope and the wids for which a query
actually completed. Silence outside the scope and failure inside it both preserve the last membership.

- **testAnAnswerDoesNotWipeAWindowItNeverAskedAbout** — a window outside `queried` keeps its Space and stays
  shown.
- **testAQueriedWindowWhoseDirectQueryFailedKeepsItsLastMembership** — a window inside `queried` but outside
  `answered` keeps its prior Space; attempted is not answered.
- **testAnExplicitEmptyAnswerWipesAQueriedWindow** — a completed `[]` is preserved as an explicit negative,
  turns the window phantom, and feeds the dead-window sweep.
- **testAnAnswerIsAppliedEvenToAWindowItNeverAskedAbout** — the map is built by enumerating every Space, not
  from the queried list, so a window appended mid-flight is usually in it. That answer is applied: skipping is
  for silence, and dropping a fact we hold would leave the window under the current-Space guess its discovery
  fell back on.

### D. An empty Space answer is not evidence on its own

`CGSCopySpacesForWindows` answers a non-NULL **empty** array for a wid CGS has no record of at all (measured
on macOS 26: wid 0, 1, 999999 and UINT32_MAX all answer `[]`). So "this window is on no Space", "there is no
such window" and a read that found nothing arrive as one value, and the strong phantom signal hid the window
on all three, permanently, since nothing re-derives membership afterwards (#5954). `syncSpacesState` now
corroborates the wids it could not place against the WindowServer, which omits a wid it does not know and
reports a non-zero `spaceTypeMask` for one it places, and passes the contradictions to the reducer.

- **testAContradictedEmptyKeepsTheLastKnownMembership** — the WindowServer places a window whose completed
  answer is empty:
  it keeps the last membership CGS itself reported and stays shown. Stale at worst, where the alternatives
  are hiding it with no recovery path or inventing a Space other rules would read as truth.
- **testAPlacedWindowStillTakesItsNewSpace** — a real answer always beats the keep, so a window that genuinely
  changed Space is not frozen at its old one.

### E. A transition that never commits, and transitions that overlap

Both shapes became reachable once a dock swipe could be synthesized. A commanded
`SLSManagedDisplaySetCurrentSpace` always commits and always finishes before the next one starts, so neither
could be produced before, and neither was pinned.

An **abandoned swipe** — fingers travel below the Dock's commit threshold and lift — fires the transition's
leading edge and then settles on the Space it started from. The WindowServer genuinely begins moving windows
in between, so this is not a no-op at the event layer, only at the answer layer.

- **testATransitionThatNeverCommitsLeavesTheModelWhereItWas** — start, settle, nothing moved: same current
  Space, same visible Spaces, same windows. A model that treated the leading edge as the answer would be
  filtering for a Space the user never reached, and nothing later would correct it.
- **testAnAbandonedTransitionStillRequeries** — the reducer cannot tell an abandoned transition from a
  completed one; only the answer can. So the settled pass asks either way, and the two cases converge on the
  answer rather than on a guess.
- **testOverlappingTransitionsAreIdempotent** — swipes faster than the animation put two leading edges back
  to back with no settle between them. The edge holds no per-transition state, so the second is exactly the
  first.

Both have live counterparts: an abandoned swipe, and three overlapping swipes.

### F. Whole topology snapshots apply in issue order

Space queries run on a concurrent lane. Each receives a `QueryIssueOrder` token before leaving main, and only
the newest issued answer may replace `Spaces` topology. A response cannot become newer merely by reaching
main last. `TrackingTypesTests.testSnapshotAnswersOnlyApplyForTheNewestIssue` pins the fence itself; every
reactive topology read advances it, including the leading edge of a later Space transition.

### G. A window admitted on attention learns its Space when its discovery lands

Exact attention (AltTab's own target or an app's focus notification) can admit a window from its
WindowServer row before AX discovery describes it. That discovery then lands for a window that is already
tracked, so it is not `newlyTracked`, and the membership it read was dropped. The window kept
`.unavailable`, which the app-side close check reads as "outside the query's scope": a window the app had
already confirmed closed stayed in the switcher until the WindowServer retired its surface. A macOS 26 Finder
window opened and closed within a few seconds kept its surface for more than 30s (measured 2026-10-04).

- **testAWindowAdmittedOnAttentionLearnsItsSpaceWhenDiscoveryLands** — the landing records the Space it read
  for a window whose membership was never observed.
- **testALaterDiscoveryDoesNotOverwriteAnObservedMembership** — a window whose membership is already known
  keeps it: live Space events are newer than the discovery's read.

### H. A window discovered with no frame asks the WindowServer for one

An app can create a window at 0x0 and size it a millisecond later. The resize then reaches AltTab while
the window is still untracked, and nothing re-reads the frame afterwards: the window kept 0x0, and its
capture never matched it (macOS 26, 2026-10-05).

- **testADiscoveryWithNoFrameAsksTheWindowServerForOne** — a landing with a zero-size frame queries the
  WindowServer for that window.
- **testADiscoveryWithAFrameAsksNothingMore** — a landing with a real frame adds no query.

## Merging standalone windows of different sizes

During a Terminal merge, three standalone windows left the current Space together and retained their individual frames. When the visible window reports a new tab bar, AltTab can link those departures if the native tab count equals the number of departing windows plus the visible window. `testMergeUsesSimultaneousDeparturesOfUnequalStandaloneWindows` covers a tab bar reported before the departures and checks that a window that leaves later is left ungrouped.

## Switching tabs between two visible Finder windows

A Finder tab can retain another window’s frame while inactive. When a tab takes the place of a window on a Space and the other window still shows a different tab bar, AltTab keeps both windows available through the handover. This holds whichever Space notification arrives first. `testSwitchToIncorrectlyGroupedFinderTabKeepsTheOtherWindowVisible` exercises both orders.

If Finder reports the incoming tab’s bar before its window is ordered in, the two halves of the switch still identify which tab took focus. The other Finder window keeps its place as the return target while the switcher is open. `testEarlyTabBarReadKeepsThePreviousWindowSecondDuringTheSwitch` reproduces this ordering.

If the incoming window reports a different bar or a standalone window, the timing of the two
Space changes cannot override that observation (testCoincidentSpaceChangesCannotOverrideTwoKnownTabBars).
