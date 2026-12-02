import XCTest

/// Pins the switcher's grid arithmetic: where each tile goes, when a row wraps, the two totals the panel is
/// sized from, how a short row is centered, and which appearance size **auto** settles on. Pure numbers in,
/// numbers out — no AppKit, no screen, no `Appearance`.
///
/// Groups: A one row · B wrapping · C right-to-left · D tile size (the shape of #6010) · E centering ·
/// F the auto size.
final class TileGridLayoutTests: XCTestCase {
    private let padding = CGFloat(5)
    private let tileHeight = CGFloat(100)

    func testPredictionUsesLiveGeometryAndOrder() {
        let photo = TileGridLayout.Source(size: CGSize(width: 3840, height: 2160), isIcon: false)
        let small = TileGridLayout.Source(size: CGSize(width: 30, height: 20), isIcon: false)
        let icon = TileGridLayout.Source(size: small.size, isIcon: true)
        let metrics = TileGridLayout.Metrics(thumbnailLimit: CGSize(width: 160, height: 90), minTileWidth: 40,
            fixedContentWidth: nil, horizontalInsets: 8, tileHeight: 116, widthMax: 210, padding: 1, isLeftToRight: true)
        let plan = TileGridLayout.Plan([photo, small], metrics)
        XCTAssertEqual(plan.thumbnailSizes, [CGSize(width: 160, height: 90), small.size!])
        XCTAssertEqual(plan.widths, [168, 40])
        XCTAssertEqual(plan.layout.rows, [[0], [1]])
        XCTAssertTrue(plan.matches([photo, small], metrics))
        XCTAssertFalse(plan.matches([small, photo], metrics))
        XCTAssertFalse(plan.matches([photo], metrics))
        XCTAssertFalse(plan.matches([photo, icon], metrics))
        let titles = TileGridLayout.Metrics(thumbnailLimit: metrics.thumbnailLimit, minTileWidth: 40,
            fixedContentWidth: 90, horizontalInsets: 8, tileHeight: 40, widthMax: 210, padding: 1, isLeftToRight: false)
        XCTAssertFalse(plan.matches([photo, small], titles))
        let changed = TileGridLayout.Plan([photo, small], titles)
        XCTAssertEqual(changed.widths, [98, 98])
        XCTAssertEqual(changed.viewportWidth, 199)
        XCTAssertEqual(changed.layout.origins.map { $0.x }, [100, 1])
        XCTAssertEqual(plan.layout.origins.map { $0.x }, [1, 65])
        var search = titles
        search.searchVisible = true
        XCTAssertFalse(changed.matches([photo, small], search))
        XCTAssertEqual(TileGridLayout.Plan([photo, small], search).layout.origins.map { $0.x }, [105, 6])
        XCTAssertEqual(TileGridLayout.Plan([], metrics).viewportWidth, 210)
    }

    private func layout(_ widths: [CGFloat], widthMax: CGFloat, tileHeight: CGFloat? = nil,
                        isLeftToRight: Bool = true) -> TileGridLayout.Result {
        TileGridLayout.compute(TileGridLayout.Input(widths: widths, tileHeight: tileHeight ?? self.tileHeight,
            widthMax: widthMax, padding: padding, isLeftToRight: isLeftToRight))
    }

    // MARK: - A. One row

    func testTilesAdvanceByTheirOwnWidthPlusPadding() {
        let result = layout([40, 40], widthMax: 100)
        XCTAssertEqual(result.origins, [CGPoint(x: 5, y: 5), CGPoint(x: 50, y: 5)])
        XCTAssertEqual(result.rows, [[0, 1]])
        XCTAssertEqual(result.maxX, 95)
        XCTAssertEqual(result.maxY, 110)
    }

    func testEmptyGridStillReservesOneRow() {
        let result = layout([], widthMax: 100)
        XCTAssertEqual(result.origins, [])
        XCTAssertEqual(result.rows, [[]])
        XCTAssertEqual(result.maxX, 0)
        XCTAssertEqual(result.maxY, 110)
    }

