# Focus intent — Specs

The rule that decides which of several in-flight focus operations may still touch the screen, and what a
superseded one owes when it already did. Pure: requests and step reports in, a verdict and an optional
repair out. `Window.focus()` owns the queue and the private APIs, and calls this.

## Why it exists

Focusing a window across apps takes two kinds of call, and only one of them fronts the process:

- `_SLPSSetFrontProcessWithOptions` sets the front process — the menu bar — *and* raises the target window
- `makeKeyWindow` and `kAXRaiseAction` only move a window in the global z-order

`Window.focus()` runs all of them in one operation on the shared 4-wide `accessibilityCommandsQueue`, and
returns without waiting. Two alt-tabs in quick succession are therefore two operations running concurrently:
they start in order and finish in any order. `raiseWindow` is a raw `AXUIElementPerformAction` against a
foreign app, bounded only by the process-wide 1s messaging timeout, and the stale-element retry behind it
(#5586) costs up to 1.25s more — so an operation can stay in flight for seconds against a re-switch the user
performs in ~200ms.

When the older operation's z-order call lands after the newer one's front-switch, the menu bar names the new
app while the old app's window sits on top. That split is only reachable because the two kinds of call can
interleave; nothing else in `focus()` moves them apart.

## Returning during a file drag

On macOS 27.3, activating the drag source's app can restore its last key window
even when the user chose another one. If the app is in the background, its last
focused window is known and different, and the left button is still down,
request AXMain on the target before activation. A failed request does not
prevent the normal switch. A newer intent supersedes this step too.

FX-36 verifies the round trip, one file delivered on mouse-up, and typing into
the selected window without clicking. I-27 keeps the same-app path independent.

## The rule

- a request supersedes every earlier one, and only the newest may act — an operation checks before each step,
  so one blocked in the AX timeout stops at the next boundary instead of spending its retry budget
- a superseded operation that already moved the z-order owes a **repair**: the current intent is re-asserted
  so the newest switch, not the stale one, is what the user ends up looking at. The z-order call is a post to
  another process, which cannot be recalled, so bailing alone leaves the screen wrong
- an operation that bailed before touching anything owes nothing, so a bail never costs a redundant re-front
- a stale operation aiming at the SAME window as the current intent owes nothing either: its late raise puts
  exactly the window the user asked for on top
- every z-order call reports, not just the first, so the one-repair rule below compares against when an
  operation LAST touched the screen — the raise can land a second after the front that preceded it
- a repair is refused once the current intent is older than `repairHorizon`, so a very late operation cannot
  yank a front the user has since chosen themselves
- one repair per intent, not one per stale operation: a repair issued after a stale operation's last z-order
  touch already covers it
- a repair runs under the intent it repairs and allocates no generation, so it cannot supersede that intent
  or provoke a further repair
- a focus this policy cannot re-assert — AltTab's own window, or a windowless app, which `Window.focus()`
  reaches without a target wid — still supersedes what is pending, with nothing to repair to

The window order does not follow the intent: it follows what the OS reports once an operation or a repair
has run (`WindowServerEvents.readFocusedWindowAfterFocusing`). A repair that re-fronts the wrong window is
therefore visible in the next switcher as the window the user is actually in, rather than hidden behind an
order that claims the switch succeeded (#6055).

On macOS 27.3 the target app can report its focused window before Workspace delivers the activation
notification. If the read also observes that app in front, apply both observations together. Discard a
superseded read before it can clear the newer request or update the order. The app's own notification
can confirm the exact requested window. Record the visit as soon as both the activation and the
notification have arrived for the same request. SP-09 exercises two quick return switches with
another window of the same app on a different desktop.

## What is still awaited

A request also records that AltTab is now waiting to hear where focus landed, until the read answers for that
app (`heardBack`) or `repairHorizon` passes — an operation that bailed before its read never answers at all.
It has one reader, and that reader does not write the order from the request either. Attention leaves the
app's cached answer out of the activation this focus provokes: the cached answer is about the window being
LEFT, so fronting it walks that window to the top of the order until the real answer lands (16ms median,
181ms at the 75th percentile, measured over a full pass) and then leaves it sitting one tile from the next
summon's default pick.

The read itself can be too early. The focus calls return before the app has moved its key window, so a read
that lands first names the window being left, exactly like the cached answer. An answer naming another window
of the awaited app is therefore asked again, up to three times 100ms apart, and believed only if it persists:
then it is a switch that did not take (#6055). Measured in a macOS 27 VM (2026-10-04): the read 7ms after the
switch named Finder's previous window and left it second in the order, above the window the user came from.

A busy app can also run out the read's 250ms cap. That is not an answer: the activation has already deferred to
this read, and an app that recovers posts no focus change of its own, so dropping it left the order on the
window the user came from until something else made the app speak. The read is asked again with the
scheduler's backoff (200ms, 1s, 2s, then every 5s), within its 60-second retry budget. Measured in a macOS 27 VM
(2026-10-21) with Finder stopped for 5s after an alt-tab: the read timed out and the order never moved; with
the read asked again, it landed on the first try after Finder resumed.

Nothing else in AltTab may act on a switch it has not heard back about. A second alt-tab that beats the
answer finds the order unmoved and picks the same window again, which is what the user sees on screen
anyway: two switches into the same window rather than a toggle AltTab cannot yet know it owes.

Un-minimizing (step 0) is the one step that runs before the operation has touched the screen, and a supersede
caught there owes nothing. Counting the restore as a z-order move and repairing on that exit was tried and
measured useless (2026-09-09): the re-front lands while macOS is still animating the window out of
the Dock, and the restore draws over it afterwards. A restore already in flight cannot be recalled by anything
the operation does on its way out — the window ends up on top of the one the user switched to, under that
window's menu bar. Repairing it would take a re-assert scheduled after the animation, which is not this.

Fronting is what `_SLPSSetFrontProcessWithOptions` does, so a superseded operation that got that far must
still run the cross-Space origin repair (#4507). That step is gated on having fronted, never on being
current — bailing out of it would leak the clobber it exists to undo.

## Verifying the result

The live QA setup holds verification before its snapshot with `--qa-hold-focus-verification`, poses and
witnesses the covering window, then releases it with `--qa-resume-focus-verification`. These Debug-only
controls preserve the production snapshot and repair guards; they prevent the test's cover from arriving
after the one-shot check. The separate execution delay tests a native switch while a repair is queued.

A switch can report success at every step and still leave the previous app's window over the target (#6064).
In the reporter's captures (macOS 26.6.2, Zoom, Finder, Terminal) the target app was front and the raise had
returned success, yet another app's window stayed above the target from +30ms to +150ms after the switch, and
nothing moved it on its own. A second raise brought the target forward every time.

So 150ms after the operation, AltTab reads the on-screen order once. It raises the target again when the same
intent is still current, the target's app is still front, and a visible normal-level window from another app
overlaps the target from above. It repeats only the raise: the front-switch has visibly landed, and the
key-window click is not something to post twice. A correct order, a newer focus request, another app in
front, a transparent or floating window, a window that does not overlap, or one of the target app's own
windows leaves the switch alone. Immediately before the delayed raise executes, a bounded read must still
name the target as the focused window of the frontmost app. Native clicks and Cmd-Tab do not create an
AltTab generation, so the generation alone is insufficient. An unknown focused window or an execution
more than one second after verification was scheduled cancels the repair. The freshly read element is
raised once; there is no stale-element retry that could outlive that check.

`testDeferredRaiseRequiresTheSameNativeFocusAtExecution` covers native app/window changes and unknown
focus. `testDeferredRaiseStopsAfterTheDeadlineOrANewerAltTab` covers delayed and superseded work.

## Test scenarios

- **testANewerRequestSupersedesTheOlderOne** — the fast alt-tab, in one line: two requests, and only the
  second may act.
- **testTheNewestRequestAlwaysProceeds** — after any number of requests only the last proceeds, so a backlog
  collapses rather than replaying.
- **testASupersededOpThatAlreadyReorderedAsksForARepair** — the case a bail alone misses: the older
  operation's raise already landed, so the newest intent has to be re-asserted.
- **testASupersededOpThatNeverReorderedAsksForNoRepair** — it stopped before touching the screen, so there is
  nothing to undo and AltTab does not re-front for free.
- **testTheCurrentOpAsksForNoRepair** — the ordinary single switch emits nothing.
- **testARepairIsRefusedOnceTheIntentIsStale** — past `repairHorizon` the user has moved on, and a repair
  would take the front away from them.
- **testTwoStaleOpsProduceOneRepair** — the first repair already re-asserted the intent both of them
  clobbered.
- **testARepairDoesNotCascade** — an operation reports its outcome once, so the re-assert cannot start
  another round.
- **testARepeatedFocusOfTheSameWindowStillSupersedes** — the generation is per request, not per window; the
  older operation bails even when both name the same target.
- **testAStaleOpAimedAtTheCurrentTargetAsksForNoRepair** — its late raise lands on the very window the newest
  intent wants on top, so re-fronting would be work for a screen that is already right.
- **testTheLastTouchIsWhatTheOneRepairRuleCompares** — the front and the raise of one operation are up to a
  second apart; a repair issued between them does not cover the raise, and the operation still owes one.
- **testSupersedingWithoutATargetStopsPendingOpsAndOwesNoRepair** — the windowless-app and own-window routes:
  everything pending stops, and no wid is re-asserted because none was named.
- **testASwitchIsAwaitedUntilItsOwnAppAnswers** — only the app the switch aimed at can say where it landed, so
  a read about anyone else leaves the wait standing.
- **testAnAnswerNamingAnotherWindowOfTheAwaitedAppIsAskedAgain** — the read beat the app to its own key
  change and names the window being left; the target itself is believed at once.
- **testAnAnswerThatPersistsThroughTheRereadsIsBelieved** — #6055: a switch that did not take keeps naming the
  window that kept focus, and after the rereads that is what the order shows.
- **testOnlyAnAnswerAboutTheAwaitedSwitchIsAskedAgain** — another app, an app with no answer, nothing awaited,
  or a wait past the horizon: the answer is taken as it is.
- **testFocusedWindowReadPropagatesOnlyBusyErrors** — a read cut short by the cap preserves the exact busy
  error for the scheduler; other errors become no window, and successful answers (including nil) are preserved.
  This unit test does not execute the scheduler's retries or macOS focus delivery.
- **testAnUnansweredSwitchStopsBeingAwaitedAtTheHorizon** — an operation that bailed before its read never
  answers, and the wait expires rather than holding every later activation of that app.
- **testCurrentTargetCoveredByAnotherAppNeedsARaise** — the captured failure: the target app is front while
  another app's overlapping window remains above its target.
- **testCorrectZOrderNeedsNoRaise** — the ordinary successful switch pays no second Accessibility call.
- **testSupersededOrNoLongerFrontTargetNeedsNoRaise** — a delayed verification cannot undo a newer user
  action.
- **testATargetMissingFromTheScreenNeedsNoRaise** — a target the on-screen list does not show (a Space
  transition still animating) is not evidence of a covered window.
- **testNonCoveringAndTransparentWindowsNeedNoRaise** — unrelated windows, invisible overlays, floating
  windows and the target app's own windows are not mistaken for a failed switch.
