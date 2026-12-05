# PermissionFlow — Specs

> **Line coverage:** _pending — run `/coverage-explore` to populate_

## Summary

The first-run permissions window used to show both permissions at once, each as a fully expanded
card with its own button, and it closed itself the moment both were granted. Users had no ordering
cue, and the window's only exit was the red close button — which quit the app without saying so.

`PermissionFlow` is the pure kernel that turns the two `PermissionStatus` values into a sequence:

- `liveStep(accessibility:screenRecording:)` — which step the user is on, or `nil` when the window
  is done and should close.
- `state(of:accessibility:screenRecording:)` — how one step's card renders: `.live` (expanded, with
  justification and illustration), `.done` or `.upcoming` (collapsed to a title row).
- `showsWaiveOption(accessibility:screenRecording:)` — whether the bottom bar offers "Continue
  without thumbnails".
- `isComplete(accessibility:screenRecording:)` — nothing left to resolve.
- `offersGrantAfterSkip(_:accessibility:screenRecording:)` — whether a card offers "Grant permission"
  next to its "Skipped" label.
- `primaryAction(accessibility:screenRecording:)` — whether the bar's main button grants or closes.

## Behavior & edge cases

- **Accessibility is step 1, always.** Nothing about AltTab works without it, so it leads and the
  only alternative offered next to it is `Quit AltTab`.
