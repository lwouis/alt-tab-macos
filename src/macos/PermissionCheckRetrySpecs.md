# Permission check recovery

Permission changes trigger one read. A capture check that exceeds six seconds is unknown,
not a denial: retain the last known status and retry after 1, 2 and 4 seconds. Stop after
three retries, or immediately after a known grant, denial or skip. A new notification or
user choice replaces the pending retry and starts a new budget. There is no idle polling.

Once running, AltTab reflects an Accessibility denial immediately. Before restarting it
requires a second denial at least one second later. A burst of notifications shares the
first deadline. A grant cancels confirmation. An inconclusive reply uses the bounded
timeout budget and cannot confirm a denial. Initial permission setup never waits for a
second answer. Screen Recording alone never restarts the app.

## Test scenarios

- **testTimeoutRetriesAreBounded** — timed-out reads retry after 1, 2 and 4 seconds, then stop.
- **testAnAnswerCancelsThePendingRetry** — a known answer ends the budget and invalidates the retry
  already scheduled.
- **testANewerPermissionEventReplacesTheRetryBudget** — a new notification or user choice starts a fresh
  budget, even after the old one ran out.
- **testAKnownDenialDoesNotPoll** — a known denial ends the timeout budget.
- **testRestoredAccessCancelsRestartAndResetsTheConfirmationWindow** — a brief denial costs no restart.
- **testRepeatedNotificationsDoNotShortenOrExtendConfirmation** — two separated denials confirm a loss.
- **testTimeoutCannotConfirmRevocation** — an unknown answer cannot trigger recovery.
