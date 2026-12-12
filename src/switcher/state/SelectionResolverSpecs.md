# SelectionResolver — Specs

> **Line coverage:** `SelectionResolver.swift` 93% · _refreshed 2026-05-27 by `/coverage-explore`_

## Where the hover highlight goes when the list changes (`reanchorHover`)

- a list refresh leaves the hover alone; only the user dismisses it (keyboard selection, pointer leaving the tiles),
  and a dismissed hover stays dismissed until the pointer moves
- the hover follows the WINDOW it was on, not the position it occupied
- a window inserted or removed before it moves its index, and the highlight moves with the window
- a window that left the list takes its highlight with it: hover is cleared, never inherited by whoever
  took the slot
- no hover means no hover; there is nothing to re-anchor


## Summary

`SelectionResolver` decides **which tile is highlighted** while the switcher is open. Every time the
window list changes (a window opens/closes, an app steals focus, a search query filters the list), the
switcher calls `SelectionResolver.decide(_:)` with a snapshot of the current state and gets back a
`SelectionDecision` enum; the wrapper (`Windows`) commits that decision to the current session. Presentation then reads the
latest target and updates the highlight, scroll position and preview. Pure data in, `Equatable` decision out — no globals, no AppKit.

### The core idea: a stable "target"

Once the user moves the highlight, the selected window's id is remembered as the **target**. On every
refresh the resolver tries to keep the highlight on that same window even as the list reorders — this is
the #5665 fix (before it, a background app finishing launch could yank the highlight away mid-pick).

### A quick switch before the new app identifies its window

When macOS reports that another app took focus through Mission Control or AltTab, the window we just
left is already known. If it still heads the visible list, it is the return target until the new app
identifies its window. A focus request alone leaves the default pick in place, so a refused switch
can be retried. `testQuickReturnFollowsTheObservedChangeOfApplication` covers both routes.

The read can finish before the list changes. For at most one second, keep the exact departure window
as a fallback while it still heads the list and the requested app is in front. A newer request,
a different app or a replacement window cancels this fallback. It never writes the window order.
`testQuickReturnWhenActivationPrecedesTheNewWindowOrder` covers this interval.

Two complete shortcuts can already be waiting when macOS lets the first one run (F-01).
If the second physical press predates the first focus request, it cannot be a retry of a
refusal. While the request is still unanswered and both the request and press are less than
a second old, select the exact departure window if it still leads the list and its app remains
in front. A missing timestamp, an intervening app, or a reply without activation leaves the
ordinary selection intact. `testTwoSwitchesQueuedBeforeTheFirstFocusRequestAlternate` covers
these cases. This selection never promotes a window.

The first summon can also be the first observation that Mission Control closed. Apply the settled
selection before sorting the windows. Two quick switches then lead back to the original window and
back to the one chosen in the overview, even if the app reported that choice before it activated.
`testTwoQuickSwitchesAfterAnOverviewPickReportedBeforeActivation` exercises both destinations.

### Actions before a deferred repaint

`Windows.selectedWindow()` resolves the selected identity before focusing, closing, minimizing, hiding,
quitting, or displaying Preview. Its cached index is a fast path only while it still names that identity.
Removing a preceding window, inserting a window, or reordering the list cannot redirect an action to a
neighbor while the repaint is pending. A missing or no-longer-visible target yields no action. The next
selection refresh chooses a visible replacement and updates the target even when its index is unchanged.

Regression tests cover removals with both valid and out-of-range stale indices, insertion/reordering,
missing targets, and invalid indices without a target. `CoalescedWorkTests` also resolves the selection
while the production `RepaintCoalescer` holds the removal repaint. Live QA `F-10` closes a real background
window, releases the shortcut before repaint, and checks the window macOS actually focused.

## Behavior & edge cases (decision priority order)

