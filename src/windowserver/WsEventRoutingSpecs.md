# WsEventRouting — Specs

## Summary

`WsEventRouting` is the pure decision layer for incoming WindowServer notifications: it decodes a raw
notification id into a known `Notification`, maps each to the model `Action` it implies, and exposes one
fact the dispatcher needs (whether the payload carries a Space id). It
holds no state and does no IPC — `WindowServerEvents` turns these decisions into model mutations. Same
pure-decision-kernel pattern as `SelectionResolver`; it superseded the AX event-routing layer that mapped
AX notifications to these same actions before WindowServer became the source of window state.

## Foreground confirmation

The workspace activation notification can follow the shortcut even though a foreground read
already names the new app. G-16 must exclude that app and pick the first remaining window at
the first render. A focus event for another process starts one off-main workspace read. If that read
still names the previous app or returns nothing, the next workspace change can confirm the candidate.
The same confirmation can arrive before the read completes. Only the latest window qualifies, while
it still belongs to that app. A competing activation supersedes the request.
An 808 on its own never proves that an app or a window took keyboard focus.

When a shortcut shows only the active app or only other apps, the first frame uses the
confirmed owner (G-13, G-16). If confirmation is still pending when the frame is due,
resume on activation or at 60 ms from the focus event, whichever comes first. The deadline
overlaps the configured display delay. Never hold ordinary shortcuts, cycling or dismissal.
Dismissal and shortcut changes cancel the pending presentation.

- **testOnlyRecentUnconfirmedActivationCanDelayAFilteredFrame** — only these filters wait,
  including after a stale read, until the original deadline, confirmation or cancellation.
- **testFocusNotificationNeedsIndependentForegroundConfirmation** — coalesce the same candidate,
  require a matching workspace answer and consume it once.
- **testEarlierForegroundReadCannotOvertakeANewerFocusOrActivation** — a later candidate, a return
  to the current process or an activation invalidates an outstanding answer, even for the same PID.
- **testWorkspaceChangeCanConfirmFocusAfterAnEarlyReadOfThePreviousApp** — a late confirmation
  works once, and a different foreground owner supersedes it.
- **testWorkspaceChangeAndReadCanOnlyConfirmTheLatestWindowOnce** — both orders of confirmation,
  a different window of the same app, and cancellation.

## Reverse-engineered id map (the evidence)

Established live on macOS 26 by registering `SLSRegisterConnectionNotifyProc` across a wide id range and
driving each change: 806 moved, 807 resized, 811 created, 804 destroyed, 815/816 ordered-in/out, **808 the
focused/front window changed (confirmed cross-app and intra-app)**, 1325/1326 added/removed-from-Space,
1329 current-Space, 1401 active-Space. Notes that shape the actions:
- **Minimize is not its own event** — minimizing emits 816 (ordered-out), same as hiding; the action is
  `refreshVisibility`, after which `WsWindowState` reads the minimized bit.
- **Space notifications (1325/1326) carry `(spaceId, wid)` in the payload** — membership is free, no query.
- **Created (811) ⇒ `acquireAndDiscriminate`** — the wid may be untracked; we must obtain its AX element
  and run `WindowAdmissionResolver` before showing it.

## Test scenarios

Mirrors `WsEventRoutingTests.swift` 1:1.

### A. Notification decoding
- **testKnownIdsDecode** — each confirmed id decodes to its `Notification` case.
- **testUnknownIdsAreNil** — heartbeat/other ids (1502, 1503, 1322, 0, 999) decode to nil.

### B. Action mapping
- **testActionForEachNotification** — created→acquireAndDiscriminate, destroyed→remove, moved/resized→updateGeometry, focused→noteFocusEvent, orderedIn/orderedOut→refreshVisibility, added/removed-Space→updateSpaceMembership, current/active-Space→spaceTransition.

### C. Ingress coalescing
- **testGeometryBurstKeepsOnlyTheLatestEventPerWindow** — repeated move/resize reports for one wid collapse to
  the latest report, while another wid keeps its own slot.
- **testSemanticEdgePreventsGeometryFromCrossingIt** — focus, order, lifecycle and Space events split the
  coalescing segment, preserving the exact sequence on both sides.
- **testDrainResetsTheCoalescingSegment** — a drained batch cannot absorb a later event.
- **testMoveAfterResizeRetainsResizeEvidenceAndLatestPayload** — a coalesced batch retains the resize
  classification with the last payload/time, so a following move cannot hide the discovery bypass.
