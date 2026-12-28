import XCTest

final class AppIconRefreshTests: XCTestCase {
    func testRefreshReasons() {
        var refresh = AppIconRefresh()
        XCTAssertFalse(refresh.beginIfNeeded(appearanceChanged: false, sizeChanged: false))
        XCTAssertEqual(refresh.generation, 0)
        XCTAssertTrue(refresh.beginIfNeeded(appearanceChanged: true, sizeChanged: false))
        XCTAssertEqual(refresh.generation, 1)
        XCTAssertTrue(refresh.beginIfNeeded(appearanceChanged: false, sizeChanged: true))
        XCTAssertEqual(refresh.generation, 2)
        XCTAssertTrue(refresh.beginIfNeeded(appearanceChanged: true, sizeChanged: true))
        XCTAssertEqual(refresh.generation, 3)
    }

    func testOnlyCurrentSuccessfulResultsPublish() {
        var refresh = AppIconRefresh()
        let initial = refresh.generation
        XCTAssertTrue(refresh.accepts(initial, hasImage: true))
        XCTAssertTrue(refresh.beginIfNeeded(appearanceChanged: true, sizeChanged: false))
        let dark = refresh.generation
        XCTAssertTrue(refresh.beginIfNeeded(appearanceChanged: true, sizeChanged: false))
        XCTAssertFalse(refresh.accepts(initial, hasImage: true))
        XCTAssertFalse(refresh.accepts(dark, hasImage: true))
        XCTAssertFalse(refresh.accepts(refresh.generation, hasImage: false))
        XCTAssertTrue(refresh.accepts(refresh.generation, hasImage: true))
    }
}