    func testSingleTileFillsTheGridExactly() {
        let result = layout([90], widthMax: 100)
        XCTAssertEqual(result.rows, [[0]])
        XCTAssertEqual(result.maxX, 100)
    }

    // MARK: - B. Wrapping

    func testATileThatWouldCrossTheEdgeStartsANewRow() {
        let result = layout([40, 40, 40], widthMax: 100)
        XCTAssertEqual(result.origins, [CGPoint(x: 5, y: 5), CGPoint(x: 50, y: 5), CGPoint(x: 5, y: 110)])
        XCTAssertEqual(result.rows, [[0, 1], [2]])
        XCTAssertEqual(result.maxX, 95)
        XCTAssertEqual(result.maxY, 215)
    }

    func testEachRowIsOneTileHeightPlusPaddingBelowTheLast() {
        let result = layout([90, 90, 90, 90], widthMax: 100)
        XCTAssertEqual(result.origins.map { $0.y }, [5, 110, 215, 320])
        XCTAssertEqual(result.rows, [[0], [1], [2], [3]])
        XCTAssertEqual(result.maxY, 425)
    }

    func testSingleTileWiderThanTheGrid() {
        let result = layout([200], widthMax: 100)
        XCTAssertEqual(result.rows, [[0]])
        XCTAssertEqual(result.origins, [CGPoint(x: 5, y: 5)])
        XCTAssertEqual(result.maxX, 210)
        XCTAssertEqual(result.maxY, 110)
    }

    // MARK: - C. Right to left

    func testRtlPlacesTilesFromTheRightEdge() {
        let result = layout([40, 40, 40], widthMax: 100, isLeftToRight: false)
        XCTAssertEqual(result.origins, [CGPoint(x: 55, y: 5), CGPoint(x: 10, y: 5), CGPoint(x: 55, y: 110)])
        XCTAssertEqual(result.rows, [[0, 1], [2]])
        XCTAssertEqual(result.maxX, 95)
        XCTAssertEqual(result.maxY, 215)
    }

    func testRtlWrapsWhenTheLeadingEdgeWouldPassZero() {
        let result = layout([90], widthMax: 100, isLeftToRight: false)
        XCTAssertEqual(result.rows, [[0]])
        XCTAssertEqual(result.origins, [CGPoint(x: 5, y: 5)])
    }

    func testShortRtlRowRemainsInsideTheShrunkenViewport() {
        let widths: [CGFloat] = [200, 200, 200]
        let result = layout(widths, widthMax: 1280, isLeftToRight: false)
        let crop = TileGridLayout.rightToLeftCropOffset(layoutWidth: 1280, viewportWidth: result.maxX)
        let frames = zip(result.origins, widths).map { CGRect(x: $0.x - crop, y: $0.y, width: $1, height: tileHeight) }
        XCTAssertEqual(frames.map(\.minX), [415, 210, 5])
        XCTAssertTrue(frames.allSatisfy { $0.minX >= 0 && $0.maxX <= result.maxX })
    }

    func testRtlSearchMinimumWidthKeepsTheShortRowCenteredAndVisible() {
        let result = layout([40, 40], widthMax: 1280, isLeftToRight: false)
        let viewportWidth = CGFloat(320)
        let crop = TileGridLayout.rightToLeftCropOffset(layoutWidth: 1280, viewportWidth: viewportWidth)
        let centering = TileGridLayout.centeringOffset([40, 40], padding: padding, within: viewportWidth)
        let frames = result.origins.map { CGRect(x: $0.x - crop - centering, y: $0.y, width: 40, height: tileHeight) }
        XCTAssertEqual(frames.map(\.minX), [162, 117])
        XCTAssertTrue(frames.allSatisfy { $0.minX >= 0 && $0.maxX <= viewportWidth })
        XCTAssertEqual(frames[0].maxX, viewportWidth - frames[1].minX, accuracy: 1)
    }

