import XCTest

final class PermissionCheckRetryTests: XCTestCase {
    func testRestoredAccessCancelsRestartAndResetsTheConfirmationWindow() {
        var loss = AccessibilityRevocation()
        XCTAssertEqual(loss.review(.notGranted, now: 1), .verify(after: 1))
        XCTAssertEqual(loss.review(.granted, now: 2), .none)
        XCTAssertEqual(loss.review(.notGranted, now: 5), .verify(after: 1))
    }

    func testRepeatedNotificationsDoNotShortenOrExtendConfirmation() {
        var loss = AccessibilityRevocation()
        XCTAssertEqual(loss.review(.notGranted, now: 1), .verify(after: 1))
        XCTAssertEqual(loss.review(.notGranted, now: 1.75), .verify(after: 0.25))
        XCTAssertEqual(loss.review(.notGranted, now: 2), .restart)
    }

    func testTimeoutCannotConfirmRevocation() {
        var loss = AccessibilityRevocation()
        XCTAssertEqual(loss.review(nil, now: 0), .none)
        XCTAssertEqual(loss.review(.notGranted, now: 1), .verify(after: 1))
        XCTAssertEqual(loss.review(nil, now: 2), .none)
        XCTAssertEqual(loss.review(.notGranted, now: 3), .restart)
    }

    func testTimeoutRetriesAreBounded() {
        var retry = PermissionCheckRetry()
        retry.begin()
        XCTAssertEqual((0..<4).map { _ in retry.nextDelay(unknown: true) }, [1, 2, 4, nil])
    }

    func testAnAnswerCancelsThePendingRetry() {
        var retry = PermissionCheckRetry()
        _ = retry.nextDelay(unknown: true)
        let pending = retry.generation
        XCTAssertNil(retry.nextDelay(unknown: false))
        XCTAssertNotEqual(retry.generation, pending)
    }

    func testANewerPermissionEventReplacesTheRetryBudget() {
        var retry = PermissionCheckRetry()
        for _ in 0..<4 { _ = retry.nextDelay(unknown: true) }
        let pending = retry.generation
        retry.begin()
        XCTAssertNotEqual(retry.generation, pending)
        XCTAssertEqual(retry.nextDelay(unknown: true), 1)
    }

    func testAKnownDenialDoesNotPoll() {
        var retry = PermissionCheckRetry()
        XCTAssertNil(retry.nextDelay(unknown: false))
    }
}
