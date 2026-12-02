# TileGridLayout — Specs

## Summary

The switcher draws its windows as a grid of tiles inside a scroll view. Every tile is the same height and
has its own width (a thumbnail's aspect ratio in **thumbnails** style, the icon plus the title in **titles**,
the icon alone in **appIcons**), and they are placed along the writing direction until the next one would
cross the panel's maximum width, at which point a new row starts.

`TileGridLayout` is that placement as arithmetic, extracted from `TilesView`. `TilesView` keeps the AppKit
half — binding window content, assigning frames, sizing the panel and the document view — and this
owns the decisions: where each tile goes, which row it lands on, the two totals the panel is sized from, how
much each row moves to be centered, and which appearance size the **auto** setting settles on.

The point of the split is that the grid can now be pinned at any width, any tile size, either writing
direction and any number of tiles, without a screen. Before it, every layout question had to be answered by
looking at a running switcher, which is why #6010 (a multi-line window title inflating the label height and
so every tile's height) shipped in every version from 10 onwards.

With a display delay, a subsequent summon can prepare thumbnail sizes, row breaks and tile positions
while Option is held. An unchanged grid can reuse its last plan. Preparation uses numeric dimensions
and has no access to the panel or keyboard. At the deadline the current window filter, order, thumbnail
dimensions and viewport govern the first frame. If the prediction is late or its inputs differ, the
layout is computed immediately. A release during preparation keeps the usual dismissal and focus behavior.

### Coordinates

The document view is flipped, so **y grows downward**. A tile's frame always starts at its physical left
edge. Placement advances from the left in LTR. In RTL the same rows are mirrored so their first tile
starts at the right.

## Behavior & edge cases

- **A tile wraps when its far edge would pass `widthMax`**, measured with the padding that follows it. Both
  the projection and the row's y are floored, matching what shipped: a half-pixel of accumulated rounding
  must not push a row that fits onto the next one.
- **`maxY` always counts at least one row**, even with no tiles at all, because the panel reserves a row's
  height before it knows what is in it.
- **The document width includes the widest tile and its surrounding padding on every row.** A wider tile
  can open a later row after a narrow tile. A first oversized tile occupies row zero, with its full width
  in the document. An empty list alone has an empty row and zero content width.
- **Wrapping uses the same advance in both writing directions.** Mirror the completed positions against
  the layout width, or the document width for an oversized tile, so fractional widths wrap identically.
- **Each layout supplies the current physical column and row length to every icon label.** A change of
  width can turn the rightmost tile into the leftmost while all window indices stay the same. A long label
  grows inward from a row edge in either writing direction.
- **A row is centered only when it is narrower than the space it is given.** A full row's offset is zero,
  never negative, so no row is ever pulled backwards off the edge. Half-pixels round away from zero
  (`(22.5).rounded() == 23`), the same as the shipped code.
- **The viewport width sets the center of each row.** When search widens a short grid, its tiles stay
  centered under the search field.
- **RTL origins are translated from the maximum layout width into the final viewport before centering.**
  A short row must remain fully visible when the panel shrinks. The document is at least as wide as the
  viewport, including the search field's minimum width, so centered tiles stay inside its bounds.
  `testShortRtlRowRemainsInsideTheShrunkenViewport` and
  `testRtlSearchMinimumWidthKeepsTheShortRowCenteredAndVisible` pin both cases.
- **The auto size takes the first that fits, and the last one regardless.** `firstSizeThatFits` walks
  large → medium → small and stops at the first whose grid is no taller than the space available; if none
  fit, the smallest is used anyway. The measurement is a closure because the production caller has to apply
  the size to `Appearance` before it can measure it — which means the appearance is left on the size that is
  returned, and the closure is called once per candidate up to and including that one. Candidate layouts
  measure the displayed windows using the same widths as the final tiles, including placeholder geometry.
  Only the chosen size populates the tile views and prepares their drawing resources.

---

## Test scenarios

Coverage spans the grid, tile presentation and the actual AppKit panel.

### A. One row
- **testTilesAdvanceByTheirOwnWidthPlusPadding** — three tiles that fit sit on one row, each one width and
  one padding after the last; `rows` is a single row and `maxY` is one row tall.
- **testEmptyGridStillReservesOneRow** — no tiles → no origins, one empty row, `maxX` 0, `maxY` one row tall.
- **testSingleTileFillsTheGridExactly** — a tile whose far edge lands exactly on `widthMax` does not wrap.

### B. Wrapping
- **testATileThatWouldCrossTheEdgeStartsANewRow** — the third of three 40pt tiles in a 100pt grid drops to
  row 1 at the starting x, and `maxY` grows by one row.
- **testEachRowIsOneTileHeightPlusPaddingBelowTheLast** — four rows of one tile each are evenly spaced.
- **testSingleTileWiderThanTheGrid** — one 200pt tile in a 100pt viewport occupies row zero and makes a 210pt document including padding.

### C. Right to left
- **testRtlPlacesTilesFromTheRightEdge** — the same three tiles mirrored: origins measured from `widthMax`,
  same rows, same `maxX` and `maxY` as the LTR case.
- **testRtlWrapsWhenTheLeadingEdgeWouldPassZero** — the wrap test is the left edge, not the right.

### D. Tile size (the shape of #6010)
- **testATallerTileMovesEveryRowDownByTheDifference** — the grid is a pure function of `tileHeight`: adding
  38pt to it (the two extra line heights a three-line title added to `labelHeight`) moves row 1 down by
  exactly 38 and grows `maxY` by 76. This is how one window's title moved every other window's thumbnail.
- **testANarrowerGridWrapsSooner** — the same tiles at three widths produce 1, 2 and 3 rows.
- **testWiderTilesFitFewerPerRow** — the same grid width with wider tiles.

### E. Centering
- **testAFullRowIsNotMoved** — a row that already spans the width gets a zero offset.
- **testAShortRowIsCentered** — a half-empty last row is offset by half the slack, rounded away from zero.
- **testAnEmptyRowGetsNoOffset** — the empty input has a zero centering offset.
- **testARowWiderThanTheSpaceIsNotPulledBack** — the offset is clamped at zero, never negative.

### F. The auto size
- **testAutoTakesTheFirstSizeThatFits** — large is measured first and kept when its grid fits.
- **testAutoFallsThroughToTheNextSize** — large does not fit, medium does; both are measured, small is not.
- **testAutoKeepsTheSmallestWhenNothingFits** — every candidate is measured and the last one is returned.
- **testAutoMeasuresEachCandidateExactlyOnce** — the measurement has side effects in production
  (`Appearance.applySize`), so the call order and count are part of the contract.

### G. Reflow and the surrounding panel

- `TileGridLayoutTests` checks a live sequence of three widths with the same six slots, inward-facing
  long labels in both directions, a short singleton label, and a later row wider than the first.
  A deterministic matrix varies tile count, fractional widths, oversized tiles and viewport width.
- `PanelGeometryTests` observes actual AppKit setters on plain and titled panels, including when their
  content views have already been resized, after external movement, on offset screens and while search
  keeps its top center fixed.
- `AppearanceTests` covers the tile size bounds in landscape and portrait and fallback geometry when a
  thumbnail, window size or capture permission is missing. `TilePoolTests` covers the pool at launch and
  growth. `CoalescedWorkTests` covers published grid navigation and wrap. AltTab QA U-23 selects a tile
  whose row edge changed after a size switch and checks its displayed label frame. WL-25 compares drawn
  frames after multiline title changes, and DB-06 checks the icon style when switching shortcut slots.