    // MARK: - D. Tile size (the shape of #6010)

    /// A three-line title added two line heights (38pt at the medium appearance) to `labelHeight`, and
    /// `TileView.height` adds `labelHeight` straight into the tile. Every row below the first moved down by
    /// that much, for every window — which is what the report describes as the grid breaking.
    func testATallerTileMovesEveryRowDownByTheDifference() {
        let normal = layout([40, 40, 40], widthMax: 100)
        let inflated = layout([40, 40, 40], widthMax: 100, tileHeight: tileHeight + 38)
        XCTAssertEqual(inflated.origins[2].y - normal.origins[2].y, 38)
        XCTAssertEqual(inflated.maxY - normal.maxY, 76)
        XCTAssertEqual(inflated.rows, normal.rows)
    }

    func testANarrowerGridWrapsSooner() {
        let widths = [40, 40, 40] as [CGFloat]
        XCTAssertEqual(layout(widths, widthMax: 140).rows.count, 1)
        XCTAssertEqual(layout(widths, widthMax: 100).rows.count, 2)
        XCTAssertEqual(layout(widths, widthMax: 50).rows.count, 3)
    }

    func testWiderTilesFitFewerPerRow() {
        XCTAssertEqual(layout([20, 20, 20, 20], widthMax: 120).rows, [[0, 1, 2, 3]])
        XCTAssertEqual(layout([45, 45, 45, 45], widthMax: 120).rows, [[0, 1], [2, 3]])
    }

    // MARK: - E. Centering

    func testAFullRowIsNotMoved() {
        let rows: [[CGFloat]] = [[40, 40]]
        XCTAssertEqual(rows.map { TileGridLayout.centeringOffset($0, padding: padding, within: 95) }, [0])
    }

    func testAShortRowIsCentered() {
        let rows: [[CGFloat]] = [[40, 40], [40]]
        XCTAssertEqual(rows.map { TileGridLayout.centeringOffset($0, padding: padding, within: 95) }, [0, 23])
    }

    func testAnEmptyRowGetsNoOffset() {
        let rows: [[CGFloat]] = [[], [40]]
        XCTAssertEqual(rows.map { TileGridLayout.centeringOffset($0, padding: padding, within: 95) }, [0, 23])
    }

    func testARowWiderThanTheSpaceIsNotPulledBack() {
        let rows: [[CGFloat]] = [[400]]
        XCTAssertEqual(rows.map { TileGridLayout.centeringOffset($0, padding: padding, within: 95) }, [0])
    }

    func testChangingWidthWithTheSameSlotsRebindsLabelEdgesInBothDirections() {
        for rtl in [false, true] {
            var bounds = [Int: (x: CGFloat, width: CGFloat)]()
            for available: CGFloat in [330, 225, 330] {
                let grid = layout(Array(repeating: 100, count: 6), widthMax: available, isLeftToRight: !rtl)
                grid.forEachPosition(leftToRight: !rtl) { index, _, position in
                    bounds[index] = position.labelBounds(tileWidth: 100, titleWidth: 300, viewportWidth: available, inset: 4, edgePadding: 8)
                }
                XCTAssertEqual(grid.rows.count, available == 330 ? 2 : 3)
                let isPhysicalLeft = (available == 225) != rtl
                XCTAssertEqual(bounds[2]?.x, isPhysicalLeft ? 8 : -92)
                XCTAssertEqual(bounds[2]?.width, 184)
            }
        }
    }

