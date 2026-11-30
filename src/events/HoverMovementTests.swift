import XCTest

final class HoverMovementTests: XCTestCase {
    func testReturnToOriginBeforeDrawingStillEnablesHover() {
        let moves = HoverMovement()
        let origin = CGPoint(x: -300, y: 400)
        moves.reset(enabledSince: 10)
        XCTAssertFalse(moves.record(origin, at: 10))
        XCTAssertFalse(moves.record(CGPoint(x: -285, y: 420), at: 11))
        XCTAssertTrue(moves.record(CGPoint(x: -284, y: 420), at: 12))
        XCTAssertFalse(moves.record(origin, at: 13))
        XCTAssertEqual(moves.takePending(), origin)
        XCTAssertNil(moves.takePending())
        XCTAssertTrue(moves.record(origin, at: 14))
    }

    func testKeyboardResetDiscardsPendingAndUndeliveredOldMoves() {
        let moves = HoverMovement()
        let far = CGPoint(x: 70, y: 0)
        moves.reset(enabledSince: 1)
        XCTAssertFalse(moves.record(.zero, at: 1))
        XCTAssertTrue(moves.record(far, at: 2))
        moves.reset(enabledSince: 4)
        XCTAssertFalse(moves.record(.zero, at: 3))
        XCTAssertFalse(moves.record(far, at: 4))
        XCTAssertNil(moves.takePending())
        XCTAssertTrue(moves.allowsDrag(at: .zero))
        XCTAssertNil(moves.takePending())
        moves.reset(enabledSince: nil)
        XCTAssertFalse(moves.record(far, at: 5))
        XCTAssertFalse(moves.allowsDrag(at: .zero))
    }
}
