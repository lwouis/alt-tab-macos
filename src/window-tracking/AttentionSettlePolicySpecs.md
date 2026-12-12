# Attention settle — Specs

The rule that decides which of an app's accessibility answers reaches `AttentionModel`. Pure: arrivals in,
a deadline and a verdict out. `AttentionEngine` owns the timer and calls this.

## Why it exists

An app raising all of its windows answers once per window, 29ms apart (#5974, measured). Every answer is
true and the user went nowhere — the app puts keys back where they started. Committing each one walked the
app's whole set to the top of the MRU, seen live. Taking only the LAST answer per process is right for that
case and for a genuine switch alike, so the rule is "wait until the app stops talking", and it needs nothing
guessed in advance and taken back.

Since the attention rework this is **the only thing standing between a multi-answer burst and a scrambled
order** — no other rule looks at runs of events any more.

## The rule

- an answer supersedes whatever that process had pending, **including its deadline** — otherwise a run
  commits `settle` after its FIRST member rather than after its last
- every answer carries the process generation and ingress sequence allocated when AX delivered it; settling
  delays commitment without changing that sequence
- a deadline is identified by that unique ingress sequence, so a timer left over from a superseded answer
  commits nothing even if two offers share the same clock reading
- state is per process: one app's burst never delays another app's answer
- a process exit drops its pending answer, so a reused pid inherits nothing

Recent hardware input and cross-app overview picks use a 60ms settle, a little over the measured 29ms
spacing. Outside overview picks, a sibling reported during a pending switch gets the programmatic
interval even with recent input (see AttentionDriverSpecs). Otherwise, when the last key, mouse button or scroll event is older than 500ms,
the app gets 400ms of quiet after its last answer.
This groups both the raises 150ms apart in A-11 and the handoff in WL-04, where the destination took
focus about 310ms after the intermediate window. A user switching twice can still record both visits.

## Test scenarios

- **testARunOfAnswersCommitsOnceWithTheLastWindow** — #5974's shape: four answers 29ms apart collapse to one
  commit, naming the window the run ended on.
- **testASupersededTimerCommitsNothing** — the timer from an overtaken answer fires and is refused; without
  this the run commits once per member after all.
- **testTheDeadlineIsPushedBackByEachAnswer** — the deadline follows the LAST answer, not the first, which is
  what makes a run collapse instead of committing mid-burst.
- **testAQuietAnswerCommitsItself** — one answer with nothing after it is not a burst and commits normally.
- **testTwoAppsSettleIndependently** — a talkative app does not hold up a quiet one's answer.
- **testAProcessExitDropsItsPendingAnswer** — and a reused pid inherits nothing.
- **testRecentInputSelectsTheShortSettle** — input recency chooses latency rather than changing verdicts.
- **testAProgrammaticRunSpaced150msApartCommitsOnce** — A-11's wider raise still ends on its last answer.
- **testAnAppRedirectingFocusOnlyCommitsItsDestination** — WL-04's intermediate window never displaces the
  previous window in the history.
- **testSeparateUserSwitchesKeepBothVisits** — two keyboard-driven switches 100ms apart each count.
- **testSeparateProgrammaticSwitchesKeepBothVisits** — two app-driven changes that each settle count separately.

In `testSemanticAnswerKeepsIngressOrderAcrossSettleDelay`, a later AX answer supersedes
a pending offer even when the offer's timer fires last.
