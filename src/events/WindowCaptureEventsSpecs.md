# WindowCaptureEvents — Specs

## Summary

One-shot window screenshots for thumbnails and Preview. macOS 26+ captures through ScreenCaptureKit
(`WindowCaptureScreenshots`); older versions capture through the private `CGSHWCaptureWindowList`
(`WindowCaptureScreenshotsPrivateApi`), because SCK is unreliable there (macOS 14 crashes inside Apple's
code, macOS 15 leaks).

## SCK API selection (macOS 26+)

Two public one-shot APIs exist, each broken differently:

- `captureSampleBuffer` returns a zero-copy IOSurface, but Apple implements each call by creating and
  destroying a capture stream. On some machines that churn leaks WindowServer memory until macOS
  force-logs-out the session (#5786). Each call also emits WindowServer `Creating sharing context` events
  and `Screenshots via streams are inefficient` warnings.
- `captureScreenshot` (new in macOS 26) creates no per-call stream (zero of the above events), but:
  - it fails with `SCStreamError -3811` for a fullscreen window whose Space is not frontmost (it succeeds
    when that Space is frontmost, and for minimized, other-Space, partially-offscreen, and tabbed windows);
  - it returns a copied `CGImage` instead of an IOSurface, which measurably slows full-resolution captures
    of large windows (relevant to Preview; at thumbnail sizes it is slightly *faster* than
    `captureSampleBuffer`).

Routing: `captureScreenshot` for every non-fullscreen window, including full-resolution Preview frames.
Fullscreen windows use `captureSampleBuffer` because the screenshot API fails when their Space is inactive.

## Work bounds

- Only one `SCShareableContent` refresh is in flight until it answers or its watchdog fires. Requests
  arriving while it runs are deduplicated by `(wid, resolution)` and wait in the pending set instead of
  starting another expensive full-window enumeration. A request missing from a snapshot started before it
  arrived remains queued for the next discovery. A request already present at discovery start is drained
  even if absent, so nonexistent windows cannot trigger an endless retry. A late request present in the
  returned snapshot captures at once. The cache and request generations are published under the discovery
  lock before another read can start. Failed discovery uses the same generation rule, with no available
  windows.
- The watchdog is generous (30s) because a busy CPU can make a legitimate discovery take many seconds.
  On the first timeout, the generation stops owning its requests but they stay pending for a late snapshot;
  one retry starts immediately. If that retry also times out, its covered requests are dropped, bounding a
  lost callback to two attempts instead of a retry loop. A late successful callback still publishes its
  cache and drains the pending requests it contains, but cannot finish or replace a newer generation. A
  second late callback cannot overwrite the cache with an older generation. Successful callbacks cancel
  their watchdog.
- While the switcher is closed, discovery asks only for on-screen windows and merges them into the cache.
  Enumerating every offscreen window (some systems can have tens of thousands) on each background focus is
  what saturates `replayd` and stalls system screenshots. If the switcher is open, discovery fetches the
  full window list so minimized and other-Space thumbnails are available; a full snapshot replaces the
  cache, while on-screen snapshots keep previously learned offscreen entries.
- The pending discovery set and the asynchronous capture wait list each cap at 256 entries. A prioritized
  request can evict a non-prioritized pending discovery; excess work is logged and dropped, relying on the
  next ordinary refresh rather than allowing an exotic desktop to grow queues without limit.
- The capture gate permits at most 2 requests in flight. The OS serves screenshot requests one at a time, so
  on macOS 27 a summon over 43 windows finished in the same 1.7s with any cap from 2 to 16 (2.1s with 1),
  while a higher cap only made each capture wait longer inside the OS. A thumbnail-only request is checked
  again when it reaches that gate, so work queued for a switcher session that has since ended does not
  reach the OS.

## Edge cases

- **Lost discovery callback**: unit tests cover expiry while requests stay pending, a late snapshot draining
  requests without finishing the active generation, late-watchdog rejection, and progress of requests
  arriving during a lost call. Live QA `CP-03` drops one real discovery callback through a debug-only hook,
  then checks that a new window gets its capture on a later summon without restarting AltTab.

- **Stale fullscreen state**: `isFullscreen` is snapshotted on the main thread when the burst is built, so
  a window mid-transition can be routed to `captureScreenshot` and fail with -3811. Deliberately no
  fallback/retry: the thumbnail keeps its previous contents and the next refresh re-routes. A fallback
  would silently reintroduce stream churn and hide new failure modes.
- **Thumbnail and Preview requests stay distinct**: pending discovery and throttling keys include the
  resolution, so a thumbnail request cannot coalesce away a full-resolution Preview request for the same
  window.
- **First preview (CP-06, CP-08)**: the selected window appears once both keyboard focus and an image
  are available, even if the image fits the reserved space and no further layout occurs. A neighboring
  capture cannot open the preview. Only this session can supply the full-resolution image, and a
  thumbnail arriving afterwards cannot replace it.
- **Privacy attribution cost is API-independent**: both APIs flip replayd's screen-capture attribution
  (~4 `updateScreenCaptureDidStart` events per capture) and cost systemstatusd the same CPU (measured
  within 2%). Switching APIs fixes the WindowServer leak, not the per-capture attribution overhead.

## Measurements (2026-07-11, macOS 26.5.1, M-series, 29-window payload, 10 switcher cycles per run)

| per run (~355 captures) | captureSampleBuffer | captureScreenshot |
|---|---|---|
| WindowServer sharing contexts / warnings | ~355 / ~355 | 0 / 0 |
| capture latency mean (thumbnail sizes) | 706 ms | 644 ms |
| capture latency mean (full-res, ≤5.2 MP) | 709 ms | 664 ms |
| replayd CPU | 2.0 s | 1.8 s |
| systemstatusd CPU | 4.8 s | 4.7 s |
| failures | 0 | only fullscreen-on-inactive-Space, always -3811 |

## Discovery regression tests

`CaptureDiscoveryTests.swift` exercises the production pending buffer without ScreenCaptureKit:

- A late window absent from the old snapshot gets a newer discovery.
- A window still absent from its own discovery stops retrying.
- Late requests already covered by the returned content capture without another discovery.
- Repeated requests for a covered missing window merge without extending its retry.
- Arrivals during the follow-up belong to the next generation.
- The 256-entry production cap applies across generations, preserving priority and separate resolutions.
