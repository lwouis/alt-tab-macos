import Cocoa

struct WsRawWindow: Equatable {
    var snapshot: WsWindowSnapshot {
        WsWindowSnapshot(wid: wid, position: bounds.origin, size: bounds.size,
            isFullscreen: WsWindowState.isFullscreen(self), isVisible: WsWindowState.isVisible(self),
            isMinimized: WsWindowState.isMinimized(self), alpha: alpha)
    }

    let wid: CGWindowID
    let pid: pid_t
    let attributes: UInt64
    let level: Int32
    let spaceTypeMask: UInt64
    let title: String
    // Native tabs remain independent WindowServer roots with parent zero.
    var parentWid: CGWindowID = 0
    var alpha: Float = 1
    // Global coordinates have their origin at the top left of the primary screen.
    var bounds: CGRect = .zero
    var tags: UInt64 = 0
}

// Undocumented bit positions measured on macOS 26 with TextEdit, Finder and Chrome. Recheck on major OS upgrades.
enum WsWindowState {
    // Ordering out also accompanies hiding, closing and switching Spaces.
    static let visibleAttribute: UInt64 = 0x2
    // Minimizing a native tab group sets bit 60 on every member.
    static let minimizedTag: UInt64 = 1 << 60
    // During Cmd+H this bit can precede NSRunningApplication.isHidden.
    // periphery:ignore - compared against captured samples in WsWindowStateTests
    static let hiddenTag: UInt64 = 1 << 39
    static let fullscreenSpaceMask: UInt64 = 0x20
    static func isVisible(_ w: WsRawWindow) -> Bool {
        w.attributes & visibleAttribute != 0
    }

    // The bit sets after about 35 ms but can linger 644 ms after a Dock restore. Order-in is earlier.
    static func isMinimized(_ w: WsRawWindow) -> Bool {
        w.tags & minimizedTag != 0
    }

    static func isFullscreen(_ w: WsRawWindow) -> Bool {
        w.spaceTypeMask & fullscreenSpaceMask != 0
    }
}
