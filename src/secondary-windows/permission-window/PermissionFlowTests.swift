import XCTest

/// Pins the sequencing of the first-run permissions window: which of the two steps is live, how each
/// step's card collapses or expands, and when the bottom bar offers "Continue without thumbnails".
///
/// The window walks one step at a time — Accessibility first (mandatory, the only alternative is
/// quitting), then Screen Recording (waivable, `.skipped` resolves it like `.granted`). Every card
/// state is recomputed from the two live `PermissionStatus` values rather than from a stored cursor,
/// so revoking a permission walks the sequence backwards instead of stranding the user on a step.
final class PermissionFlowTests: XCTestCase {

    func testEstimatedListControlsMoveWithSettingsAndMirrorInRTL() {
        let window = CGRect(x: -500, y: 80, width: 740, height: 625)
        for rtl in [false, true] {
            for removing in [false, true] {
                let target = PermissionGuideLayout.listControl(in: window, removing: removing, rightToLeft: rtl)
                XCTAssertEqual(target.midX, rtl ? (removing ? -48.5 : -23.5) : (removing ? -211.5 : -236.5))
                XCTAssertEqual(target.midY, 497)
                let moved = window.offsetBy(dx: 120, dy: -75)
                XCTAssertEqual(PermissionGuideLayout.listControl(in: moved, removing: removing, rightToLeft: rtl),
                               target.offsetBy(dx: 120, dy: -75))
            }
        }
    }

    // MARK: - Fresh launch

    /// Nothing granted → the user is on Accessibility.
    func testFreshLaunchStartsOnAccessibility() {
        XCTAssertEqual(PermissionFlow.liveStep(accessibility: .notGranted, screenRecording: .notGranted), .accessibility)
    }

    /// Screen Recording is `.notGranted` too, but it is not the live step, so it collapses.
    func testFreshLaunchCollapsesScreenRecordingAsUpcoming() {
        XCTAssertEqual(PermissionFlow.state(of: .screenRecording, accessibility: .notGranted, screenRecording: .notGranted), .upcoming)
    }

    /// The live step is the expanded one.
    func testFreshLaunchExpandsAccessibilityAsLive() {
        XCTAssertEqual(PermissionFlow.state(of: .accessibility, accessibility: .notGranted, screenRecording: .notGranted), .live)
    }

    // MARK: - Advancing

    /// Granting Accessibility advances to Screen Recording.
    func testAccessibilityGrantedMovesToScreenRecording() {
        XCTAssertEqual(PermissionFlow.liveStep(accessibility: .granted, screenRecording: .notGranted), .screenRecording)
    }

    /// The finished step shrinks to its title row.
    func testGrantedAccessibilityCollapsesAsDone() {
        XCTAssertEqual(PermissionFlow.state(of: .accessibility, accessibility: .granted, screenRecording: .notGranted), .done)
    }

    /// Both granted → nothing left; the window closes.
    func testBothGrantedHasNoLiveStep() {
        XCTAssertNil(PermissionFlow.liveStep(accessibility: .granted, screenRecording: .granted))
    }

    // MARK: - Waiving Screen Recording

    /// "Continue without thumbnails" persists `.skipped`, which resolves the step.
    func testSkippedScreenRecordingHasNoLiveStep() {
        XCTAssertNil(PermissionFlow.liveStep(accessibility: .granted, screenRecording: .skipped))
    }

    /// A waived step reads as finished, not as still pending.
    func testSkippedScreenRecordingIsDone() {
        XCTAssertEqual(PermissionFlow.state(of: .screenRecording, accessibility: .granted, screenRecording: .skipped), .done)
    }

    // MARK: - Revocation walks backwards

    /// Losing Accessibility mid-flow sends the user back to step 1.
    func testRevokedAccessibilityReturnsToStepOne() {
        XCTAssertEqual(PermissionFlow.liveStep(accessibility: .notGranted, screenRecording: .granted), .accessibility)
    }

    /// The already-granted second step stays `.done` while step 1 is live again — it is finished,
    /// just not reachable, which is different from never having been reached.
    func testRevokedAccessibilityCollapsesGrantedScreenRecordingAsDone() {
        XCTAssertEqual(PermissionFlow.state(of: .screenRecording, accessibility: .notGranted, screenRecording: .granted), .done)
    }

    // MARK: - The waive option

    /// Offered on the Screen Recording step only.
    func testWaiveOfferedOnlyOnScreenRecordingStep() {
        XCTAssertTrue(PermissionFlow.showsWaiveOption(accessibility: .granted, screenRecording: .notGranted))
        XCTAssertFalse(PermissionFlow.showsWaiveOption(accessibility: .notGranted, screenRecording: .notGranted))
        XCTAssertFalse(PermissionFlow.showsWaiveOption(accessibility: .notGranted, screenRecording: .granted))
    }

