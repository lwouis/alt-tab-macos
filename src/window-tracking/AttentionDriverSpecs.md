# Attention driver — Specs

Turns the reducer's input stream into `AttentionModel` inputs, holds the model's state, and allocates the
arrival sequences the model compares. Every decision belongs to the kernel; this decides only what each event
MEANS.

The translation is the architecture. The reducer's vocabulary is shaped by where an event came from; the
model's by what it says about the user. Four groups:

- **a plain activation names an app and nothing else** — `frontProcessChanged` carries whether AltTab
  already expects a verification read. Returning to a multi-window app can require fresh evidence.
- **a namer names a window of one app** — the app answers about itself. AltTab's own switch
  is not a namer: it is heard through the activation and the app's answers, like any other switch
- **an app failing to answer names nothing, and says so** — the bounded read coming back empty is
  `focusedWindowUnknown`, which is a value rather than a silence
- **everything else names nothing** — the WindowServer's order and focus family, geometry, Spaces, discovery,
  tab reads. Lifecycle can invalidate a dead window. When fresh membership puts a previously off-Space
  window on a visible Space, the driver can ask the app for confirmation. Membership cannot name focus.

## Scenarios

### A. What is not attention

- **testPhysicalEventsAreNotAttention** — 808, 815, a system reshow and the z-order seed each move nothing and
  report `noInput`. This is the whole point of the vocabulary: physical ordering is not expressible as
  attention at all.
- **testSpaceAndDiscoveryInputsNameNothing** — the same for the Space, discovery and tab families.

### B. The two levels

- **testActivationWithNoFactAsksForARead** — activating an app nobody has answered for reports `needsRead`.
  Measured: a plain activation names no window from ANY source when the app's focused window did not change,
  and this is the one hole nothing else fills.
- **testRepeatedFactlessActivationDoesNotDuplicateTheRead** — while that bounded call is in flight, another
  activation for the same process shares it instead of spending another IPC or replacing its issue sequence.
- **testAnAppAnswerFrontsItsWindow** — the app's own answer fronts its window once that app is in front.
- **testAnAnswerFromABackgroundAppIsRecordedAndMovesNothing** — an answer from an app the user is not in is a
  fact about that app, not a bid for the front. It is recorded, not refused.
- **testReactivationConfirmsTheWindowUsingItsCurrentRepresentative** — the current answer resolves through
  the current tab mapping, even if the same window had a different representative on the last visit.
- **testActivationReadFromAnEarlierVisitAsksAgain** — if the user left and returned during a read, a
  still-unconfirmed visit gets its own read when the old call finishes.
- **testWindowOfferedBeforeActivationBeatsFallbackInEitherDeliveryOrder** — an offer still settling
  at activation supplies the answer itself; a reply to an outstanding read cannot displace a pending offer.
- If the post-focus read supplies the app's window before activation, it supersedes any older notification
  still settling. The activation may use the new answer immediately, without another read.
- **testActivationConfirmsOnlyTheWindowNamedDuringTheSameSwitch** — in SP-09 the selected window can
  answer before its app activates, and the next switch can precede both settling and the post-focus read.
  Activation confirms the latest pending answer only if it matches the same switch to that exact window.
  An earlier request for the same window cannot supply the confirmation.
- **testKnownApplicationsCanAlternateWithoutWindowReads** — an ordinary return to an app with
  one known window can reuse its last answer. A change of Space, overview or tab representative
  can still require verification.
- **testReturningAppReportingItsOldWindowBeforeTheRequestedOneDoesNotMoveBoth** — while AltTab
  awaits a particular window, a notification naming its sibling gets the programmatic quiet interval.
  The selected window can still confirm immediately (QA A-09).
- **testADifferentWindowCanStillWinWhenTheRequestedSwitchFails** — the only answer wins once
  settled. An unrelated process retains its normal input timing.
- **testMultiWindowActivationNeverCommitsThePreviousVisitsWindow** — when an app has another
  tracked window and the recorded answer predates the current visit to a different app, wait for
  AX. The switcher can still select the window just left. WL-35 checks that it remains second
  when the returning app reports a different destination.
- **testMultiWindowActivationUsesOneReadWhenTheAppIsSilent** — if no notification arrives,
  share one bounded background read. A failed read leaves the current window unknown.
