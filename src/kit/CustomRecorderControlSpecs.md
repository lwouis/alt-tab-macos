# CustomRecorderControl (shortcut acceptance) — Specs

> **Line coverage:** `CustomRecorderControlTestable.swift` 78% · _refreshed 2026-05-27 by `/coverage-explore`_

## Summary

When the user records a shortcut in Settings, `CustomRecorderControlTestable.isShortcutAcceptable`
decides whether the recorded combination is allowed. It rejects unusable or conflicting combinations
before they're persisted, so the user can't bind something that won't work or that collides with an
existing AltTab shortcut or a macOS-reserved one.

## Behavior & edge cases

- A normal key+modifier combo is **accepted**.
- A hold accepts modifiers only. A recording that includes a regular key is rejected.
- The recorder lists each newly conflicting action once, including triggers under different
  holds. Cancelling leaves every assignment intact. Confirming clears all listed conflicts
  before saving the new shortcut. Unrelated triggers keep working after restart (#5924, QA G-34).
- A press (`nextWindowShortcut`) candidate is checked against the local shortcuts (arrow keys, vim
  keys, statics like Space) combined with its **own** hold — not just the other shortcuts' holds.
  A press edit replaces only the press, so the same-index hold's combinations stay in the "old"
  set; only a hold candidate excludes the hold it replaces.
- A hold edit also compares the trigger with local actions under that same new hold. With Tab
  for next and Shift-Tab for previous, changing Option to Control-Shift makes both directions
  use Control-Shift-Tab. Offer to clear previous, preserving the trigger being edited.
- If changing the hold makes two local actions identical, name both and leave the shortcuts
  unchanged. Neither action was chosen for replacement (QA G-35).
- Two local actions must collide under the same hold to count as a conflict. With Control
  and Command as separate holds, Command-M and Control-M can coexist. Control-Command-M
  runs just one of them depending on which shortcut opened the switcher.
- If an edit conflicts with another shortcut and with Force Quit, show both reasons and
  allow only cancellation (QA G-36). The same applies to multiple reserved actions.
- Only a collision the edit **introduces** is reported. A saved configuration can already
  double-assign a chord. Recomputing that same pair must not require unassigning an action
  (#5455), even when the pair moves together to a different hold. "Already collided" is decided
  with the same `chordsCollide` rule used to report, so it covers the modifiers-only superset case too.
- A combo **reserved by macOS** is rejected.
- Regression (#5585): a Cmd-based hold shortcut is **no longer blocked** by the macOS 26 Game Overlay
  reservation — that specific over-broad rejection was removed.
- The `candidateId` handed in must be a **well-formed bound preference key** (`isWellFormedCandidateId`):
  a `holdShortcut`/`nextWindowShortcut` id has to resolve to an in-range shortcut index. The recycled
  `ShortcutEditor` regression fed a frozen placeholder (`"nextWindowShortcut0"`, index -1) that matched
  nothing and silently returned `.accepted`, so the conflict dialog stopped appearing. A `#if DEBUG`
  assert now trips loudly if a malformed id ever reaches the check.

## Test scenarios

Mirrors `CustomRecorderControlTests.swift` 1:1.

### isShortcutAcceptable
- **testEditingEitherSideOfATriggerConflictGivesTheSameAnswer** — check the opening key and local action separately under Option for Tab, arrows, Vim and Space. Only modifiers outside the hold distinguish the actions.
- **testHoldEditsCompareEveryPairOfLocalModifierSets** — two M commands become indistinguishable when the new hold supplies all their differing modifiers. Check all 3,840 combinations including already shared bindings. QA G-38 checks that a real conflict can be cleared without discarding compatible commands, including after relaunch.
- **testIsShortcutAcceptable_accepted** — a valid key+modifier combo is accepted.
- **testIsShortcutAcceptable_modifiersOnlyButContainsKeycode** — modifiers-only flags but with a real keycode → accepted.
- **testIsShortcutAcceptable_conflictWithExistingShortcut** — collides with an existing shortcut → rejected.
- **testChangingHoldCanMakeNextAndPreviousUseTheSameChord** — report the local action once, alongside any conflicting trigger, and accept after clearing both.
- **testHoldConflictNamesBothActionsAndLeavesExistingPairAlone** — adding Shift can merge M and Shift-M. A different hold without Shift remains valid.
- **testHoldEditOffersToClearOnlyConflictsInTheSameSession** — changing Option to Control warns about Previous alone and leaves both pairs of M and F bindings intact.
- **testLocalConflictsAgreeWithRuntimeMatchingAcrossHolds** — compare all 256 pairs of modifier sets on M against the keyboard matcher under Control and Command holds.
- **testMixedConflictListsForceQuitAndReverseTogether** — show both conflicts, then allow the ordinary reassignment once the reserved shortcut is gone.
- **testHoldEditCannotDiscardTwoReservedActions** — name both actions using reserved Escape shortcuts.
- **testChangingHoldPreservesAnExistingConflictUnderThatHold** — moving an already shared Escape chord to another hold introduces no new collision.
- **testIsShortcutAcceptable_holdChangeStripsOldHoldFromCombinedNextWindow** — changing a shortcut's hold (e.g. ⌘→⌥) so its chord now duplicates another shortcut is detected; the same-index nextWindow is stored COMBINED with the old hold, so the old hold is stripped before applying the new one (else ⌥⌘+Tab is compared instead of ⌥+Tab and the conflict is missed).
- **testIsShortcutAcceptable_pressConflictsWithLocalShortcutsUnderItsOwnHold** — recording a press that collides with a local shortcut (arrow keys, statics like Space) under the SAME shortcut's hold is rejected. Regression: the old-combos exclusion dropped the candidate's own hold, so the collision was only caught when another shortcut happened to share the same hold modifiers — the default double-⌥ holds masked the bug (⌥+→ flagged by luck), while ⌃+→ recorded with no conflict dialog after the arrow-keys toggle had unassigned it.
- **testIsShortcutAcceptable_preExistingCollisionDoesNotBlockAnUnrelatedEdit** — regression #5455: a chord the configuration already double-assigns (Cancel = ⎋ under S1's ⌘ hold, which is also S1's own ⌘⎋ trigger) must not reject an unrelated edit that merely recomputes it (giving S2 a ⌘ hold to reach ⌘\`). A collision the edit does introduce is still reported.
- **testIsShortcutAcceptable_preExistingModifiersOnlyCollisionDoesNotBlockAnUnrelatedEdit** — same, for the modifiers-only superset branch: S1 = ⌥+⇧ and S2 = ⌘⌥+⇧ already satisfy each other, so widening S2's hold is accepted, while making an uninvolved S3's press a superset of S1's is still rejected.
- **testIsShortcutAcceptable_modifiersOnlyCollidesWhenTheCandidateChordIsTheSubset** — `chordsCollide`'s modifiers-only branch must catch containment in both directions; the 2 tests above only make the candidate's chord the superset, so this one narrows a hold instead (S1 = ⌘⌥+⇧, S2 = ⌃+⇧ → ⌘+⇧, which S1 already satisfies).
- **testIsShortcutAcceptable_reservedByMacos** — a macOS-reserved combo → rejected.
- **testIsShortcutAcceptable_cmdHoldShortcutNoLongerBlockedByGameOverlay** — regression #5585: a Cmd hold shortcut is accepted (Game Overlay no longer blocks it).

### isWellFormedCandidateId
Guards the recycled-`ShortcutEditor` regression where a stale recorder id (id/identifier drift) reached the conflict check and silently suppressed the dialog.
- **testIsWellFormedCandidateId** — hold/next ids must resolve to an in-range index; the `"…Shortcut0"` placeholders (index -1) and out-of-range ids are rejected; static/arrow/vim ids are always well-formed.

### Not tested: `Shortcut.keyEquivalent` (in `CustomRecorderControlTestable.swift`)
This getter is used in production by `ControlsTab.shortcutSummary` (to render the Settings sidebar row summary) — not "for testing only" as the older comment in the source incorrectly claimed (now fixed). It's effectively untestable from the `unit-tests` target: it calls ShortcutRecorder's `readableStringRepresentation(isASCII:)`, which throws `NSInternalInconsistencyException: Unable to find bundle with resources` when the framework's bundle isn't loaded (the case for unit tests). Testing it would need either bundle-loading test setup or extracting the formatting logic away from `readableStringRepresentation`. Left alone for now; recorded here so the 0% line coverage on this getter isn't mistaken for a forgotten gap.
