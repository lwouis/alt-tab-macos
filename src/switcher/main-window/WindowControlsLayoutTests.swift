import CoreGraphics
import XCTest

final class WindowControlsLayoutTests: XCTestCase {
    private let origin = CGPoint(x: 100, y: 50)
    private let size = CGFloat(16)
    private let spacing = CGFloat(8)

    func testAllButtonsVisibleLayOutFromLeadingEdge() {
        let placements = WindowControlsLayout.placements(
            canBeQuit: true, canBeClosed: true, canBeMinDeminOrFullscreened: true,
            thumbnailOrigin: origin, thumbnailWidth: 200, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(placements, [
            .init(isHidden: false, origin: CGPoint(x: 103, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 127, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 151, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 175, y: 52)),
        ])
    }

    func testHiddenQuitPacksRemainingButtonsToLeadingEdge() {
        let placements = WindowControlsLayout.placements(
            canBeQuit: false, canBeClosed: true, canBeMinDeminOrFullscreened: true,
            thumbnailOrigin: origin, thumbnailWidth: 200, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(placements, [
            .init(isHidden: true, origin: nil),
            .init(isHidden: false, origin: CGPoint(x: 103, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 127, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 151, y: 52)),
        ])
    }

    func testHiddenClosePacksMiddleGap() {
        let placements = WindowControlsLayout.placements(
            canBeQuit: true, canBeClosed: false, canBeMinDeminOrFullscreened: true,
            thumbnailOrigin: origin, thumbnailWidth: 200, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(placements, [
            .init(isHidden: false, origin: CGPoint(x: 103, y: 52)),
            .init(isHidden: true, origin: nil),
            .init(isHidden: false, origin: CGPoint(x: 127, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 151, y: 52)),
        ])
    }

    func testHiddenMinDeminAndFullscreenKeepsQuitAndClosePacked() {
        let placements = WindowControlsLayout.placements(
            canBeQuit: true, canBeClosed: true, canBeMinDeminOrFullscreened: false,
            thumbnailOrigin: origin, thumbnailWidth: 200, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(placements, [
            .init(isHidden: false, origin: CGPoint(x: 103, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 127, y: 52)),
            .init(isHidden: true, origin: nil),
            .init(isHidden: true, origin: nil),
        ])
    }

    func testAllButtonsHiddenProducesAllHiddenPlacements() {
        let placements = WindowControlsLayout.placements(
            canBeQuit: false, canBeClosed: false, canBeMinDeminOrFullscreened: false,
            thumbnailOrigin: origin, thumbnailWidth: 200, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(placements, Array(repeating: .init(isHidden: true, origin: nil), count: 4))
    }

    func testNarrowThumbnailWrapsAllFourButtonsToSecondRow() {
        let placements = WindowControlsLayout.placements(
            canBeQuit: true, canBeClosed: true, canBeMinDeminOrFullscreened: true,
            thumbnailOrigin: origin, thumbnailWidth: 70, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(placements, [
            .init(isHidden: false, origin: CGPoint(x: 103, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 127, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 151, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 103, y: 76)),
        ])
    }

    func testHiddenQuitAvoidsUnnecessaryWrapOnNarrowThumbnail() {
        let placements = WindowControlsLayout.placements(
            canBeQuit: false, canBeClosed: true, canBeMinDeminOrFullscreened: true,
            thumbnailOrigin: origin, thumbnailWidth: 70, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(placements, [
            .init(isHidden: true, origin: nil),
            .init(isHidden: false, origin: CGPoint(x: 103, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 127, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 151, y: 52)),
        ])
    }

    func testVeryNarrowThumbnailStacksVisibleButtonsVertically() {
        let placements = WindowControlsLayout.placements(
            canBeQuit: false, canBeClosed: true, canBeMinDeminOrFullscreened: true,
            thumbnailOrigin: origin, thumbnailWidth: 20, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(placements, [
            .init(isHidden: true, origin: nil),
            .init(isHidden: false, origin: CGPoint(x: 103, y: 52)),
            .init(isHidden: false, origin: CGPoint(x: 103, y: 76)),
            .init(isHidden: false, origin: CGPoint(x: 103, y: 100)),
        ])
    }

    func testExactFitAtRightEdgeDoesNotWrap() {
        let exactFit = WindowControlsLayout.placements(
            canBeQuit: true, canBeClosed: true, canBeMinDeminOrFullscreened: true,
            thumbnailOrigin: origin, thumbnailWidth: 91, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(exactFit[3], .init(isHidden: false, origin: CGPoint(x: 175, y: 52)))
        let onePointTooNarrow = WindowControlsLayout.placements(
            canBeQuit: true, canBeClosed: true, canBeMinDeminOrFullscreened: true,
            thumbnailOrigin: origin, thumbnailWidth: 90, buttonSize: size, spacing: spacing
        )
        XCTAssertEqual(onePointTooNarrow[3], .init(isHidden: false, origin: CGPoint(x: 103, y: 76)))
    }
}
