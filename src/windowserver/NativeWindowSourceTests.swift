import Cocoa
import XCTest

final class NativeWindowSourceTests: XCTestCase {
    private final class TestWindow: NSWindow {
        var shown = true
        var minimized = false
        var fullscreen = false
        var reportedNumber: Int?
        weak var attachedTo: NSWindow?
        override var isVisible: Bool { shown }
        override var isMiniaturized: Bool { minimized }
        override var windowNumber: Int { reportedNumber ?? super.windowNumber }
        override var sheetParent: NSWindow? { attachedTo ?? super.sheetParent }
        override var styleMask: NSWindow.StyleMask {
            get { fullscreen ? super.styleMask.union(.fullScreen) : super.styleMask }
            set { super.styleMask = newValue }
        }
    }

    private let center = NotificationCenter()
    private var snapshots = [NativeWindowSnapshot]()
    private var removals = [CGWindowID]()
    private lazy var source = NativeWindowSource(update: { [unowned self] _, state in snapshots.append(state) },
        remove: { [unowned self] _, wid in removals.append(wid) }, keyChanged: { _ in })

    private func window() -> TestWindow {
        _ = NSApplication.shared
        let w = TestWindow(contentRect: CGRect(x: 10, y: 20, width: 140, height: 100),
            styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Original"
        return w
    }

    private func drain() {
        let turn = expectation(description: "main queue drained")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 2)
    }

    func testReadsOnlyPresentedWindowsAtStartupAndKeepsMinimizedOnes() {
        let shown = window(), mini = window(), hidden = window()
        mini.shown = false
        mini.minimized = true
        hidden.shown = false
        source.start(center: center, existing: [shown, mini, hidden])
        XCTAssertEqual(snapshots.map(\.wid), [CGWindowID(shown.windowNumber), CGWindowID(mini.windowNumber)])
        XCTAssertEqual(snapshots.map(\.minimized), [false, true])
        source.start(center: center, existing: [shown])
        XCTAssertEqual(snapshots.count, 2)
    }

    func testRealTitleObservationAndResizeBurstReadTheLatestValuesOnce() {
        let w = window()
        source.start(center: center, existing: [w])
        w.title = "Middle"
        w.title = "Last"
        center.post(name: NSWindow.didResizeNotification, object: w)
        center.post(name: NSWindow.didMoveNotification, object: w)
        drain()
        XCTAssertEqual(snapshots.map(\.title), ["Original", "Last"])
        w.title = "Title only"
        drain()
        XCTAssertEqual(snapshots.last?.title, "Title only")
    }

    func testCloseDefeatsPendingRenameAndLateInventoryUntilARealReopen() {
        let w = window()
        let wid = CGWindowID(w.windowNumber)
        source.start(center: center, existing: [w])
        w.title = "Late rename"
        center.post(name: NSWindow.willCloseNotification, object: w)
        source.synchronize(w)
        center.post(name: NSWindow.didResizeNotification, object: w)
        drain()
        XCTAssertEqual(snapshots.map(\.title), ["Original"])
        XCTAssertEqual(removals, [wid])
        w.shown = false
        source.orderedIn(w)
        source.synchronize(w)
        XCTAssertEqual(snapshots.count, 1)
        w.shown = true
        source.orderedIn(w)
        drain()
        XCTAssertEqual(snapshots.map(\.title), ["Original", "Late rename"])
        XCTAssertEqual(removals, [wid])
    }

    func testRetiringAnOrderedOutWindowDoesNotWaitForDeallocation() {
        let w = window()
        source.start(center: center, existing: [w])
        w.shown = false
        source.synchronize(w)
        source.synchronize(w)
        XCTAssertEqual(removals, [CGWindowID(w.windowNumber)])
        w.shown = true
        source.orderedIn(w)
        drain()
        XCTAssertEqual(snapshots.count, 2)
    }

    func testTopLeftConversionUsesPrimaryDisplayForEveryDesktopQuadrant() {
        for (frame, y) in [(CGRect(x: -200, y: 50, width: 100, height: 100), 750),
                           (CGRect(x: 20, y: 1050, width: 120, height: 80), -230),
                           (CGRect(x: 40, y: -400, width: 50, height: 70), 1230)] {
            let actual = NativeWindowSnapshot.topLeftFrame(frame, primaryTop: 900)
            XCTAssertEqual(actual, CGRect(x: frame.minX, y: CGFloat(y), width: frame.width, height: frame.height))
        }
    }

    func testOwnedSheetResolvesToItsParentAndNeverAcquiresItsOwnBinding() {
        let parent = window(), sheet = window()
        sheet.attachedTo = parent
        source.start(center: center, existing: [sheet, parent])
        center.post(name: NSWindow.didBecomeKeyNotification, object: sheet)
        center.post(name: NSWindow.willCloseNotification, object: sheet)
        drain()
        XCTAssertTrue(NativeWindowSource.destination(for: sheet) === parent)
        XCTAssertEqual(Set(snapshots.map(\.wid)), [CGWindowID(parent.windowNumber)])
        XCTAssertTrue(removals.isEmpty)
    }

    func testRetainedWindowWithANewWindowNumberRetiresOnlyItsOldBinding() {
        let w = window()
        let original = CGWindowID(w.windowNumber)
        source.start(center: center, existing: [w])
        w.reportedNumber = Int(original) + 1
        source.synchronize(w)
        XCTAssertEqual(removals, [original])
        XCTAssertEqual(snapshots.map(\.wid), [original, original + 1])
        center.post(name: NSWindow.willCloseNotification, object: w)
        XCTAssertEqual(removals, [original, original + 1])
    }

    func testFullscreenNotificationsUpdateTheSameDestinationAtAnElevatedLevel() {
        let w = window()
        source.start(center: center, existing: [w])
        w.fullscreen = true
        w.level = .floating
        center.post(name: NSWindow.didEnterFullScreenNotification, object: w)
        drain()
        w.fullscreen = false
        w.level = .normal
        center.post(name: NSWindow.didExitFullScreenNotification, object: w)
        drain()
        XCTAssertEqual(snapshots.map(\.fullscreen), [false, true, false])
        XCTAssertEqual(Set(snapshots.map(\.wid)), [CGWindowID(w.windowNumber)])
        XCTAssertTrue(removals.isEmpty)
    }

    func testAppHideKeepsKnownDestinationsWithoutDiscoveringNeverShownWindows() {
        let known = window(), unused = window()
        unused.shown = false
        source.start(center: center, existing: [known, unused])
        center.post(name: NSApplication.willHideNotification, object: NSApp)
        known.shown = false
        source.synchronize(known)
        source.synchronize(unused)
        XCTAssertEqual(snapshots.map(\.orderedIn), [true, false])
        XCTAssertTrue(removals.isEmpty)
        known.shown = true
        center.post(name: NSApplication.didUnhideNotification, object: NSApp)
        drain()
        XCTAssertEqual(snapshots.map(\.orderedIn), [true, false, true])
        XCTAssertEqual(Set(snapshots.map(\.wid)), [CGWindowID(known.windowNumber)])
    }
}
