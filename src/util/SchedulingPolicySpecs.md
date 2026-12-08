# SchedulingPolicy — Specs

## Summary

`SchedulingPolicy` holds the pure timing decisions behind the AX scheduling layer, extracted so they're
testable without real clocks or queues (same pattern as `SelectionResolver` / `AxQueryRouting`):

- **`ThrottleDecision`** — for one `throttleOrProceed` call: run on the leading edge, or (within the
  window) schedule a single trailing run and coalesce the rest. Used by `Throttler` and `ThrottlerWithKey`.
- **`RepaintCoalescingPolicy`** — when the open switcher repaints after an external event: a trailing
  edge one frame out that the whole burst collapses into, then a quiet period derived from what the paint
  actually cost. Each switcher session applies this to its structural repaint requests.
- **`RetryPolicy`** — backoff schedule (200ms → 1s → 2s → 5s, then 5s) and the 60s give-up, for retrying
  an AX call against an unresponsive app. Used by `AXCallScheduler`.
- **`SurfaceAcquisitionPolicy`** — may the inventory sweep spend another brute-force acquisition on a
  WindowServer surface it has repeatedly failed to find an AX element for?
- **`InactiveTabScanPolicy`** limits searches for tabs that the native tab bar names and AltTab has yet
  to track. Each requesting window has its own cursor and retry history. Windows of the same app
  share at most 250 ms of traversal every three seconds, including the first searches after launch.
  Only Finder reserves its first second for ordinary windows and notifications. Other apps can scan immediately.
  Requests for missing tabs during that time share a single deferred scan queue.
  A short search leaves its unused time available to the next window immediately.

## Test scenarios

Mirrors `SchedulingPolicyTests.swift` 1:1.

### A. ThrottleDecision
- **testThrottleFirstCallRunsNow** — no prior fire → `runNow`.
- **testThrottleAfterWindowRunsNow** — elapsed ≥ delay → `runNow` (window reset).
- **testThrottleWithinWindowSchedulesTail** — within window, no tail pending → `scheduleTail(remaining)`.
- **testThrottleWithinWindowWithPendingTailCoalesces** — within window, tail already pending → `coalesce`.
- **testThrottleClockGoingBackwardsRunsNow** — now < last (monotonic-clock guard) → `runNow`.
- **testThrottleBurstCoalescesAfterOneTail** — a burst yields one leading run, one `scheduleTail`, then `coalesce` for the rest.

### A1. ThrottleSlot