    /// Nothing to waive once the flow is resolved.
    func testWaiveNotOfferedWhenComplete() {
        XCTAssertFalse(PermissionFlow.showsWaiveOption(accessibility: .granted, screenRecording: .granted))
        XCTAssertFalse(PermissionFlow.showsWaiveOption(accessibility: .granted, screenRecording: .skipped))
    }

    // MARK: - Completion

    /// `isComplete` is exactly "no live step", over the whole grid of inputs.
    func testCompleteOnlyWhenNoLiveStep() {
        let statuses: [PermissionStatus] = [.granted, .notGranted, .skipped]
        for accessibility in statuses {
            for screenRecording in statuses {
                XCTAssertEqual(
                    PermissionFlow.isComplete(accessibility: accessibility, screenRecording: screenRecording),
                    PermissionFlow.liveStep(accessibility: accessibility, screenRecording: screenRecording) == nil,
                    "accessibility:\(accessibility) screenRecording:\(screenRecording)")
            }
        }
    }

    // MARK: - After launch

    /// A skipped Screen Recording offers to grant after all.
    func testSkippedScreenRecordingOffersGrant() {
        XCTAssertTrue(PermissionFlow.offersGrantAfterSkip(.screenRecording, accessibility: .granted, screenRecording: .skipped))
    }

    /// Only a skip is reversed from the card: a granted or pending step, or Accessibility, never offers it.
    func testOnlySkippedScreenRecordingOffersGrant() {
        XCTAssertFalse(PermissionFlow.offersGrantAfterSkip(.screenRecording, accessibility: .granted, screenRecording: .granted))
        XCTAssertFalse(PermissionFlow.offersGrantAfterSkip(.screenRecording, accessibility: .granted, screenRecording: .notGranted))
        XCTAssertFalse(PermissionFlow.offersGrantAfterSkip(.accessibility, accessibility: .granted, screenRecording: .skipped))
    }

    /// While Accessibility is missing, it is the step to act on; the skip stays as it is.
    func testSkippedScreenRecordingWaitsForAccessibility() {
        XCTAssertFalse(PermissionFlow.offersGrantAfterSkip(.screenRecording, accessibility: .notGranted, screenRecording: .skipped))
    }

    /// The bar's main button grants while a step is live, and closes once nothing is left.
    func testPrimaryActionGrantsUntilCompleteThenCloses() {
        XCTAssertEqual(PermissionFlow.primaryAction(accessibility: .notGranted, screenRecording: .notGranted), .grant)
        XCTAssertEqual(PermissionFlow.primaryAction(accessibility: .granted, screenRecording: .notGranted), .grant)
        XCTAssertEqual(PermissionFlow.primaryAction(accessibility: .granted, screenRecording: .granted), .close)
        XCTAssertEqual(PermissionFlow.primaryAction(accessibility: .granted, screenRecording: .skipped), .close)
    }
}

final class PermissionGuideTests: XCTestCase {
    func testGuideFitsAboveLowControlsAndBesideTheReviewOnEitherDisplay() {
        for x in [-1200, 0] {
            let screen = CGRect(x: x, y: 0, width: 1200, height: 800)
            let button = CGRect(x: screen.maxX - 100, y: 20, width: 16, height: 16)
            let size = CGSize(width: 350, height: 70)
            XCTAssertTrue(PermissionGuideLayout.fits(size, near: button, in: screen, on: .above))
            XCTAssertFalse(PermissionGuideLayout.fits(size, near: button, in: screen, on: .below))
            XCTAssertFalse(PermissionGuideLayout.fits(size, near: button, in: screen, on: .right))
            XCTAssertTrue(PermissionGuideLayout.fits(size, near: button, in: screen, on: .left))
            let sheetEdge = CGRect(x: screen.midX + 200, y: screen.midY, width: 1, height: 2)
            XCTAssertTrue(PermissionGuideLayout.fits(size, near: sheetEdge, in: screen, on: .right))
            XCTAssertFalse(PermissionGuideLayout.fits(size, near: button.offsetBy(dx: 300, dy: 0), in: screen, on: .left))
        }
    }

    func testMirroredReviewKeepsButtonWidthsAndPrioritizesTheTrailingSideOfSettings() {
        let bounds = CGRect(x: -200, y: 0, width: 340, height: 139)
        let allow = CGRect(x: -192, y: 4, width: 215, height: 20)
        let undo = CGRect(x: 39, y: 96, width: 92, height: 20)
        XCTAssertEqual(PermissionGuideLayout.directionalFrame(allow, in: bounds, rightToLeft: false), allow)
        XCTAssertEqual(PermissionGuideLayout.directionalFrame(allow, in: bounds, rightToLeft: true), CGRect(x: -83, y: 4, width: 215, height: 20))
        XCTAssertEqual(PermissionGuideLayout.directionalFrame(undo, in: bounds, rightToLeft: true), CGRect(x: -191, y: 96, width: 92, height: 20))
        let anchors = PermissionGuideLayout.reviewAnchors(around: bounds, rightToLeft: true)
        XCTAssertEqual(anchors.map(\.0), [.left, .right, .below, .above])
        XCTAssertLessThan(anchors[0].1.maxX, bounds.minX)
    }