- **Screen Recording is waivable.** `PermissionStatus.skipped` (the user chose "Continue without
  thumbnails", persisted as `screenRecordingPermissionSkipped`) resolves the step exactly like
  `.granted` does — so `liveStep` moves past it and the window closes. The two differ only in the
  status label the card shows, which is the view's business, not the kernel's.
- **`.skipped` never resolves Accessibility**, because nothing sets it: `AccessibilityPermission`
  only ever reports `.granted` or `.notGranted`. A `.skipped` value there would be treated as "not
  granted" (`accessibility != .granted`), which is the safe reading.
- **A step that is neither live nor granted is `.upcoming`, not `.done`.** On first launch with
  nothing granted, Screen Recording renders as a greyed title row even though its own status is the
  same `.notGranted` it would have while live. The difference is entirely positional.
- **Waiving is offered only while Screen Recording is live.** On step 1 the bar has no waive option
  (there is nothing to waive yet), and once the flow completes there is nothing left to waive.
- **The window outlives launch.** At launch it closes by itself once complete. The user can reopen it
  from "Check permissions…", where everything is already resolved, so the main button reads "Close"
  whenever nothing is live, and "Grant permission" otherwise.
- **A skip can be undone.** A skipped Screen Recording card offers "Grant permission" next to its
  "Skipped" label. Using it clears the skip, so the step turns live again and the bar offers to grant
  or to skip once more. Not offered while Accessibility is missing, since that step comes first.
- **Revocation walks the sequence backwards.** If Accessibility is revoked while the window is on
  step 2, `liveStep` returns `.accessibility` again and Screen Recording collapses back to
  `.upcoming`. The window is re-driven from status, never from a stored cursor, so it cannot get
  stuck on a step the user already resolved.

## Scenarios

- `testFreshLaunchStartsOnAccessibility` — nothing granted → live step is Accessibility.
- `testFreshLaunchCollapsesScreenRecordingAsUpcoming` — nothing granted → Screen Recording is `.upcoming`.
- `testFreshLaunchExpandsAccessibilityAsLive` — nothing granted → Accessibility is `.live`.
- `testAccessibilityGrantedMovesToScreenRecording` — Accessibility granted, Screen Recording not → live step is Screen Recording.
- `testGrantedAccessibilityCollapsesAsDone` — Accessibility granted → its card is `.done`.
- `testBothGrantedHasNoLiveStep` — both granted → `liveStep` is nil.
- `testSkippedScreenRecordingHasNoLiveStep` — Accessibility granted, Screen Recording skipped → `liveStep` is nil.
- `testSkippedScreenRecordingIsDone` — skipped resolves the step's card to `.done`.
- `testRevokedAccessibilityReturnsToStepOne` — Accessibility revoked with Screen Recording granted → live step is Accessibility again.
- `testRevokedAccessibilityCollapsesGrantedScreenRecordingAsDone` — that granted second step stays `.done`, not `.upcoming`.
- `testWaiveOfferedOnlyOnScreenRecordingStep` — the waive option shows on step 2 and nowhere else.
- `testWaiveNotOfferedWhenComplete` — both resolved → no waive option.
- `testCompleteOnlyWhenNoLiveStep` — `isComplete` agrees with `liveStep == nil` across the grid.
- `testSkippedScreenRecordingOffersGrant` — Accessibility granted, Screen Recording skipped → its card offers to grant.
- `testOnlySkippedScreenRecordingOffersGrant` — a granted or pending Screen Recording, or the Accessibility card, never offers it.
- `testSkippedScreenRecordingWaitsForAccessibility` — Accessibility missing → the skipped card offers nothing.
- `testPrimaryActionGrantsUntilCompleteThenCloses` — the main button grants while a step is live and closes once complete.

The completed Screen Recording badge uses the same orange as “Skipped” when waived;
allowed permissions retain green checkmarks.

## Deferred permission window

An automatically queued permissions window rechecks current permissions and startup completion
when its main-thread callback executes. It must not appear after permissions are resolved (including
waived Screen Recording), or after startup has completed. Explicitly opening Check permissions
from the menu remains available after startup.

`PermissionStartup` runs this decision in both the app and the regular unit-test target. Tests
control its main-queue actions and permission-check retries without sleeps or macOS prompts.
The start action sets the startup latch before closing the window and continuing launch.

`PermissionStartupTests` covers:

- Missing mandatory or optional permissions still produce a window.
- A grant or waiver before presentation suppresses the old window and eventually starts.
- Grant → revoke → grant with several queued checks starts exactly once.
- Either permission revoked before queued startup requests a fresh check and leaves a window;
  a later grant closes it and starts once.
- Regrant before a pending retry, and a retry after a different check already completed startup.
- Separate permission updates and undoing a Screen Recording waiver before startup.
- An old presentation cannot reopen the startup window after startup, including after revocation;
  post-startup recovery remains a separate path.
- All 216 sequences of three results from the six supported permission combinations. For each,
  explore every runnable next action: the next result, the oldest main-queue callback, or a
  coalesced permission-check retry. This covers 1,616 complete schedules without timers. Once
  queues settle, startup has occurred at most once; otherwise a required permission window is
  visible. Longer grant/revoke bursts and result changes before a notification have focused tests.

These tests enumerate logical callback orderings, not simultaneous memory reads/writes, actual
macOS notification delivery, or every possible length of event sequence. The live permissions
journey covers the app wiring, manual reopening, post-startup revocation, and onboarding.

## Guided permissions on macOS 27.3 and later

On the optional Screen Recording step, the guide says “Click” followed by a native switch in the off position. Its accent outline follows the switch track. The pointer follows the switch in AltTab’s row as the Settings window or list moves. The guide hides when the switch is outside the visible list. A matching entry under System Audio Recording Only cannot anchor this guide. After AltTab receives its grant, the guide can outlive the permissions window to point to Later on the centered relaunch alert. The illustrated secondary button has no action. Clicking the system button dismisses both the alert and its hint. Skipping recording or granting it without this alert finishes without a Later hint.

The control card uses the name of the System & App Protection Override pane. The grant button opens that pane directly. AltTab explains that switching windows across applications requires access to all apps. The Choose Apps sheet explains that AltTab needs access across apps and points to Done. A silent Accessibility check targeting all applications resolves the control step. If only the untargeted check succeeds, the guide shows the minus instruction for partial access, including an app set to Ask First. The plus instruction is the default for both an empty list and a retained “No apps” entry. A retained “No apps” entry can leave AltTab greyed out in the picker. This is an accepted limitation: the silent checks also report no access for an absent entry. The guide does not know the number or identity of the selected apps. Previously granted control still satisfies startup. Screen Recording remains optional. Earlier macOS versions retain their existing onboarding.

After a grant request, a nonactivating panel with the AltTab rabbit accompanies System Settings. It describes the add button below the list, the application picker when used, the scope choice, and reviewing and acknowledging each item. A previously limited entry may have to be removed before macOS allows it to be added again. When macOS presents authentication, the guide yields. After a successful control grant the permissions window returns for Screen Recording, if still needed. Closing a hint dismisses only that page for this run of AltTab. It stays closed when revisited or when Grant is pressed again. Other pages can still show their hints.

The guide uses one instruction at a time. AltTab checks its own permission entry. The add instruction shows a compact plus and the AltTab icon with its menu label. The add guide sits to the left of the estimated empty-list plus and points right. The removal guide uses the adjacent minus position. Both anchors use fixed offsets from the top and leading edge of Settings, mirrored in right-to-left layouts. They follow the window as it moves. Additional rows and scrolling can move the actual controls away from these estimates. If the guide cannot fit on the left, it tries the right, above and below.

AppKit draws the popover and its pointer together. The guide uses the system window background in light and dark appearances so the wallpaper cannot obscure the instruction. Inline action samples use AppKit buttons. Add (after selecting AltTab) and Done use the system accent. Override uses a secondary button. OK and Allow use destructive buttons. The recording switch is shown off. The rabbit and the end of the instruction have matching 18-point outer margins. Native text layout wraps the sentence and reserves space for the illustrated control and the close button. The close button appears inside the top-trailing corner on hover. The guide stays still. A contour in the current macOS accent color fades around each inline control in reading order, repeating on the same control for a single action. With Reduce Motion, each control has a steady contour. The add step shows Click and Then choose on separate lines, with an icon and the full app name in a capsule. The review stays still while its illustration moves.

The grey override choice has a pointer centered on the localized button. The review guide tries the trailing and leading sides of the confirmation sheet, then the space below and above it. Separate instructions have a shared leading margin and six points of paragraph spacing. The inline Allow and OK samples both use red text on the same neutral background. Each of the 21 AltTab languages shows two separate instructions above the illustration, one for acknowledging each section and one for the final authorization. Inline controls occupy distinct format arguments even when one button name occurs inside the other. The instruction text, mascot and close button follow the AltTab language. The illustrated buttons use the same titles and layout direction as System Settings, including when its language differs from AltTab’s. A miniature window has red, yellow and green traffic lights. Its width adapts to the available space and leaves room to the right of the leading Allow button. A cursor clicks three native OK buttons in the trailing column, which turn into Undo. Each reserves enough width for both labels. The Allow button at the bottom leading edge turns red once all three are acknowledged. The example clicks Allow and repeats. Only the guide’s close button accepts input. Illustrated controls have no keyboard shortcut, focus or accessibility action, including when Reduce Motion leaves the illustration still. Hiding or dismissing the guide stops its animation. Before consent Settings does not expose the real Allow button’s enabled state, so the review keeps one instruction through both actions.

A single Grant request discovers Settings even on a cold launch. The guide follows the window in logical points across moves and display changes. Hiding or minimizing Settings hides it until the same window returns. A sidebar selection, back or forward navigation by mouse, or opening the menu bar dismisses the list guide. A change away from a recognized pane title also dismisses it when macOS supplies window titles. After the window closes or Settings quits, opening General from the Dock does not resume the old instruction. Grant starts a new request. Ending the grant request releases its subscriptions.
