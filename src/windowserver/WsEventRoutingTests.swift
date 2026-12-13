import XCTest

/// Pins the WindowServer notification id→action map established empirically on macOS 26. A future macOS
/// that renumbers these, or a refactor that drops a case, fails here.
final class WsEventRoutingTests: XCTestCase {
    func testOnlyRecentUnconfirmedActivationCanDelayAFilteredFrame() throws {
        var check = FrontmostAppCheck()
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        func deadline(_ ms: Int) -> DispatchTime? {
            check.displayDeadline(filtersByActivation: true, now: start + .milliseconds(ms))
        }
        XCTAssertNil(deadline(0))
        let request = try XCTUnwrap(check.begin(2, current: 1, window: 20, now: start))
        XCTAssertNil(check.displayDeadline(filtersByActivation: false, now: start))
        XCTAssertEqual(deadline(14), start + .milliseconds(60))
        XCTAssertFalse(check.confirm(request, observed: 1))
        XCTAssertEqual(deadline(37), start + .milliseconds(60))
        XCTAssertNil(deadline(60))
        _ = check.observedChange(to: 2)
        XCTAssertNil(deadline(38))
        _ = check.begin(1, current: 2, window: 10, now: start)
        check.cancel()
        XCTAssertNil(deadline(1))
    }

    func testFocusNotificationNeedsIndependentForegroundConfirmation() throws {
        var check = FrontmostAppCheck()
        XCTAssertNil(check.begin(1, current: 1, window: 10))
        let first = try XCTUnwrap(check.begin(2, current: 1, window: 20))
        XCTAssertNil(check.begin(2, current: 1, window: 20))
        XCTAssertFalse(check.confirm(first, observed: 1))
        let second = try XCTUnwrap(check.begin(2, current: 1, window: 20))
        XCTAssertTrue(check.confirm(second, observed: 2))
        XCTAssertFalse(check.confirm(second, observed: 2))
    }

    func testEarlierForegroundReadCannotOvertakeANewerFocusOrActivation() throws {
        var check = FrontmostAppCheck()
        let earlier = try XCTUnwrap(check.begin(2, current: 1, window: 20))
        let other = try XCTUnwrap(check.begin(3, current: 1, window: 30))
        let newest = try XCTUnwrap(check.begin(2, current: 1, window: 20))
        XCTAssertFalse(check.confirm(earlier, observed: 2))
        XCTAssertFalse(check.confirm(other, observed: 3))
        check.cancel()
        XCTAssertFalse(check.confirm(newest, observed: 2))
        let leaving = try XCTUnwrap(check.begin(2, current: 1, window: 20))
        XCTAssertNil(check.begin(1, current: 1, window: 10))
        XCTAssertFalse(check.confirm(leaving, observed: 2))
    }

    func testWorkspaceChangeCanConfirmFocusAfterAnEarlyReadOfThePreviousApp() throws {
        var check = FrontmostAppCheck()
        let early = try XCTUnwrap(check.begin(2, current: 1, window: 20))
        XCTAssertFalse(check.confirm(early, observed: 1))
        XCTAssertTrue(check.observedChange(to: 2) === early)
        XCTAssertNil(check.observedChange(to: 2))
        let interrupted = try XCTUnwrap(check.begin(2, current: 1, window: 20))
        XCTAssertFalse(check.confirm(interrupted, observed: nil))
        XCTAssertNil(check.observedChange(to: 3))
        XCTAssertNil(check.observedChange(to: 2))
    }

    func testWorkspaceChangeAndReadCanOnlyConfirmTheLatestWindowOnce() throws {
        var check = FrontmostAppCheck()
        let first = try XCTUnwrap(check.begin(2, current: 1, window: 20))
        let latest = try XCTUnwrap(check.begin(2, current: 1, window: 21))
        XCTAssertFalse(check.confirm(first, observed: 2))
        XCTAssertTrue(check.observedChange(to: 2) === latest)
        XCTAssertFalse(check.confirm(latest, observed: 2))
        let back = try XCTUnwrap(check.begin(1, current: 2, window: 10))
        XCTAssertTrue(check.confirm(back, observed: 1))
        XCTAssertNil(check.observedChange(to: 1))
        _ = check.begin(2, current: 1, window: 20)
        check.cancel()
        XCTAssertNil(check.observedChange(to: 2))
    }

    // MARK: - A. Notification decoding

