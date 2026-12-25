import XCTest

final class UserHiddenWindowsTests: XCTestCase {

    func testNothingIsHiddenByDefault() {
        XCTAssertFalse(UserHiddenWindows().contains(1))
        XCTAssertTrue(UserHiddenWindows().isEmpty)
    }

    func testHidesOnlyTheClickedWindow() {
        var hidden = UserHiddenWindows()
        hidden.hide(1)
        XCTAssertTrue(hidden.contains(1))
        XCTAssertFalse(hidden.contains(2))
    }

    func testHidesOnlyTheClickedWindowlessApp() {
        var hidden = UserHiddenWindows()
        hidden.hideWindowlessApp(1)
        XCTAssertTrue(hidden.containsWindowlessApp(1))
        XCTAssertFalse(hidden.containsWindowlessApp(2))
    }

    func testHidingAWindowlessAppDoesNotHideAWindow() {
        var hidden = UserHiddenWindows()
        hidden.hideWindowlessApp(1)
        XCTAssertFalse(hidden.contains(1))
    }

    func testSwitchingTabsKeepsTheWindowHidden() {
        var hidden = UserHiddenWindows()
        hidden.hide(1, tabSiblings: [1, 2])
        XCTAssertTrue(hidden.contains(2))
    }

    func testClosingTheClickedTabKeepsTheWindowHidden() {
        var hidden = UserHiddenWindows()
        hidden.hide(1, tabSiblings: [1, 2, 3])
        XCTAssertTrue(hidden.contains(2, tabSiblings: [2, 3]))
    }

    func testTabOpenedAfterHidingIsHidden() {
        var hidden = UserHiddenWindows()
        hidden.hide(1)
        XCTAssertTrue(hidden.contains(2, tabSiblings: [1, 2]))
        XCTAssertFalse(hidden.contains(2))
    }

    func testHidingOneTabKeepsItsWindowListed() {
        var hidden = UserHiddenWindows()
        hidden.hide(1, tabSiblings: [1, 2], onlyThisTab: true)
        XCTAssertTrue(hidden.contains(1, tabSiblings: [1, 2], separateTabs: true))
        XCTAssertFalse(hidden.contains(2, tabSiblings: [1, 2], separateTabs: true))
        XCTAssertFalse(hidden.contains(1, tabSiblings: [1, 2]))
    }

    func testHidingAWindowWithoutTabsAppliesWhateverTheTabSetting() {
        var hidden = UserHiddenWindows()
        hidden.hide(1, onlyThisTab: true)
        XCTAssertTrue(hidden.contains(1))
        XCTAssertTrue(hidden.contains(1, separateTabs: true))
    }

    func testTabOpenedAfterHidingIsHiddenWithSeparateTabs() {
        var hidden = UserHiddenWindows()
        hidden.hide(1, tabSiblings: [1, 2])
        XCTAssertTrue(hidden.contains(3, tabSiblings: [1, 2, 3], separateTabs: true))
    }

    func testShowAllBringsEveryWindowBack() {
        var hidden = UserHiddenWindows()
        hidden.hide(1, tabSiblings: [1, 2])
        hidden.hide(3, tabSiblings: [3, 4], onlyThisTab: true)
        hidden.hideWindowlessApp(1)
        XCTAssertFalse(hidden.isEmpty)
        hidden.showAll()
        XCTAssertTrue(hidden.isEmpty)
        XCTAssertFalse(hidden.containsWindowlessApp(1))
        for wid in [1, 2, 3] as [CGWindowID] { XCTAssertFalse(hidden.contains(wid, separateTabs: true)) }
    }
}