One key's throttle state, holding the work its pending tail will run. The tail runs the LATEST work offered:
callers pass closures that carry values, so running the one that scheduled the tail applied a burst's second
value and dropped its last. A window kept a stale title that way until something re-read it (#6047).

- **testThrottleSlotTailRunsTheLatestWorkOfABurst** — A runs now, B schedules the tail, C and D coalesce, the tail runs D.
- **testThrottleSlotTailRestartsTheWindow** — the tail counts as a run: the next call inside 200ms of it schedules a new tail.
- **testThrottleSlotTailWithNothingPendingRunsNothing** — a tail with no work pending returns nil and leaves the window alone.
- **testThrottleSlotLateTailCannotLandOlderWorkOverNewer** — a leading-edge run empties the slot, so a tail its queue ran late finds nothing.
- **testThrottleSlotResetRestoresTheLeadingEdge** — a reset makes the next offer a leading edge again and drops the tail queued for the abandoned window.

### A2. RepaintCoalescingPolicy

A fresh request waits 16ms so a burst can merge before drawing. If the previous paint left a later quiet
period, the request waits for that deadline instead. Quiet time is four times the measured paint cost,
floored at 16ms and capped at 200ms. This targets one fifth of main-thread time until paint cost exceeds
50ms; the ceiling then prioritizes freshness over the duty-cycle target. Main-queue stalls can delay any
scheduled repaint beyond its deadline. Committed attention settles the default target synchronously and
requests layout on the next available turn. Selection can paint during the quiet period.

Measured over a QA pass (785 requests), trailing coalescing used 361 paints against 392 for leading-edge
throttling. An app quitting with 34 windows emitted its destruction burst within 14ms. The scheduling
behavior under delayed execution and reentrant requests is covered by `CoalescedWorkTests.swift`.

- **testRepaintLoneRequestWaitsOneFrame** — a fresh request has a 16ms delay.
- **testRepaintWaitsOutAFloorLeftByThePreviousPaint** — a later quiet-period deadline wins.
- **testRepaintFloorInsideOneFrameStillWaitsAFullFrame** — a nearer deadline does not shorten merging.
- **testRepaintQuietIsFourTimesTheMeasuredCost** — 21ms of work buys 84ms of quiet.
- **testRepaintQuietFloorsAtOneFrame** — cheap paints still leave at least 16ms of quiet.
- **testRepaintQuietCapsSoAPathologicalPaintCannotStarveTheSwitcher** — a 517ms paint buys 200ms of quiet.

### B. RetryPolicy
- **testRetryBackoffSequence** — retry 0/1/2/3/4… → 200ms / 1s / 2s / 5s / 5s.
- **testRetryBackoffClampsAndFloors** — counts past the last step clamp to 5s; negative counts floor to the first step.
- **testRetryGivesUpAtThreshold** — elapsed ≥ 60s → give up.
- **testRetryDoesNotGiveUpEarly** — elapsed < 60s → keep retrying.

### C. InactiveTabScanPolicy

The situation used to be recorded BEFORE the scan ran and then refused forever, so one fruitless attempt — the
app's AX tree not ready yet, the classic at launch — permanently gave up on it, with no retry and no later
trigger. Measured live (2026-07-30): 82 tab reads named untracked tabs and the scan adopted
NOTHING, against 57 adoptions in a run whose first attempt happened to land. So the outcome is what gets
recorded, and a situation gets a small budget instead of exactly one shot.

- **testFinderRecoversOneBusyTabWithoutLosingDistantTabs** — an inactive tab can be busy on
  either side of another match. Recover the missed ID and keep advancing far enough to find
  a distant sibling. QA C-03 refuses one attributes read on a known inactive Finder tab and
  requires the user to be able to select it in the first two seconds of the same shortcut.
- **testBusyTabReadStopsAtOneRetryOrAtTheDeadline** — retry only a busy reply, once, within
  the current slice. If the deadline intervenes, leave the ID for the next slice. Dead elements
  and unsupported attributes get no retry.
- **testReplacementBarDoesNotInheritAnExhaustedSearch** — a replacement bar starts with
  its own budget and cursor even when the titles and window inventory have stayed the same.
- **testBroadTabScanResumesAfterAdoptionChangesTheMissingTitlesAndWindowSet** — broad scans and
  short probes both keep their position after a partial match on the same bar. New titles reset it.
- **testFinderHintsLeaveTheWholeSearchAvailableAfterAMiss** and
  **testFinderHintsShareTheDeadlineAndNeverSkipUnvisitedIds** — the initial near-bar probe
  first tries three IDs observed in Finder. A hint changes only search order. It costs time
  from the same slice and cannot advance the sequential cursor. C-17 exercises three bars
  with the same four titles and checks that every tab appears on the first summon.
- **testFinderValidatesSameNamedHintsInOneSnapshotEvenIfTheReplyIsLate** — check the
  hinted windows together before falling back to sequential search. Start no query past
  the deadline. A late reply still validates every returned row, ignoring absent and
  ineligible windows and consuming at most one pending title per verified window.
- **testColdTabGroupSharesItsBudgetAndFallsBackToTheWholeRegion** — a newly observed Finder tab
  group can spend up to one third of the shared slice looking near its own tab bar. Other
  windows keep their place. A miss resumes the broad search. A partial match
  continues in the region that supplied a tab. C-14 through C-16 exercise both paths at launch.
- **testFinderPublishesMatchesAfterAllPendingBarsHaveProbed** — overlapping Finder windows
  may have the same tab titles (C-17). Reserve discovered window IDs immediately. Start
  reading their attributes together when pending windows finish or the shared slice ends.
- **testLateFinderBarWakesItsTwinAndCannotPublishTheNextBatch** — an overlapping visible
  window can report its bar after the other windows. Keep the matches reserved until its
  request arrives or 350 ms elapse, once per batch. A stale timeout cannot start a scan
  or release a later batch. No wait is added to an exhausted budget.
- **testFinderPartialProbesShareOneRecoveryAfterFreshBars** — pending bars get a first turn
  before incomplete probes share a 350 ms recovery for window discovery. Repeated requests
  do not duplicate retries or replenish the shared budget.
- **testColdTabProbeContinuesAfterAdoptionChangesTheMissingTitlesAndWindowSet** — accepting a
  tab can change both the missing-title list and the window-set version. Keep the partial
  probe's cursor when the same tab bar still names a subset of the original missing tabs.
- **testPartialFinderProbeRecoversSameNamedTabBeforeTheProbeStart** — a local match can leave
  an older tab below the initial probe. Continue near the bar without repeating the hints,
  using at most a third of the shared budget per local slice. The first local miss queues a
  broad search from the original start, using only the remaining time.
- **testPartialScanRequiresTheSameTabBarEvenBeforeTheWindowListChanges** — a replacement or unknown
  tab bar starts a fresh search even if the previous adoption has not yet changed the list or titles.
- **testFruitlessScansRetryUntilThreeFullSlices** — one window can retry a miss and stops after spending
  three slice budgets on the same titles and window set. New titles or a change to the window set
  open a fresh allowance.
- **testAPartialSliceConsumesOnlyItsShareOfTheRetryBudget** — a short leftover slice charges only its
  milliseconds. The final slice is capped at the requesting window's remaining allowance.
- **testTheSweepStartsNearTheAppsOwnElementsNotAtZero** — WHERE the sweep begins is what decided whether it
  found anything. It walks AXUIElementIDs one by one under a wall-clock budget, so it covers a WINDOW of the
  id space and never the space; starting at 0 aimed that window at wherever the app was hours ago. Measured
  live: three attempts covered ids `0..<30000` (~9.7k per 250ms) and adopted nothing, while Finder's window
  elements sat at ~31000 — stopping just short, every time. A tab's window element is minted when the tab is,
  so an app's windows cluster in a narrow band and a window we already track names it; anchoring a margin
  below found them in a single attempt (the live cases went green, the slowest from 34s to 16s).
- **testARetryResumesWhereTheLastSweepStopped** — the cursor from a fruitless attempt beats the anchor, so
  retries climb the id space instead of re-walking what already failed.
- **testEachWindowSearchesTheWholeRegionForItsOwnTabs** — each requester resumes its own search.
  Another window with the same missing titles starts from the anchor. A changed window set or a
  successful search also returns to the anchor.
- **testWrongWindowAndSurplusDuplicatesDoNotFillTheMissingTitles** — a confirmed adoption consumes
  one occurrence of that title. Passing over tabs belonging to another window or surplus copies
  leaves the search running for the other requested titles.
- **testWindowsShareTheRemainingTimeAndKeepTheirPlaceInTheQueue** — the next window uses spare
  time immediately, repeated requests keep their window’s place, and exhaustion delays the next
  scan until the shared budget refills.
- **testPartialTabBudgetResumesTheUnfinishedWindow** — reaching a shorter deadline during a
  candidate inspection leaves that candidate as the next start.

### D. SurfaceAcquisitionPolicy

Sibling of `InactiveTabScanPolicy`: the same bounded, situation-keyed budget over the OTHER brute-force.

The inventory sweep acquires AX elements for WindowServer surfaces it holds none for. Other-Space acquisition
uses a remote-token sweep capped by WALL CLOCK; eligible surfaces of one process now share that 250ms
traversal, but an unresolved process set still does not fail fast and must have a finite retry budget.

**Measured live before process batching, 2026-08-28, on a 4-window desktop.** Twelve such surfaces existed
(Dock, Spotlight, Control Center, WallpaperAgent, BetterDisplay, CopyQ, a Chrome surface, PAH_Extension);
none was a window, yet each started an identical per-wid traversal. Six at a time on the 6-wide scan pool,
that was ~550ms per show and 82,167 of its 82,221 AX round trips. Process batching removes that multiplier;
this policy still bounds repeated batches whose unresolved members remain unchanged.

**Only the periodic sweep is gated.** A surface that changes state reaches `Applications.discoverWindow` on
its own event, and that path uses the cheap `kAXWindows` route with no brute-force, so refusing the sweep
cannot make a window undiscoverable.

**A window that changes nothing is the case this budget cannot judge alone**, and the caller owns that half:
it records no failure reached while the screen is locked, and drops a process's records once it starts
answering accessibility again. Without those, a wake wrote off every window AltTab did not already hold an
element for, and a quiescent background app never moved its window set to earn another attempt (#6031).

- **testAFreshSurfaceIsAlwaysAttempted** — a surface with no failure on record is swept, as before.
- **testAFailedSurfaceIsRetriedWithinTheBudget** — a failure is not a verdict: the situation keeps its three
  attempts, because an app still building its accessibility tree at launch fails transiently.
- **testAFailedSurfaceStopsAtTheCap** — past the cap the sweep leaves it out of subsequent process batches.
- **testANewWindowSetMakesTheSurfaceEligibleAgain** — the app gaining or losing a window is what plausibly
  makes a previously-unreachable element reachable, so it restarts the budget however exhausted it was.
- **testAttemptsResetOnANewSituation** — the counter is per situation, not cumulative, so a long-lived app
  that churns windows never accumulates its way into a permanent refusal.

### E. Accessibility traversal

`AxTraversalPolicy.scan` visits candidates within a 250ms slice, with no numeric ID or candidate ceiling.
Callers that restart at zero can reach high, sparse IDs while time remains. If the deadline refuses an IPC,
the resume cursor names that unfinished candidate. A completed inspection, including a missing private
element, advances the cursor. Tests cover reaching ID 30,000 within budget, contiguous timed slices,
expiration between window-id and role reads, expiration during construction, absent elements, and the end
of the UInt64 id range.