    func testReviewStaysBesideTheSheetWhileSettingsMoves() {
        let display = CGRect(x: -1280, y: 0, width: 1280, height: 800)
        for (x, expected) in [(-1250, PermissionGuideLayout.Side.right), (-795, .left)] {
            let parent = CGRect(x: x, y: 80, width: 740, height: 625)
            let sheet = parent.insetBy(dx: 100, dy: 28)
            let candidates = PermissionGuideLayout.reviewAnchors(around: sheet, rightToLeft: false)
            XCTAssertTrue(candidates.allSatisfy { !sheet.intersects($0.1) })
            XCTAssertEqual(candidates[0].1.minX, sheet.maxX + 2)
            XCTAssertEqual(candidates[0].1.midY, sheet.midY)
            let first = candidates.first { PermissionGuideLayout.fits(CGSize(width: 350, height: 230),
                near: $0.1, in: display, on: $0.0) }
            XCTAssertEqual(first?.0, expected)
        }
    }

    func testSameWindowNavigationDismissesTheGuideAndLeavesTheControlsAndTitleBarAlone() {
        let window = CGRect(x: -940, y: 40, width: 740, height: 625)
        for rtl in [true, false] {
            func navigates(_ leading: CGFloat, _ top: CGFloat) -> Bool {
                let x = rtl ? window.maxX - leading : window.minX + leading
                return PermissionGuideLayout.leavesPermissionList(at: CGPoint(x: x, y: window.maxY - top), frame: window, rightToLeft: rtl)
            }
            XCTAssertTrue(navigates(75, 135))
            XCTAssertTrue(navigates(257, 26))
            XCTAssertFalse(navigates(263, 205))
            XCTAssertFalse(navigates(24, 24))
            XCTAssertFalse(navigates(450, 25))
            XCTAssertFalse(navigates(-30, 200))
        }
    }

    func testCoordinatesStayInPointsAcrossDisplays() {
        let bounds = CGRect(x: -500, y: -200, width: 700, height: 400)
        let frame = PermissionGuideLayout.appKitFrame(bounds, primaryTop: 900)
        XCTAssertEqual(frame, CGRect(x: -500, y: 700, width: 700, height: 400))
        XCTAssertEqual(PermissionGuideLayout.screen(for: frame, in: [
            CGRect(x: 0, y: 0, width: 1440, height: 900),
            CGRect(x: -1280, y: 200, width: 1280, height: 900)
        ]), 1)
    }

    func testCancelReviewAuthenticateAndReopen() {
        var flow = PermissionGuideStages()
        func stage(_ id: UInt32, _ w: Int, _ h: Int, _ count: Int, picker: Bool = false) -> PermissionGuideStages.Stage? {
            flow.stage(step: .accessibility, id: id, size: CGSize(width: w, height: h), windowCount: count, isPicker: picker)
        }
        XCTAssertEqual(stage(1, 740, 625, 1), .list)
        XCTAssertEqual(stage(2, 880, 448, 2, picker: true), .picker)
        XCTAssertEqual(stage(3, 540, 338, 2), .scope)
        XCTAssertEqual(stage(3, 540, 505, 2), .review)
        XCTAssertNil(stage(4, 260, 386, 3))
        XCTAssertEqual(stage(3, 540, 505, 2), .review)
        XCTAssertEqual(stage(5, 800, 640, 1), .list)
        XCTAssertNil(stage(6, 260, 386, 2))
        XCTAssertEqual(stage(7, 540, 670, 2), .review)
    }

    func testChoosingSpecificAppsAndRecordingAuthentication() {
        var flow = PermissionGuideStages()
        XCTAssertEqual(flow.stage(step: .accessibility, id: 2, size: CGSize(width: 540, height: 338), windowCount: 2, isPicker: false), .scope)
        XCTAssertEqual(flow.stage(step: .accessibility, id: 1, size: CGSize(width: 740, height: 625), windowCount: 1, isPicker: false), .list)
        XCTAssertEqual(flow.stage(step: .accessibility, id: 3, size: CGSize(width: 460, height: 269), windowCount: 2, isPicker: false), .limited)
        XCTAssertNil(flow.stage(step: .accessibility, id: 4, size: CGSize(width: 880, height: 448), windowCount: 3, isPicker: true))
        XCTAssertEqual(flow.stage(step: .accessibility, id: 3, size: CGSize(width: 460, height: 320), windowCount: 2, isPicker: false), .limited)
        XCTAssertNil(flow.stage(step: .accessibility, id: 6, size: CGSize(width: 260, height: 218), windowCount: 2, isPicker: false))
        XCTAssertNil(flow.stage(step: .screenRecording, id: 5, size: CGSize(width: 260, height: 386), windowCount: 2, isPicker: false))
        XCTAssertEqual(flow.stage(step: .screenRecording, id: 1, size: CGSize(width: 740, height: 625), windowCount: 1, isPicker: false), .recording)
    }
}