    func testKnownIdsDecode() {
        XCTAssertEqual(WsEventRouting.notification(811), .windowCreated)
        XCTAssertEqual(WsEventRouting.notification(804), .windowDestroyed)
        XCTAssertEqual(WsEventRouting.notification(806), .windowMoved)
        XCTAssertEqual(WsEventRouting.notification(807), .windowResized)
        XCTAssertEqual(WsEventRouting.notification(815), .windowOrderedIn)
        XCTAssertEqual(WsEventRouting.notification(816), .windowOrderedOut)
        XCTAssertEqual(WsEventRouting.notification(808), .windowFocused)
        XCTAssertEqual(WsEventRouting.notification(1325), .windowAddedToSpace)
        XCTAssertEqual(WsEventRouting.notification(1326), .windowRemovedFromSpace)
        XCTAssertEqual(WsEventRouting.notification(1329), .spaceCurrentChanged)
        XCTAssertEqual(WsEventRouting.notification(1401), .activeSpaceChanged)
    }

    func testUnknownIdsAreNil() {
        for raw: UInt32 in [0, 999, 1322, 1502, 1503] { // 1502/1503 are heartbeats, 1322 a list-changed pulse
            XCTAssertNil(WsEventRouting.notification(raw), "\(raw) is not an actionable window notification")
        }
    }

    // MARK: - B. Action mapping

    func testActionForEachNotification() {
        XCTAssertEqual(WsEventRouting.action(for: .windowCreated), .acquireAndDiscriminate)
        XCTAssertEqual(WsEventRouting.action(for: .windowDestroyed), .remove)
        XCTAssertEqual(WsEventRouting.action(for: .windowMoved), .updateGeometry)
        XCTAssertEqual(WsEventRouting.action(for: .windowResized), .updateGeometry)
        XCTAssertEqual(WsEventRouting.action(for: .windowFocused), .noteFocusEvent)
        XCTAssertEqual(WsEventRouting.action(for: .windowOrderedIn), .refreshVisibility)
        XCTAssertEqual(WsEventRouting.action(for: .windowOrderedOut), .refreshVisibility)
        XCTAssertEqual(WsEventRouting.action(for: .windowAddedToSpace), .updateSpaceMembership)
        XCTAssertEqual(WsEventRouting.action(for: .windowRemovedFromSpace), .updateSpaceMembership)
        XCTAssertEqual(WsEventRouting.action(for: .spaceCurrentChanged), .spaceTransition)
        XCTAssertEqual(WsEventRouting.action(for: .activeSpaceChanged), .spaceTransition)
    }

    // MARK: - C. Ingress coalescing

    func testGeometryBurstKeepsOnlyTheLatestEventPerWindow() {
        var ingress = WsEventIngress()
        ingress.append(event(.windowMoved, wid: 7, at: 1))
        ingress.append(event(.windowResized, wid: 7, at: 2))
        ingress.append(event(.windowMoved, wid: 8, at: 3))
        let drain = ingress.drain()
        XCTAssertEqual(drain.events, [event(.windowResized, wid: 7, at: 2), event(.windowMoved, wid: 8, at: 3)])
        XCTAssertEqual(drain.coalescedGeometryEvents, 1)
    }

    func testMoveAfterResizeRetainsResizeEvidenceAndLatestPayload() {
        var ingress = WsEventIngress()
        ingress.append(event(.windowResized, wid: 7, at: 1))
        ingress.append(event(.windowMoved, wid: 7, at: 2))
        ingress.append(event(.windowMoved, wid: 7, at: 3))
        XCTAssertEqual(ingress.drain().events, [event(.windowResized, wid: 7, at: 3)])
        ingress.append(event(.windowMoved, wid: 7, at: 4))
        XCTAssertEqual(ingress.drain().events, [event(.windowMoved, wid: 7, at: 4)])
    }

    func testSemanticEdgePreventsGeometryFromCrossingIt() {
        var ingress = WsEventIngress()
        ingress.append(event(.windowMoved, wid: 7, at: 1))
        ingress.append(event(.windowFocused, wid: 7, at: 2))
        ingress.append(event(.windowResized, wid: 7, at: 3))
        XCTAssertEqual(ingress.drain().events, [
            event(.windowMoved, wid: 7, at: 1), event(.windowFocused, wid: 7, at: 2),
            event(.windowResized, wid: 7, at: 3)
        ])
    }

    func testDrainResetsTheCoalescingSegment() {
        var ingress = WsEventIngress()
        ingress.append(event(.windowMoved, wid: 7, at: 1))
        _ = ingress.drain()
        ingress.append(event(.windowResized, wid: 7, at: 2))
        let drain = ingress.drain()
        XCTAssertEqual(drain.events, [event(.windowResized, wid: 7, at: 2)])
        XCTAssertEqual(drain.coalescedGeometryEvents, 0)
    }

    private func event(_ notification: WsEventRouting.Notification, wid: UInt32, at: TimeInterval) -> WsEventIngress.Event {
        WsEventIngress.Event(notification: notification, w0: wid, space: 0, widInSpace: 0, at: at)
    }
}
