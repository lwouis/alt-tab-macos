# WindowControlsLayout — Specs

## Summary

`WindowControlsLayout` computes the visibility and origin of the four hover window-control buttons
(`[quit, close, miniaturize, fullscreen]`) over a thumbnail tile. `TileOverView.showWindowControls(for:)`
applies those placements directly to its reused `TrafficLightButton` instances without forcing redraws on
unchanged surfaces.

## Behavior & edge cases

- **No reserved slots for hidden controls.** When a control is unavailable for the hovered window (for
  example, Quit on Finder when Finder's Quit menu item is disabled, or Close on a non-closable window),
  it is hidden with a `nil` origin and consumes no horizontal slot. Remaining visible buttons pack
  contiguously starting from `(thumbnailOrigin.x + 3, thumbnailOrigin.y + 2)`.
- **Row wrapping on narrow thumbnails.** After placing a visible button, `xOffset` advances by
  `buttonSize + spacing`. If the next button's right edge (`xOffset + buttonSize`) would exceed
  `thumbnailWidth`, `xOffset` resets to `leadingInset` (`3`) and `yOffset` advances by
  `buttonSize + spacing`. Because hidden buttons do not advance `xOffset`, a narrow thumbnail that fits
  three buttons keeps Finder's Close/Minimize/Fullscreen controls on a single row instead of wrapping.
- **Exact boundary fit.** A button whose right edge equals `thumbnailWidth` stays on the current row;
  overflowing by any positive amount wraps the next visible button to the row below.
- **No visible controls.** When all capabilities are `false`, every placement is hidden with `origin == nil`.

## Test scenarios

Mirrors `WindowControlsLayoutTests.swift` 1:1.

- **testAllButtonsVisibleLayOutFromLeadingEdge** — all four buttons visible on a wide thumbnail occupy four contiguous slots from `(x + 3, y + 2)`.
- **testHiddenQuitPacksRemainingButtonsToLeadingEdge** — Finder-like window (`canBeQuit: false`) hides Quit and starts Close at `(x + 3, y + 2)` with no leading gap.
- **testHiddenClosePacksMiddleGap** — non-closable window (`canBeClosed: false`) packs Minimize and Fullscreen directly after Quit with no middle gap.
- **testHiddenMinDeminAndFullscreenKeepsQuitAndClosePacked** — non-minimizable/fullscreenable window shows only Quit and Close in the first two slots.
- **testAllButtonsHiddenProducesAllHiddenPlacements** — all capabilities `false` produces four hidden placements with `nil` origins.
- **testNarrowThumbnailWrapsAllFourButtonsToSecondRow** — width `70` fits three buttons on row 0 and wraps Fullscreen to row 1 at `(x + 3, y + 26)`.
- **testHiddenQuitAvoidsUnnecessaryWrapOnNarrowThumbnail** — at the same width `70`, hiding Quit lets Close, Minimize, and Fullscreen stay on row 0 without wrapping.
- **testVeryNarrowThumbnailStacksVisibleButtonsVertically** — width narrower than two buttons stacks visible controls vertically at `x + 3`.
- **testExactFitAtRightEdgeDoesNotWrap** — exact right-edge match (`91`) keeps all four buttons on row 0, while `90` wraps the fourth button to row 1.
