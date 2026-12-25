# UserHiddenWindows — Specs

## Summary

Right-clicking a tile removes that one window from the switcher, without touching the window itself. The
Exceptions tab answers "never show this app"; this answers "not this window, for now", e.g. a window that a
script or an agent is driving on another Space, while other windows of the same app stay useful.

## Behavior & edge cases

- **Trigger**: a right-click pressed and released on the same tile. Pressing on one tile and releasing on
  another, or releasing once the switcher is dismissed, does nothing. The right-click is swallowed, as the middle-click that closes a window is.
- **Scope**: the window is hidden for every shortcut, until the user brings it back, closes it, or quits AltTab.
  Focusing the window doesn't bring it back: whatever drives it would otherwise undo the user's choice.
- **Bringing windows back**: right-clicking inside the switcher, around the tiles, brings them all back. The
  menubar menu does it too, with an item shown only while an open window is hidden this way.
- **Tabs**: when tabs share one tile, the whole window is hidden for every shortcut, including tabs opened later.
  When tabs are shown as separate windows, only the clicked tab is hidden, and only where tabs are separate.
- **One window per app**: the app's next window takes the hidden one's place, so the app stays reachable.
- **Selection**: hiding the selected tile selects its neighbor, as closing it does.
- **Apps with no open window**: their tile can be hidden too. A window the app opens later is listed.

## Test scenarios

Mirrors `UserHiddenWindowsTests.swift` 1:1.

- **testNothingIsHiddenByDefault** — empty set → visible.
- **testHidesOnlyTheClickedWindow** — another window stays visible.
- **testHidesOnlyTheClickedWindowlessApp** — another app's "no open window" tile stays visible.
- **testHidingAWindowlessAppDoesNotHideAWindow** — a window whose id equals the pid stays visible.
- **testSwitchingTabsKeepsTheWindowHidden** — a sibling known at the click is hidden.
- **testClosingTheClickedTabKeepsTheWindowHidden** — the remaining tabs stay hidden.
- **testTabOpenedAfterHidingIsHidden** — a new tab is hidden through its group; alone, it's visible.
- **testHidingOneTabKeepsItsWindowListed** — with separate tabs, only the clicked one is hidden.
- **testHidingAWindowWithoutTabsAppliesWhateverTheTabSetting** — an untabbed window is hidden everywhere.
- **testTabOpenedAfterHidingIsHiddenWithSeparateTabs** — the whole window stays hidden in both tab settings.
- **testShowAllBringsEveryWindowBack** — nothing stays hidden.
