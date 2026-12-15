# KeyboardEvents (sequencing) — Specs

> **Line coverage:** `KeyboardEventsTestable.swift` 65% · _refreshed 2026-05-27 by `/coverage-explore`_

## Summary

Global hotkey handling has to make sense of a *stream* of key-down / key-up / modifier events that the
OS doesn't always deliver cleanly. `KeyboardEventsTestable` is the state machine that interprets those
sequences — deciding when to summon the switcher, cycle, act on a window, or dismiss — and stays robust
when events are missing or arrive out of order. The suite feeds it canned event sequences and asserts
the resulting actions.

## Behavior & edge cases

- After Escape and a fresh shortcut press, earlier modifier changes delivered late only update
  the hold state. They cannot act on the new selection or stop a held Tab from repeating.
  The new hold release still commits exactly once (#6210, QA F-15, KeyRepeatGestureTests).
- During Escape dismissal, the active HID tap must forward key releases through the same path as
  presses. Only an Escape press can be absorbed. Three quick Tab presses after reopening must advance
  three times and land on the selected window before the first frame (QA F-14).

- The common flows (hold modifier → press next-window key → release) resolve to the expected
  summon/cycle/focus actions.
- A modifier-only local action requires a fresh press of one of its own modifiers.
  When Shift is held to open the switcher, M and Command-M each minimize once.
  Releasing Command and M in either order must leave the selection alone (QA G-37 and G-39).
- **Missing events**: when an expected event is dropped, the machine recovers where it safely can
  ("save the day") and otherwise degrades predictably ("can not save the day").
- **Out-of-order events** are tolerated.
- Each registered Tab pressed under one uninterrupted Option hold advances the same selection, even if the modifier release reaches the main thread before the remaining hotkeys. The gesture commits the final window once.
- With focus on release, a configured Close Window or Quit App pressed under the hold modifier acts on that
  gesture’s window before dismissal. The passive tap records the press and destination. The local AppKit
  event (or an explicitly absorbed Escape binding) authorizes the command. A missing destination ends the
  command. A catalogue change or a new session cannot retarget it.
- Earlier Tab and arrow presses contribute to the command’s selection even when the Carbon and AppKit
  deliveries catch up in the opposite order. Adding a modifier for a custom Close or Quit and immediately
  releasing the hold still acts on the window reached by the earlier navigation. A later Carbon gesture
  waits for the preceding local command.
- Modifier-only navigation (such as Shift for the previous window) counts only if it physically precedes Close or Quit. A delivered command waits for earlier modifier changes to finish. If identical unclaimed Tab presses straddle the command, Carbon cannot identify which press was delivered. The command leaves all windows and applications intact.
- Plain switching has no additional wait. If an observed command is still missing when main reaches the
  release or a later hotkey, a 100 ms timer lets an intercepted command expire. A released burst shares
  the grace period. Expiry never performs a destructive action. The run loop can delay any timer.
  A new key or repeat after the physical release cannot invoke a switcher shortcut during this wait.
  Only a command pressed under the original hold can still close a window or quit an app.
  A command already received survives this timeout. If an earlier Tab was intercepted, the command acts
  on its original destination before the switcher dismisses.
- Search editing retains its usual ownership of printable input. Search-on-release, stay-open sessions,
  unrelated keys and automatic repeats create no pending close/quit command.
- Release behavior depends on style: `doNothingOnRelease` doesn't focus; the search-on-release path does
  **not** focus the window on release (it enters search instead).
- Switching directly from one shortcut slot to another is handled.
- **Escape**: while the switcher is active (e.g. Option held), Escape fires the cancel shortcut; when the
  switcher is closed, Escape does nothing (AltTab doesn't swallow it).
- Dismissal ends logical session state immediately, but postpones AppKit and event-tap cleanup until
  the panel has released the keyboard, including when focus or a fade is still pending. A new summon
  cancels stale cleanup; its preference refresh uses the new session's state. Golden Gate scenarios
  S-20 through S-23 check that typing resumes after the selected window has focus.
- Once dismissal starts, AltTab silently discards keys still delivered to its panel, including a key that
  itself settles a delayed shortcut release. It neither acts on those keys nor sends them to the target.
  Keys that macOS delivers to another app are outside AltTab's local monitor. A new summon or an AltTab
  secondary window ends the dismissal state so their own input works normally.
  An Escape discarded this way still closes the blocked-feature gate, which takes no focus and so can
  leave AltTab receiving the key meant for it.

## Test scenarios

`KeyboardEventsTests.swift` exercises these input sequences.

- **testMostCommonSequence** — the canonical hold-modifier → next-window → release flow.
- **testHoldingShiftDoesNotNavigateOnMinimizePressOrRelease** — Control-Shift-Tab followed by M minimizes once, without a previous-window action.
- **testHoldingShiftDoesNotNavigateOnCommandReleaseAfterMinimize** — both release orders of Command-M keep the selection.
- **testEveryModifierTransitionWhileChoosingAWindow** — all 64 single-key changes for each nonempty binding in a stay-open session. Duplicate flags, ordinary keys and their repeats cannot initiate navigation.
- **testPreviousWindowRequiresAFreshModifierPress** — one step per Shift press, including after releasing another modifier or receiving duplicate flags.
- **testCustomPreviousWindowOnlyMovesWhenCompletingItsModifiers** — either Control or Shift can complete a custom Control-Shift binding.
- **testSecondMostCommonSequence** / **testSecondMostCommonSequenceVariation** — the next most common flows resolve correctly.
- **testSequenceWithMissingEventAndWeCanSaveTheDay** — a dropped event the machine can recover from.
- **testSequenceWithMissingEventAndWeCanNotSaveTheDay** — a dropped event it can't recover from → predictable degradation.
- **testOutOfOrderEvents** — events arriving out of order are handled.
- **testLostHoldReleaseIsSettledBeforeTheNextSummonCycles** — a lost modifier-up is honoured on the tile the user saw, before the next summon's key-down cycles the selection.
- **testRecordedReleaseSettlesTheSessionOpenedByItsDelayedHotkey** — a Carbon hotkey delayed behind main-thread work still commits its own physically completed gesture.
- **testInputLogSeparatesTwoPairsButKeepsTwoTabsUnderOneHoldTogether** — two complete Option-Tab pairs remain two sessions, while two Tab taps under one held Option remain one session.
- **testInputLogDoesNotClaimAKeyDownFromBeforeRegistrationChanged** — input observed while a shortcut was unregistered cannot commit a later gesture.
- **testInputLogDoesNotLetALateKeyDownPoisonTheNextGesture** — a passive-tap key-down that arrives after Carbon claimed it is consumed instead of shifting every later pairing.
- **testLiveOptionReadCannotOvertakeTheNextPhysicalTab** checks that a newer live modifier reading leaves a registered hold open until its input arrives or the existing missing-event recovery runs.
- **testNewOptionHoldDoesNotDelayThePreviousRelease** checks the boundary between two distinct holds.
- **testDisplayDelayUsesTheTimestampOfThePressCarbonClaimed** exercises the pairing between a registered summon and the physical key-down that starts its display delay. If the tap missed the press, the delay starts when AltTab schedules the display. An expired delay still lets a completed gesture dismiss its session. First-launch window discovery retains its own grace.
- **testThreeQueuedTabsUnderOneReleasedOptionCommitOnce** checks a single release arriving with two registered hotkeys still pending.
- **testSwallowedContinuationExpiresWithoutClaimingTheNextPress** checks that an unreported continuation can expire and a claimed press is recorded even when Carbon arrives first.
- **testInputLogIgnoresAutoRepeatsSoAHeldTabDoesNotShiftLaterPairs** — a held Tab's OS auto-repeats are not logged (Carbon never reports them), so two pairs delayed after the hold still each pair with their own release.
- **testInputLogForgetsAKeyDownCarbonNeverReportedSoLaterPairsStayAligned** — a press the passive tap saw but Carbon never reported (another app swallowed it, the front app had hotkeys off, it stopped the screensaver) is forgotten, so the next alt-tab does not pair with its release and close on its own (#6091).
- **testInputLogOldExpiryCannotForgetAPressAfterRegistrationChanged** — a delayed expiry from the previous registration cannot remove a new press after the log is reset.
- **testInputLogDropsAnUnmatchedClaimAtTheGestureRelease** — if the passive tap never supplies a key-down, its unmatched Carbon claim expires with that physical gesture.
- **testInputLogRecordsOnlySwitchingChordsSoTypingCannotEvictADelayedHotkey** — key-downs that are not a registered switching chord are never recorded, so shifted typing during a stall neither fills the log nor evicts the hotkey's own key-down.
- **testInputLogMatchesTheChordWithCapsLockLit** — Caps Lock in the tap's flags does not stop a hotkey pairing with its physical key-down.
- **testCloseWindowShortcut** — the close-window shortcut acts on the selection mid-session.
- **testOnReleaseDoNothing** — `doNothingOnRelease` style: releasing the modifier doesn't focus.
- **testOnReleaseToggleSearchModeDoesNotFocus** — search-on-release: releasing enters search, doesn't focus the window.
- **testTransitionFromOneShortcutToAnother** — switching slots mid-stream is handled.
- **testEscapeFiresCancelShortcutWhileSwitcherActiveWithOptionHeld** — Escape → cancel while active.
- **testEscapeDoesNothingWhenSwitcherIsClosed** — Escape is a no-op when the switcher is closed.

The held-command tests cover both main-loop drain orders, exact destinations through a catalogue change,
an AppKit event overtaking either tap or Carbon, a later Carbon gesture, a swallowed burst, late delivery
after reopening, remapped keys, Caps Lock and an absorbed Escape. AltTab QA U-18 through U-22 exercise
close/quit, interception, AltTab’s own About window and navigation preceding a close in a stalled session.
U-24 closes the target externally while W is queued and checks that both neighbouring windows survive.