1. **Search-clear** (`restoreDefaultOnSearchClear`) takes precedence — re-runs the initial pick even with no visible windows.
2. **Empty visible list** → `clearTargetAndHover`.
3. **Search best-match** (`bestMatchOnSearchChange`) → jump to the first visible (best-scored) window.
4. **No target yet** (`selectedTarget == nil`, first refresh) → "from scratch" initial pick.
5. **Target still present** → follow it to its new index (`selectAt`).
6. **Target gone after a shortcut action** (close, minimize, hide, quit, fullscreen) → the heir recorded at the
   press: after closing a native tab, a sibling tab that was hidden (the same window, now drawn by another
   tab); then the next drawn window, then the previous ones. Closing the frontmost window `[A1, A2, B]` makes
   the app focus A2, before or after the removal lands: focus first used to end on B, removal first on A2.
   Deciding from the list at the press ends on A2 either way. Any selection move by the user drops it.
7. **Target gone** otherwise → adapt to the closest visible window.

`selectedTarget` means two different things, split by `userPickedSelection`: while the user hasn't moved the
selection it is merely where the DEFAULT landed, so step 4 re-derives it on every refresh; once the user
cycles horizontally or vertically, or hovers, it is a commitment and step 5 follows THAT window by id however
the list reorders (#5665). A successful vertical move records that commitment before updating the selected index.
Conflating them was a bug: the switcher opens while the window set is still settling (tabs grouping, Spaces
settling), so the default locked onto whatever occupied the slot mid-churn and then trailed that window across
the list as things resolved — the highlight ending up on an unrelated tile.

Initial-pick rules: with the last-focused rule, pick the visible non-windowless window with the lowest
`lastFocusOrder`; the both-top-minimized edge lands on index 0; otherwise `secondVisibleIndex` — the SECOND
VISIBLE window (the one you were on before the current one), wrapping to the only visible window when there
is just one. It counts VISIBLE windows, not raw indices: hidden windows sit in the MRU too (a background tab
is fronted when discovered, then hidden once grouped), so index 0 can be hidden and index 1 be the CURRENT
window — counting indices then selected the current window itself. Windowless app entries and invisible
windows are skipped when scanning. `findTarget` only matches a target id that is currently visible.

**The front tile is stepped over because it is the window you are ON, so it is not stepped over when it
isn't.** `Apps to show: Non-active apps` removes the whole frontmost app from the list, and the same happens
whenever a filter excludes the current window (a blacklisted active app, a Space or screen scope it falls
outside of). The front tile is then already "the window you were on before", and stepping over it aims one
tile past what the user asked for: alt-tab hands them a window they never chose, and the two-window toggle
never comes back (#5941). `SelectionInputs.currentWindowIsDrawn` carries the answer; when it is false the
pick is the FIRST drawn tile as of the summon rather than the second, and every other rule is untouched.

`SelectionResolver.currentWindowIsDrawn` answers it of the APP — "is a window of the frontmost app that
could BE the current one being kept out of the list" — not of the window. The strict question ("is the
frontmost app's focused window drawn") reads `application.focusedWindow`, which can be stale or nil, and
answering it wrongly puts the default on the window the user is already looking at.

Only windows that cannot be the one on screen are skipped: a windowless placeholder, a phantom, a minimized
window. An app owning nothing else is not having anything hidden from the user, so the ordinary rule applies.
Reading it as "does some drawn tile belong to the frontmost app" was #5960: closing the last window of the
frontmost app leaves it running and still frontmost with only a placeholder, `Windowless apps: Hide` drops
that, and the pick stopped stepping over a front tile that was the very window on top of the screen — alt-tab
handed the user the window they were already looking at, and the two-window toggle took two presses to start.
An app left with only minimized windows under `Minimized windows: Hide` had the same shape.

That makes the answer exact for the filters that drop a whole app (`Non-active apps`, an Exceptions rule) and
deliberately coarse for the two that can drop the current window while a SIBLING window of the same app stays
drawn: `Spaces to show: other Spaces` and `Screens to show: screen showing AltTab`. Under those the pick still
steps one tile too far, exactly as it did before — a known gap, not a regression. The only rule that would
close it is per-window identity, and the cheap version (the frontmost app's lowest `lastFocusOrder` window)
selects the current window itself in the grouped-tab case below, where a hidden tab holds rank 0 while the
current window sits behind it. A worse bug than the one being fixed, so the gap stays.

The pick counts the MRU **as of the summon**: windows flagged `appearedAfterSummon` are stepped
over. The drawn list keeps showing the truth — a window created and focused behind the switcher takes tile 0
and pushes everything along — but "the window you were on before" is a question about the moment the shortcut
was pressed, and it does not change because something else appeared afterwards. The flag means ABSENT FROM THE LIST AT THE PRESS, not "focused since": a tab group re-electing a
different member of itself is a focus change with no newcomer, and a late read telling us who was already
frontmost only re-orders windows that were there all along, so the pick re-derives over both. Nothing is pinned: the answer is recomputed
every refresh, so a window that closes or stops being drawn drops out of it, and when stepping over leaves
nothing to land on the plain rule takes over.

**Only an ARRIVAL is stepped over, never a REPLACEMENT.** A newcomer can take the tile of a window that left
the drawn list in the same breath, and then nothing moved down for the pick to compensate for. Live case: two
Finder windows with tabs, switch a tab, summon — the incoming tab is a window the model had never tracked
(untracked inactive tabs are the norm), so it is a newcomer at tile 0, while the tab it replaced stops being
drawn. Tile 1 is still the other Finder window, and stepping over aimed one tile past it at an unrelated app.
The two are told apart by the length of the list: newcomers are stepped over only while there are more visible
windows than at the summon (`visibleCountAtSummon`), which is exactly how many of them arrived rather than
replaced. The count is measured on the summon's first selection pass — the same main-thread turn as the press,
so no event can land in between.

## Test scenarios

Mirrors `SelectionResolverTests.swift` 1:1. Groups: A initial pick · B preserve target (#5665) ·
C target removed · D search mode · E edge cases · F current window not drawn (#5941) · G answering that
question from the frontmost app's windows (#5960) · plus direct helper-kernel checks.

### A. Initial pick (`selectedTarget == nil`)
- **testInitialPickEmptyList** — no windows → `clearTargetAndHover`.
- **testInitialPickSingleVisible** — one window → `resetThenSelect(0)`.
- **testInitialPickTwoVisibleDefaultRules** — default Cmd-Tab cycles to slot 1.
- **testInitialPickTopTwoMinimized** — both top windows minimized → land on index 0, not cycle past.
- **testInitialPickUseLastFocusedRule** — alpha/space ordering → pick lowest `lastFocusOrder`.
- **testInitialPickAllInvisible** — everything filtered out → `clearTargetAndHover`.
- **testInitialPickSkipsWindowlessInLastFocusedRule** — windowless entries skipped when scanning.

### B. Preserve target across reorders (the #5665 regression cluster)
- **testPreserveTargetSameIndex** — target still at its index → `selectAt` unchanged.
- **testPreserveTargetMovedToHigherIndexAfterPhotoshopLaunch** — an app launches and reorders the list; highlight follows the target to its new slot (not a re-pick).
- **testPreserveTargetMovedToLowerIndex** — a window closed above the target; highlight follows down.
- **testPreserveTargetIndexUnchangedByCoincidence** — churn that lands the target at the same index.
- **testPreserveTargetNewWindowAppended** — new window appended at the end; target slot unchanged.
- **testPreserveTargetAcrossMultipleReorders** — repeated focus-stealing; target tracked every refresh.

### C. Target removed / no longer visible
- **testTargetRemovedAdaptToClosestBelow** — target closed; backfill the target to the window now at that index.
- **testTargetRemovedSelectedIndexOutOfBounds** — list shrank below `selectedIndex` → closest visible below.
- **testTargetBecameInvisible** — target filtered out (search or space; same path either way) → closest visible below.
- **testTargetRemovedAndListEmptied** — nothing left → `clearTargetAndHover`.
- **testTargetRemovedOnlyOneLeft** — one window remains → select it and backfill the target.
- **testActionHeirIsTheSameWhicheverOrderFocusAndRemovalArrive** — closing a window whose app focuses the
  next one lands on that window, whether the focus bump or the removal arrives first.
- **testActionHeirPrefersTheTabSiblingThatTookTheTile** — closing a native tab selects its window, now drawn by a
  tab that was hidden, wherever it sorts.
- **testActionHeirIgnoresTabSiblingsThatWereAlreadyDrawn** — with tabs as separate windows, the next window inherits.
- **testActionHeirSkipsNeighborsThatLeftToo** — quitting an app skips its other windows.
- **testActionHeirFallsBackToTheNearestPrecedingWindow** — nothing after the target → nearest window before it.
- **testActionHeirIgnoredForAnotherTarget** — a fallback recorded for another window is not used.

### D. Search-mode interactions
- **testSearchBestMatchOnSearchChange** — new query produces a best match → jump to first visible.
- **testSearchRestoreDefaultOnClear** — cleared query → restore the default initial pick.
- **testTargetPreservedInSearchMode** — target preservation works the same with search active.

### E. Edge cases
- **testEdgeSingleWindowBecomesInvisible** — the only window goes invisible → clear selection.
- **testEdgeNewWindowPushesTargetDown** — a window inserts ahead → highlight follows the target down.
- **testEdgeStaleSelectedTarget** — target id never existed (corrupt/stale) → adapt + backfill.

### F. The current window is not in the drawn list (#5941)
- **testInitialPickCurrentWindowFilteredOutLandsOnTheFrontTile** — `Non-active apps` on VS Code draws Chrome's
  two windows; the front one is the window you were on before, so the default lands there.
- **testInitialPickCurrentWindowFilteredOutTogglesBackToWhereItCameFrom** — the return trip, which is what
  makes alt-tab a toggle again instead of a walk further away each press.
- **testInitialPickCurrentWindowDrawnStillStepsOverTheFrontTile** — the control on the same list shape: with
  the current window drawn the default is still tile 1.
- **testInitialPickCurrentWindowFilteredOutWithASingleTile** — one tile left, land on it.
- **testInitialPickStepsOverANewcomerEvenWhenTheCurrentWindowIsFilteredOut** — the two step-over rules compose:
  one steps over what ARRIVED behind the switcher, the other over the window you are on.
- **testInitialPickDoesNotStepOverAReplacementWhenTheCurrentWindowIsFilteredOut** — a newcomer that replaced a
  window that left keeps the pick on the front tile; the list never grew.
- **testInitialPickFallsBackToTheFrontTileWhenSteppingOverLeavesNothing** — every drawn window arrived after
  the summon; the fallback still lands on the front tile, never on nothing.
- **testInitialPickCurrentWindowFilteredOutCountsDrawnTilesNotIndexes** — a hidden grouped tab ahead of the
  first drawn tile does not shift the answer onto raw index 0.
- **testInitialPickLastFocusedRuleIsUnaffectedByTheFlag** — alphabetical / Space ordering already picked the
  most recently focused DRAWN window; the flag leaves that path alone.
- **testSearchRestoreDefaultOnClearHonorsTheFilteredOutCurrentWindow** — clearing a query restores the #5941
  default, not the old one.
- **testUserPickedTargetIsFollowedWhenTheCurrentWindowIsFilteredOut** — a target the USER picked is still
  followed by id (#5665); the flag only says where the DEFAULT starts.
- **testInitialPickTopTwoMinimizedIsUnaffectedByTheFlag** — the both-top-minimized edge never stepped over
  anything, and still doesn't.

### G. Answering `currentWindowIsDrawn` from the frontmost app's windows (#5960)

An exact attention identity is used only while that window can still be the drawn front window. A minimized,
phantom, windowless, or background-tab identity is stale by construction; the shell then answers from the
frontmost application's viable windows. This covers the handoff after minimizing the exact window and the brief
tab-switch interval where attention still names the outgoing background tab.
- **testCurrentWindowIsDrawnIsFalseWhenARealWindowIsFilteredOut** — the #5941 case the flag exists for.
- **testCurrentWindowIsDrawnIsTrueWhenTheRealWindowIsDrawn** — its control.
- **testCurrentWindowIsDrawnIsTrueWhenOnlySomeWindowsAreFilteredOut** — one tile of the app is drawn.
- **testCurrentWindowIsDrawnIsTrueForAWindowlessFrontmostApp** — #5960: the last window was closed and
  `Windowless apps: Hide` drops the placeholder; nothing of theirs is hidden, so the front tile is stepped over.
- **testCurrentWindowIsDrawnIsTrueForADrawnWindowlessPlaceholder** — the same app with the placeholder shown.
- **testCurrentWindowIsDrawnIsTrueWhenOnlyMinimizedWindowsAreHidden** — a minimized window is not one the
  user can be looking at.
- **testCurrentWindowIsDrawnIsTrueWhenTheOnlyWindowIsADrawnMinimizedOne** — the answer does not depend on the
  minimized filter either way.
- **testCurrentWindowIsDrawnIsTrueWhenTheOnlyWindowIsPhantom** — a window we say does not exist cannot be the
  one being hidden.
- **testCurrentWindowIsDrawnIsFalseWhenAPlaceholderAccompaniesAFilteredOutWindow** — the real window still
  answers.
- **testCurrentWindowIsDrawnIsTrueWhenTheAppHasNoWindows** — nothing tracked for the frontmost app.
- **testExactAttentionAnswersForTheWindowRatherThanItsApplication** — when attention identifies the current
  window, its own filter result decides even if a sibling from the same app remains drawn.
- **testUnknownAttentionPreservesTheOrdinaryRule** — missing evidence never becomes evidence of absence.
- **testInitialPickStepsOverTheFrontTileAfterTheFrontmostAppLostItsLastWindow** — #5960 through both kernels,
  on the reporter's own steps: the pick lands on the second tile, not the window already on screen.

### Helper kernels (direct)
- **testGetLastFocusedOrderWindowIndexIgnoresWindowlessAndInvisible** — scan ignores windowless + invisible.
- **testInitialPickStepsOverWindowThatAppearedAfterSummon** — a window focused behind the switcher takes slot 0;
  the default still lands on the window that was previous when the shortcut was pressed.
- **testInitialPickFollowsALateCorrection** — the same shape without the flag (a correction about who was
  already frontmost) re-derives over the corrected order instead.
- **testInitialPickDoesNotStepOverANewcomerThatReplacedADrawnWindow** — switching a tab brings in an untracked
  window at tile 0 while the tab it replaced stops being drawn; the list is no longer, so the pick stays on
  tile 1 instead of aiming past it.
- **testInitialPickDoesNotStepOverANewcomerThatTookFocusFromAWindowThatLeft** — the same one beat earlier, with
  the focus change landing behind the switcher too.
- **testInitialPickStepsOverOnlyAsManyNewcomersAsTheListGained** — two newcomers, one of them a replacement:
  only the arrival is stepped over.
- **testInitialPickDoesNotStepOverAWindowAppendedBehindTheCurrentOne** — a newcomer appended at the back
  lengthens the list without disturbing its front, so the current window is not stepped over to pay for it.
- **testInitialPickFallsBackWhenSteppingOverLeavesNothing** — every visible window focused during the session
  → the plain rule takes over rather than returning nothing.
- **testCycleFromZeroBehavior** — `secondVisibleIndex`: empty / single-visible (wraps to it) / multi; and a
  HIDDEN window at index 0 must not shift the pick onto the CURRENT window (a background tab is fronted in the
  MRU when discovered, then hidden once grouped, so index 0 can be hidden and index 1 IS the current window —
  counting raw indices selected the current window itself).
- **testFindTargetSkipsInvisibleMatches** — finds visible id; nil for invisible/missing/nil id.
- **testDefaultSelectionRetracksModelUntilUserPicks** — an untouched default re-derives as the model settles.
- **testUserPickedTargetIsFollowedNotRederived** — the same target, once the USER chose it, is followed (#5665).
- **testVerticalNavigationCommitsTheUserPickBeforeMovingSelection** — a successful up/down move records user
  intent before changing the selected index, so an immediate model refresh follows the chosen window.
- **testDefaultDoesNotTrailAWindowThatSlidDownTheList** — the captured failure: the default locked onto a
  window that then slid down the list, dragging the highlight to a nonsense slot.

## Selection while presentation is pending

Navigation commits its window identity to the session before requesting presentation. The next Tab
starts from that identity in the current list, even when removing another window shifted its index.
Release uses the same identity throughout the display delay. Vertical navigation uses the last complete
grid's destination bounds. Before the first grid exists, up and down follow cycling order.

Keyboard movement can scroll the chosen tile into view. Hovering can change the highlight with selection
fixed, according to the hover preference. A catalogue refresh reanchors a pending scroll to the same
destination. The renderer applies the scroll, highlight, label and tile responder only to a currently
bound view. Editing a search keeps the caret in the field.

Unit cases live in `CoalescedWorkTests`. The two VM scenarios F-13 and F-14 verify the actual focus
after a removal and another Tab, and after rapidly reopening during a pending redraw.
