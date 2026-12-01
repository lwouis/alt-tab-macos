import Cocoa

/// Owned presentation surfaces that can never be a destination, even when AppKit gives them a title.
protocol SwitcherAuxiliarySurface: AnyObject {}

final class SwitcherDecorationWindow: NSWindow, SwitcherAuxiliarySurface {}

enum LocalWindowTracking {
    static func isAuxiliary(_ raw: WsRawWindow) -> Bool {
        isAuxiliary(raw.wid, pid: raw.pid)
    }

    static func isAuxiliary(_ wid: CGWindowID, pid: pid_t?) -> Bool {
        localWindow(wid, pid: pid) is SwitcherAuxiliarySurface
    }

    static func localWindow(_ wid: CGWindowID, pid: pid_t?) -> NSWindow? {
        if let pid, pid != getpid() { return nil }
        return NSApp.window(withWindowNumber: Int(wid))
    }

    /// AppKit can briefly report a newly opened popover at normal window level.
    static func isTransient(_ window: NSWindow) -> Bool {
        window is SwitcherAuxiliarySurface || !window.styleMask.contains(.titled)
    }
}
