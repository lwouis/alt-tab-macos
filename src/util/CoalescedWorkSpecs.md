# CoalescedWork

Main-thread scheduling adapters with injectable clocks and queues for deterministic tests.

## RepaintCoalescer

Each switcher session owns one reschedulable main-queue timer. The first open builds the grid from the
current model. Until that grid has been presented, input changes the target without scheduling a paint.

A selection change requests the next available main turn. A catalogue change requests layout after the
quiet period in `SchedulingPolicySpecs.md`. A further selection can paint during that quiet period without
bringing layout forward. When both are due, layout also presents the current selection. Each delivery
reads the latest target and releases its pending slot before calling the renderer. Requests made during
a paint remain eligible on a later turn.

Committed attention reconciles the catalogue and its default target immediately, then requests layout
on the next available turn. Modifier release can use that target before AppKit runs. Closing the
session cancels both requests. Deferred presentation callbacks check the originating session, and
tile-specific work resolves the destination against the view currently bound to it.

`CoalescedWorkTests` exercises overdue windows arriving in a burst, selection during a layout
quiet period, combined work, reentrant requests, and a wake delivered after dismissal.

## BatchCoalescer

An initial request schedules one asynchronous batch without a clock-based delay. Requests before its
start share the batch. Until the read has completed and its result is applied, further requests merge
into one pending set, including requests for new keys. Completing the read schedules that set once.
An empty answer must still call completion. The read must invoke completion exactly once, on main.

WindowServer geometry/state reads and window discovery use separate instances, allowing the two kinds
of work to progress independently while limiting each to one operation in flight. Geometry answers are
applied before scheduling the next batch; sustained geometry notifications cannot invalidate all completed reads.
Order-in/out, destruction, Space-membership, discovery and committed-attention events invalidate only their
windows in the active state-read batch. A removed window is invalidated even when removal happens outside
the reducer (for example, app termination). Invalidated rows cannot update the physical inventory or the
reducer; other rows still apply. The queued follow-up starts with a fresh eligible set, and completion clears
that set so closed windows do not accumulate in the scheduler.
When focus interrupts a state read, retry just the affected in-flight windows once in the next batch.
Focus alone starts no work. Removing a window cancels its pending read too. This preserves the final
fullscreen update when focus arrives as the Space settles, on entry and exit (QA U-06).
Discovery batches the initial window query and follows bounded parent chains for those results.

Tests cover 1,000 requests during a slow read, progress across successive saturated batches, empty
requests and answers, and requests arriving during result application. They execute the production
schedulers with a manually drained queue; no sleeps or real OS responses are needed. Visibility regression
tests run the production reducer with an old query completing after a newer order-in/out. They also cover
per-window invalidation, eligibility of the next batch, and continued progress during geometry bursts.