    func testIconLabelWithNeighboursCentersAndSingleShortLabelFitsItsTile() {
        for rtl in [false, true] {
            let middle = TileGridLayout.RowPosition(column: 1, count: 3, leftToRight: !rtl)
            let label = middle.labelBounds(tileWidth: 100, titleWidth: 310, viewportWidth: 600, inset: 4, edgePadding: 8)
            XCTAssertEqual(label.x, -46)
            XCTAssertEqual(label.width, 192)
            let single = TileGridLayout.RowPosition(column: 0, count: 1, leftToRight: !rtl)
            let short = single.labelBounds(tileWidth: 100, titleWidth: 40, viewportWidth: 100, inset: 4, edgePadding: 8)
            XCTAssertEqual(short.x, 8)
            XCTAssertEqual(short.width, 84)
        }
    }

    func testAWiderTileStartingALaterRowSetsThePanelWidth() {
        for ltr in [false, true] {
            let grid = layout([40, 80], widthMax: 100, isLeftToRight: ltr)
            XCTAssertEqual(grid.rows, [[0], [1]])
            XCTAssertEqual(grid.maxX, 90)
            XCTAssertEqual(grid.maxY, 215)
        }
    }

    func testGridInvariantsAcrossFractionalAndOversizedTiles() {
        for limit in [CGFloat(65), 99, 145, 210, 480] {
            for count in 0...12 {
                let widths = (0..<count).map { CGFloat(($0 * 37 + count * 11) % 160) + 10.5 }
                let left = layout(widths, widthMax: limit)
                let right = layout(widths, widthMax: limit, isLeftToRight: false)
                XCTAssertEqual(left.rows, right.rows)
                XCTAssertEqual(left.rows.flatMap { $0 }, Array(widths.indices))
                XCTAssertEqual(left.maxX, right.maxX)
                XCTAssertEqual(left.maxY, right.maxY)
                XCTAssertEqual(left.rows.contains(where: { $0.isEmpty }), count == 0)
                for i in widths.indices {
                    XCTAssertEqual(right.origins[i].y, left.origins[i].y)
                    XCTAssertEqual(left.origins[i].x + right.origins[i].x + widths[i], max(limit, left.maxX))
                    XCTAssertLessThanOrEqual(left.origins[i].x + widths[i], left.maxX)
                }
                XCTAssertEqual(left.maxY, CGFloat(left.rows.count) * (tileHeight + padding) + padding)
            }
        }
    }

    // MARK: - F. The auto size

    func testAutoTakesTheFirstSizeThatFits() {
        let heights: [String: CGFloat] = ["large": 200, "medium": 100, "small": 50]
        let picked = TileGridLayout.firstSizeThatFits(["large", "medium", "small"], heightMax: 300) { heights[$0]! }
        XCTAssertEqual(picked, "large")
    }

    func testAutoFallsThroughToTheNextSize() {
        let heights: [String: CGFloat] = ["large": 200, "medium": 100, "small": 50]
        var measured = [String]()
        let picked = TileGridLayout.firstSizeThatFits(["large", "medium", "small"], heightMax: 150) {
            measured.append($0)
            return heights[$0]!
        }
        XCTAssertEqual(picked, "medium")
        XCTAssertEqual(measured, ["large", "medium"])
    }

    func testAutoKeepsTheSmallestWhenNothingFits() {
        let heights: [String: CGFloat] = ["large": 200, "medium": 100, "small": 50]
        let picked = TileGridLayout.firstSizeThatFits(["large", "medium", "small"], heightMax: 10) { heights[$0]! }
        XCTAssertEqual(picked, "small")
    }

    /// In production the measurement applies the size to `Appearance` before laying the grid out, so the
    /// appearance is left on whatever was measured last. It must be the size that is returned.
    func testAutoMeasuresEachCandidateExactlyOnce() {
        var measured = [String]()
        let picked = TileGridLayout.firstSizeThatFits(["large", "medium", "small"], heightMax: 10) {
            measured.append($0)
            return 999
        }
        XCTAssertEqual(measured, ["large", "medium", "small"])
        XCTAssertEqual(picked, measured.last)
    }
}
