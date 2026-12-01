import Cocoa
import XCTest

final class PanelGeometryTests: XCTestCase {
    private class Window: NSPanel {
        var resizes = 0
        var moves = 0

        override func setContentSize(_ size: NSSize) {
            resizes += 1
            super.setContentSize(size)
        }

        override func setFrameOrigin(_ point: NSPoint) {
            moves += 1
            super.setFrameOrigin(point)
        }
    }

    private func panel(_ style: NSWindow.StyleMask = .nonactivatingPanel) -> Window {
        let window = Window(contentRect: CGRect(x: 24, y: 30, width: 220, height: 100), styleMask: style, backing: .buffered, defer: true)
        window.resizes = 0
        window.moves = 0
        return window
    }

    func testUpdatingExistingContentSizeSkipsTheSetterForPlainAndTitledPanels() {
        for style: NSWindow.StyleMask in [.nonactivatingPanel, .titled] {
            let window = panel(style)
            window.setContentSizeIfNeeded(CGSize(width: 220, height: 100))
            XCTAssertEqual(window.resizes, 0)
            let next = CGSize(width: 280, height: 160)
            window.contentView?.frame.size = next
            window.setContentSizeIfNeeded(next)
            window.setContentSizeIfNeeded(next)
            XCTAssertEqual(window.resizes, 1)
            XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, next)
        }
    }

    func testPositionUsesTheCurrentFrameAndMovesToAnotherScreenEvenAtTheSameSize() {
        let window = panel()
        let visible = CGRect(x: 0, y: 20, width: 1000, height: 700)
        window.centerInVisibleFrame(visible)
        window.centerInVisibleFrame(visible)
        XCTAssertEqual(window.moves, 1)
        XCTAssertEqual(window.frame.origin, CGPoint(x: 390, y: 320))
        let secondary = visible.offsetBy(dx: -1000, dy: 90)
        window.centerInVisibleFrame(secondary)
        XCTAssertEqual(window.frame.origin, CGPoint(x: -610, y: 410))
        window.setFrameOrigin(.zero)
        window.centerInVisibleFrame(secondary)
        XCTAssertEqual(window.moves, 4)
    }

    func testOddVisibleDimensionsDoNotRepeatedlyRecenterOnAHalfPoint() {
        let window = panel()
        let visible = CGRect(x: 0, y: 0, width: 1001, height: 701)
        window.centerInVisibleFrame(visible)
        window.centerInVisibleFrame(visible)
        XCTAssertEqual(window.moves, 1)
        XCTAssertEqual(window.frame.midX, visible.midX, accuracy: 0.5)
        XCTAssertEqual(window.frame.midY, visible.midY, accuracy: 0.5)
    }

    func testFractionalRequestsMatchTheNativeSettersOnNegativeAndPositiveCoordinates() {
        let control = panel()
        let guarded = panel()
        for value: CGFloat in [-610.25, -610.5, 16.25, 16.75, 17.5] {
            let origin = CGPoint(x: value, y: value)
            control.setFrameOrigin(origin)
            guarded.setFrameOriginIfNeeded(origin)
            let moves = guarded.moves
            guarded.setFrameOriginIfNeeded(origin)
            XCTAssertEqual(guarded.moves, moves)
            XCTAssertEqual(guarded.frame.origin, control.frame.origin)
        }
        let size = CGSize(width: 187.25, height: 92.5)
        control.setContentSize(size)
        guarded.setContentSizeIfNeeded(size)
        guarded.setContentSizeIfNeeded(size)
        XCTAssertEqual(guarded.resizes, 1)
        XCTAssertEqual(guarded.frame.size, control.frame.size)
    }

    func testSmallerScreenAndFrozenSearchOrigin() {
        let window = panel()
        window.centerInVisibleFrame(CGRect(x: 35, y: 40, width: 120, height: 80))
        XCTAssertEqual(window.frame.origin, CGPoint(x: 35, y: 40))
        let anchor = CGPoint(x: window.frame.midX, y: window.frame.maxY)
        window.setContentSizeIfNeeded(CGSize(width: 100, height: 50))
        let frozen = CGPoint(x: anchor.x - 50, y: anchor.y - 50)
        window.setFrameOriginIfNeeded(frozen)
        let moves = window.moves
        window.setFrameOriginIfNeeded(frozen)
        XCTAssertEqual(window.moves, moves)
        XCTAssertEqual(window.frame.midX, anchor.x)
        XCTAssertEqual(window.frame.maxY, anchor.y)
    }
}