- **testAnAnswerReceivedWhileAwayAvoidsAnotherMultiWindowRead** — an AX answer received since
  the last process change can precede activation. Reuse it without another call.
- During a cross-app overview selection, the app can name its window before macOS reports activation.
  **testQuickOverviewPickSettlesEvenWhenTheSystemDoesNotReportTheClick** covers a return after
  357ms in SP-09. The answer uses the user settle interval even without a recent input timestamp.
  Settling alone cannot select the window while the overview remains open.
  A settled background answer updates that app's own fact. If the app activates in the same open
  overview, dismissal can confirm its latest distinct, represented window on a visible desktop.
  Repeated reports compare with the window from before the overview. An echo of that window, an
  off-Space answer, or a window invalidated before activation still needs a fresh answer.
- An echo received while the overview was open stays provisional if it settles after dismissal and
  activation. Cancelling the overview keeps background facts without selecting a background window.
  A later activation cannot use a settled report from the cancelled overview as confirmation.
- A delayed read for an earlier visit is discarded before sending it to the app.
- **testClickAloneCannotChangeEitherLevelOfAttention** — the click asks for fresh evidence on activation.
  A timeout leaves the window unknown and the earlier history intact.
- **testOnlyANewAnswerCanConfirmAClickActivation** — a notification pending before the click cannot
  confirm that visit.
- **testVerifiedRaiseOnlyChangesDisplayOrderUntilTheAppAnswers** — a verified raise can temporarily
  reorder the switcher while AX is silent. Redirection replaces that order with confirmed focus.
- **testRaiseRequiresActivationMatchingWindowAndSameVisit** — ignore stale physical observations.
- **testAFocusThatDidNotTakeLeavesTheFrontAlone** — #6055. AltTab's switch moves nothing by itself: when the
  focus did not take, the read of the target app afterwards is a fact about that app, and the front stays
  where the OS left it.
- **testAnActivationWeAreStillWaitingOnDoesNotFrontTheCachedWindow** — the activation AltTab's own switch
  provokes arrives before the app has answered. Its cached answer is the window being left, so it neither
  fronts it nor spends a read; the answer that follows is what moves the front.
- **testAnAnswerMapsThroughTheTabRepresentative** — an app answering with a background tab moves the tile that
  stands for it, while the wid the app actually named is reported alongside.
- **testAnAppThatCannotAnswerMovesNothing** — unknown is a value. The bounded read coming back empty is
  reported rather than dropped, and no guess is substituted from stacking.

### C. Process generations and ordering

- **testUnseenPidIsRegisteredBeforeItsEvent** — an app already running when AltTab started is activated
  normally (it asks for a read) rather than as a stale generation.
- **testRelaunchedPidDoesNotInheritTheDeadProcessesFact** — a relaunched pid starts with no fact, so its first
  activation asks for a read instead of landing on the dead process's window.
- **testTheBoundedReadLosesToAnAnswerThatOvertookIt** — the read's answer carries the sequence it was ISSUED
  at, not the one it arrived at. An app that spoke for itself in the meantime keeps the last word. This is the
  one place per-process monotonicity has teeth.
- A busy app without a known window can recover on the scheduler's existing backoff within the same visit.
  A pending notification, a confirmed answer, or a change of visit ends those retries. Checking an old
  window after Mission Control takes at most one attempt.
- **testAFailedReadDoesNotCauseAnotherReadAfterTheAppAnswers** — failure returns the issue sequence; once the
  app supplies its window, a duplicate activation in the same visit costs no read.
- **testDestroyedCachedWindowMakesTheNextActivationReadAgain** — lifecycle invalidation clears a dead cached
  target, so the next activation reads rather than trying to resurrect an unknown wid.
- **testSemanticAnswerUsesTheProvidersPid** — the app observer's trusted pid is not re-inferred from a wid
  that may be untracked or recycled.

### D. Attribution

- **testEveryInputHasADistinctReasonCode** — every input maps to its own reason code, so nothing is ever
  attributed to "focus" in general.

## Seeding the front process

The model learns which app is in front from activations. An app that was already frontmost when AltTab
started produced none, so every answer it gave was about a process the model did not think was in front, and
Cmd+` inside it moved nothing. `syncFrontmost` reads the front app from the model of the world before
translating an answer, which is a correction rather than a claim about the user.
